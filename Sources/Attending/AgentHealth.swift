import AppKit
import SwiftUI
import AttendingCore

/// Keeps Claude Code sessions honest between hook events. While one shows as working or
/// waiting, its transcript is checked every few seconds (a size check; the end is read only
/// when it changed), so an interrupted turn, a lost hook or a quit app doesn't leave it
/// "Working" and your Mac awake. Does nothing while no session is active.
final class ClaudeSessionMonitor: @unchecked Sendable {
    struct Watch: Sendable { var id: String; var path: String; var waiting: Bool; var lastEvent: Date }
    private struct Seen { var url: URL?; var size: UInt64 = 0; var tail: ClaudeTranscript.Tail?; var lookedAt = Date.distantPast }

    private let queue = DispatchQueue(label: "attending.claude-sessions", qos: .utility)
    private let onStopped: @Sendable (Watch) -> Void
    private var watching: [Watch] = []
    private var seen: [String: Seen] = [:]
    private var timer: DispatchSourceTimer?

    init(onStopped: @escaping @Sendable (Watch) -> Void) { self.onStopped = onStopped }

    func update(_ sessions: [Watch]) {
        queue.async { [self] in
            watching = sessions
            let ids = Set(sessions.map(\.id))
            seen = seen.filter { ids.contains($0.key) }
            if sessions.isEmpty { timer?.cancel(); timer = nil; return }
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 3, repeating: 4, leeway: .seconds(1))
            timer.setEventHandler { [weak self] in self?.check() }
            timer.resume()
            self.timer = timer
        }
    }

    private func check() {
        for session in watching {
            var entry = seen[session.id] ?? Seen()
            if entry.url == nil, Date().timeIntervalSince(entry.lookedAt) > 30 { entry.url = Self.transcript(session.id); entry.lookedAt = Date() }
            var modified: Date?
            if let url = entry.url, let info = try? FileManager.default.attributesOfItem(atPath: url.path) {
                modified = info[.modificationDate] as? Date
                let size = (info[.size] as? NSNumber)?.uint64Value ?? 0
                if size != entry.size { entry.size = size; entry.tail = Self.tail(url) ?? entry.tail }
            }
            seen[session.id] = entry
            if ClaudeTranscript.shouldStop(waiting: session.waiting, lastEvent: session.lastEvent, tail: entry.tail, modified: modified) { onStopped(session) }
        }
    }

    /// Sessions whose turn was already running when Attending opened.
    static func running(_ sessions: [Watch]) -> [Watch] {
        sessions.filter { session in
            guard let url = transcript(session.id),
                  let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) < 5 * 60 else { return false }
            return tail(url)?.phase == .running
        }
    }

    static func transcript(_ id: String) -> URL? {
        guard !id.isEmpty, !id.contains("/"), !id.hasPrefix(".") else { return nil }
        let config = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let folders = (try? FileManager.default.contentsOfDirectory(at: config.appendingPathComponent("projects", isDirectory: true), includingPropertiesForKeys: nil)) ?? []
        // A session that moved folders can have a copy in each; the newest is the live one.
        return folders.map { $0.appendingPathComponent(id + ".jsonl") }
            .compactMap { url in ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date).map { (url, $0) } }
            .max { $0.1 < $1.1 }?.0
    }

    static func tail(_ url: URL) -> ClaudeTranscript.Tail? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        // Usually the last few KB are enough; a pasted image or long output can need more.
        for window: UInt64 in [65_536, 1_048_576, 6_291_456] {
            let start = size > window ? size - window : 0
            guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
            var text = Substring(String(decoding: data, as: UTF8.self))
            if start > 0, let cut = text.firstIndex(of: "\n") { text = text[text.index(after: cut)...] }
            if let tail = ClaudeTranscript.tail(String(text)) { return tail }
            if start == 0 { return nil }
        }
        return nil
    }
}

@MainActor extension AppModel {
    /// Hands the monitor the Claude sessions that claim to be busy.
    func watchClaudeSessions() {
        claudeMonitor.update(state.sessions.filter { $0.provider == .claudeCode && ($0.status == .working || $0.status == .attention) }.map(\.watch))
    }
    func claudeStopped(_ session: ClaudeSessionMonitor.Watch) {
        // A newer hook event wins over what the transcript said a moment ago.
        guard let current = state.sessions.first(where: { $0.id == "claudeCode:" + session.id }), current.lastActiveAt == session.lastEvent,
              current.status == .working || current.status == .attention,
              !claudeApprovals.contains(where: { $0.provider == .claudeCode && $0.sessionID == session.id }) else { return }
        receive([.init(provider: .claudeCode, sessionID: session.id, projectPath: session.path, kind: .stopped)])
    }
    /// After a relaunch, sessions still mid-turn show as working right away instead of
    /// waiting for their next hook.
    func resumeClaudeSessions() {
        let recent = Date().addingTimeInterval(-12 * 3600)
        let candidates = state.sessions.filter { $0.provider == .claudeCode && $0.status == .stale && $0.lastActiveAt > recent }.prefix(20).map(\.watch)
        guard !candidates.isEmpty else { return }
        Task.detached(priority: .utility) {
            let running = ClaudeSessionMonitor.running(candidates)
            await MainActor.run {
                self.receive(running.filter { session in self.state.sessions.contains { $0.id == "claudeCode:" + session.id && $0.status == .stale } }
                    .map { .init(provider: .claudeCode, sessionID: $0.id, projectPath: $0.path, kind: .working) })
            }
        }
    }
    /// "Needs you", unless an approval or question card for the session (with its own buttons)
    /// is up. The card arrives a moment after the event, so it gets that moment.
    func alertClaudeAttention(_ session: AgentSession) {
        let id = session.externalID
        attentionTasks[id]?.cancel()
        attentionTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, let self else { return }
            attentionTasks[id] = nil
            guard state.sessions.first(where: { $0.externalID == id })?.status == .attention,
                  !claudeApprovals.contains(where: { $0.sessionID == id }) else { return }
            raise(NotchAlert(title: "Claude Code needs you", subtitle: session.title, symbol: "exclamationmark.circle.fill", color: Theme.attention), sound: "Ping", agent: true)
        }
    }
    /// A card that went away early without an answer from the notch was answered in Claude.
    func approvalsChanged(from old: [ApprovalRequest], to new: [ApprovalRequest]) {
        let left = Set(new.map(\.id))
        for request in old where !left.contains(request.id) && !answeredApprovals.contains(request.id) && request.provider == .claudeCode && request.expiresAt.timeIntervalSinceNow > 1 {
            guard state.sessions.first(where: { $0.id == "claudeCode:" + request.sessionID })?.status == .attention,
                  !new.contains(where: { $0.sessionID == request.sessionID }) else { continue }
            receive([.init(provider: .claudeCode, sessionID: request.sessionID, projectPath: request.projectPath, kind: .working)])
        }
        answeredApprovals.formIntersection(left)
    }
}

private extension AgentSession {
    var watch: ClaudeSessionMonitor.Watch { .init(id: externalID, path: projectPath, waiting: status == .attention, lastEvent: lastActiveAt) }
}

// MARK: - Check agents

/// Settings › Agents › Check agents: whether Claude Code and Codex can reach the notch.
struct AgentCheck: View {
    @ObservedObject var model: AppModel
    @State private var rows: [AnkiService.CheckRow] = []
    @State private var checking = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Agents not showing up?")
                Spacer()
                Button(checking ? "Checking…" : "Check agents") {
                    checking = true
                    Task { rows = await model.checkAgents(); checking = false }
                }.disabled(checking)
            }
            CheckRows(rows: rows)
        }
    }
}

@MainActor extension AppModel {
    func checkAgents() async -> [AnkiService.CheckRow] {
        var rows: [AnkiService.CheckRow] = []
        if ClaudeHooks.claudeInstalled {
            let connected = ClaudeHooks.installed
            rows.append(.init(title: connected ? "Claude Code is connected" : "Claude Code isn't connected", ok: connected,
                              detail: connected ? "" : "Click Connect above, then start a new Claude Code session."))
            if connected {
                let arrived = await pingBridge()
                rows.append(.init(title: arrived ? "A test event reached the notch" : "A test event didn't arrive", ok: arrived,
                                  detail: arrived ? "" : "Quit and reopen Attending. If it still fails, use Settings › Help › Send feedback."))
                if let last = state.sessions.filter({ $0.provider == .claudeCode }).map(\.lastActiveAt).max() {
                    rows.append(.init(title: "Last heard from Claude \(last.formatted(.relative(presentation: .named)))", ok: true,
                                      detail: "Sessions that were already open before connecting need to be restarted once."))
                }
            }
        } else {
            rows.append(.init(title: "Claude Code isn't on this Mac", ok: false, optional: true, detail: "Install it from claude.com/claude-code, run it once, then connect it here."))
        }
        rows.append(CodexSessionWatcher.available
            ? .init(title: "Codex sessions are followed", ok: true, detail: CodexHooks.installed ? "Approvals can be answered from the notch." : "To answer its approvals from the notch, connect Codex approvals above.")
            : .init(title: "No Codex sessions on this Mac", ok: false, optional: true, detail: "They show up here after you use Codex once."))
        return rows
    }

    /// Runs the hook the way Claude Code does, with a made-up session, and waits for its event.
    private func pingBridge() async -> Bool {
        guard let bridge = ClaudeHooks.bridge else { return false }
        let id = "attending-check-" + UUID().uuidString
        let input = #"{"hook_event_name":"SessionEnd","session_id":"\#(id)","cwd":"/private/tmp/attending-check"}"#
        let ran = await Task.detached(priority: .userInitiated) { () -> Bool in
            let process = Process(), pipe = Pipe()
            process.executableURL = bridge
            process.standardInput = pipe; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            pipe.fileHandleForWriting.write(Data(input.utf8)); try? pipe.fileHandleForWriting.close()
            process.waitUntilExit()
            return process.terminationStatus == 0
        }.value
        guard ran else { return false }
        for _ in 0..<20 {
            if state.sessions.contains(where: { $0.externalID == id }) { state.sessions.removeAll { $0.externalID == id }; persist(); return true }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return false
    }
}
