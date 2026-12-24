import Foundation

/// Where a Claude Code conversation stands, read from the end of its transcript. Hooks don't
/// cover everything: pressing Esc fires none, and a hook that times out is simply lost, so a
/// session could show as working forever. Only record types, stop reasons, timestamps and the
/// interruption marker are looked at; nothing is kept.
public enum ClaudeTranscript {
    public enum Phase: String, Sendable { case running, finished, interrupted }
    public struct Tail: Equatable, Sendable {
        public var phase: Phase
        public var at: Date
        public init(phase: Phase, at: Date) { self.phase = phase; self.at = at }
    }

    public static func tail(_ text: String) -> Tail? {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            // Cheap filter first: most records are bookkeeping, and some lines are very long.
            guard line.contains("\"type\":\"user\"") || line.contains("\"type\":\"assistant\""),
                  let record = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = record["type"] as? String, type == "user" || type == "assistant",
                  record["isSidechain"] as? Bool != true, record["isMeta"] as? Bool != true, record["isCompactSummary"] as? Bool != true,
                  let stamp = record["timestamp"] as? String, let at = date(stamp),
                  let message = record["message"] as? [String: Any] else { continue }
            if type == "assistant" {
                let reason = message["stop_reason"] as? String
                let done = record["isApiErrorMessage"] as? Bool == true || (reason != nil && reason != "tool_use" && reason != "pause_turn")
                return Tail(phase: done ? .finished : .running, at: at)
            }
            let words = message["content"] as? String ?? (message["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.first ?? ""
            if words.hasPrefix("[Request interrupted by user") { return Tail(phase: .interrupted, at: at) }
            // Slash commands handled by the app itself (/model, /clear) aren't a turn.
            if words.hasPrefix("<command-") || words.hasPrefix("<local-command") { continue }
            return Tail(phase: .running, at: at)
        }
        return nil
    }

    /// What to do about a session shown as working or waiting, or nil to leave it alone.
    /// - Parameters:
    ///   - lastEvent: the last hook event for the session.
    ///   - modified: when the transcript was last written (nil if there is none).
    public static func shouldStop(waiting: Bool, lastEvent: Date, tail: Tail?, modified: Date?, now: Date = Date()) -> Bool {
        if let tail {
            if tail.phase == .interrupted, tail.at >= lastEvent.addingTimeInterval(-2) { return true }
            // The turn ended but its Stop hook never arrived. Background agents can still be
            // sending events after it, so those get longer.
            if tail.phase == .finished {
                let quiet = now.timeIntervalSince(max(tail.at, lastEvent))
                return quiet > (lastEvent > tail.at.addingTimeInterval(5) ? 180 : 30)
            }
        }
        // Nothing written for a long time: Claude was quit mid-turn. A question can wait hours.
        return now.timeIntervalSince(max(modified ?? .distantPast, lastEvent)) > (waiting ? 6 * 3600 : 30 * 60)
    }

    static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }
}
