import AppKit
import SwiftUI

// MARK: - Live lyrics

/// Time-synced lyrics for what's playing, from LRCLIB (a free, open lyrics database). Only the
/// song's title, artist, album and length are sent; results are cached for the session.
@MainActor final class LyricsService: ObservableObject {
    struct Line: Equatable { var time: Double; var text: String }
    @Published private(set) var lines: [Line] = []
    @Published var enabled = UserDefaults.standard.object(forKey: "liveLyrics") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "liveLyrics"); if !enabled { lines = []; loadedKey = nil } }
    }
    private var cache: [String: [Line]] = [:]
    private var loadedKey: String?

    static func key(_ track: NowPlaying) -> String { "\(track.artist.lowercased())|\(track.title.lowercased())" }

    func load(_ track: NowPlaying?) async {
        guard enabled, let track, !track.title.isEmpty, !track.artist.isEmpty else { lines = []; loadedKey = nil; return }
        let key = Self.key(track)
        guard key != loadedKey else { return }
        loadedKey = key
        if let cached = cache[key] { lines = cached; return }
        lines = []
        let found = await Self.fetch(track)
        cache[key] = found
        if loadedKey == key { lines = found }
    }

    /// Sample lines for screenshots.
    func showDemo(_ demo: [Line], for track: NowPlaying) { cache[Self.key(track)] = demo; loadedKey = Self.key(track); lines = demo }

    /// The line being sung at `position` (seconds) and the one after it.
    func lines(at position: Double) -> (current: String?, next: String?) {
        guard let index = lines.lastIndex(where: { $0.time <= position + 0.25 }) else { return (nil, lines.first?.text) }
        let current = lines[index].text
        return (current.isEmpty ? nil : current, index + 1 < lines.count ? lines[index + 1].text : nil)
    }

    nonisolated private static func fetch(_ track: NowPlaying) async -> [Line] {
        var get = URLComponents(string: "https://lrclib.net/api/get")!
        get.queryItems = [.init(name: "track_name", value: track.title), .init(name: "artist_name", value: track.artist)]
        if !track.album.isEmpty { get.queryItems?.append(.init(name: "album_name", value: track.album)) }
        if track.duration > 0 { get.queryItems?.append(.init(name: "duration", value: String(Int(track.duration.rounded())))) }
        if let synced = await request(get.url)?["syncedLyrics"] as? String { return parse(synced) }
        // No exact match (a live version, a different album): take the best search hit with timings.
        var search = URLComponents(string: "https://lrclib.net/api/search")!
        search.queryItems = [.init(name: "track_name", value: track.title), .init(name: "artist_name", value: track.artist)]
        guard let url = search.url, let (data, _) = try? await URLSession.shared.data(for: Self.headers(url)),
              let results = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        let synced = results.first { result in
            guard result["syncedLyrics"] is String else { return false }
            let length = result["duration"] as? Double ?? 0
            return track.duration <= 0 || abs(length - track.duration) < 4
        }?["syncedLyrics"] as? String
        return synced.map(parse) ?? []
    }
    nonisolated private static func headers(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Attending (https://github.com/med-abdullah/attending)", forHTTPHeaderField: "User-Agent")
        return request
    }
    nonisolated private static func request(_ url: URL?) async -> [String: Any]? {
        guard let url, let (data, response) = try? await URLSession.shared.data(for: headers(url)),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// "[01:23.45] words" lines, a line possibly carrying several timestamps.
    nonisolated static func parse(_ lrc: String) -> [Line] {
        let stamp = try! NSRegularExpression(pattern: #"\[(\d{1,2}):(\d{2}(?:\.\d{1,3})?)\]"#)
        var lines: [Line] = []
        for raw in lrc.components(separatedBy: .newlines) {
            let range = NSRange(raw.startIndex..., in: raw)
            let matches = stamp.matches(in: raw, range: range)
            guard let last = matches.last, let textRange = Range(NSRange(location: last.range.upperBound, length: range.length - last.range.upperBound), in: raw) else { continue }
            let text = raw[textRange].trimmingCharacters(in: .whitespaces)
            for match in matches {
                guard let m = Range(match.range(at: 1), in: raw), let s = Range(match.range(at: 2), in: raw),
                      let minutes = Double(raw[m]), let seconds = Double(raw[s]) else { continue }
                lines.append(Line(time: minutes * 60 + seconds, text: text))
            }
        }
        return lines.sorted { $0.time < $1.time }
    }
}

/// The current line (bright) over the next one (dim), sliding up as the song moves on.
struct LyricsLine: View {
    @ObservedObject var lyrics: LyricsService
    let track: NowPlaying
    var size: CGFloat = 13
    var showNext = true
    var body: some View {
        TimelineView(.periodic(from: .now, by: track.playing ? 0.25 : 3600)) { context in
            let (current, next) = lyrics.lines(at: track.position(at: context.date))
            if lyrics.enabled, current != nil || (next != nil && track.position(at: context.date) < 30) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(current ?? "♪").font(.system(size: size, weight: .semibold)).foregroundStyle(Theme.primary).lineLimit(1)
                        .id(current).transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
                    if showNext, let next, !next.isEmpty {
                        Text(next).font(.system(size: size - 2)).foregroundStyle(Theme.tertiary).lineLimit(1)
                    }
                }
                .animation(.easeOut(duration: 0.25), value: current)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: LyricsService.key(track)) { await lyrics.load(track) }
    }
}

// MARK: - Recording dot

/// A pulsing red dot with the camera or mic symbol while either is in use (and a call isn't
/// already showing its own mute button).
struct RecordingDot: View {
    @ObservedObject var meeting: MeetingMonitor
    @State private var pulse = false
    var body: some View {
        if meeting.zoom == nil, meeting.micInUse || meeting.cameraInUse {
            HStack(spacing: 3) {
                Circle().fill(Theme.failed).frame(width: 6, height: 6)
                    .shadow(color: Theme.failed.opacity(pulse ? 0.9 : 0.2), radius: pulse ? 4 : 1)
                    .scaleEffect(pulse ? 1 : 0.8)
                Image(systemName: meeting.cameraInUse ? "video.fill" : "mic.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.secondary)
            }
            .help(meeting.cameraInUse && meeting.micInUse ? "Your camera and microphone are on" : meeting.cameraInUse ? "Your camera is on" : "Your microphone is on")
            .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true } }
        }
    }
}

// MARK: - Anki on the desktop

/// A small Anki card pinned to the desktop, under your windows like a widget: what's due,
/// your streak, today's count, the week, and a card to flip. Drag it anywhere; it remembers.
@MainActor final class AnkiDesktopCard: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    func update(show: Bool, anki: AnkiService) {
        if !show { panel?.close(); panel = nil; return }
        guard panel == nil else { return }
        let size = CGSize(width: 270, height: 178)
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: AnkiDesktopView(anki: anki))
        if let saved = UserDefaults.standard.string(forKey: "ankiCardOrigin") {
            panel.setFrameOrigin(NSPointFromString(saved))
        } else if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(CGPoint(x: screen.maxX - size.width - 24, y: screen.maxY - size.height - 24))
        }
        panel.orderFront(nil)
        self.panel = panel
    }
    func windowDidMove(_ notification: Notification) {
        if let origin = panel?.frame.origin { UserDefaults.standard.set(NSStringFromPoint(origin), forKey: "ankiCardOrigin") }
    }
}

struct AnkiDesktopView: View {
    @ObservedObject var anki: AnkiService
    @State var flipped = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "rectangle.stack.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.working)
                SectionLabel(text: "Anki")
                Spacer()
                if let stats = anki.stats, stats.streak > 0 {
                    Label("\(stats.streak)", systemImage: "flame.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.attention)
                }
            }
            if let stats = anki.stats {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    let due = stats.dueReviews + stats.learning
                    Text("\(due)").font(.system(size: 34, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(due == 0 ? Theme.done : Theme.working)
                    Text(due == 0 ? "all caught up" : "due").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondary)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 0) {
                        Text("\(stats.reviewedToday)").font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
                        Text("today").font(.system(size: 9)).foregroundStyle(Theme.tertiary)
                    }
                }
                if let card = stats.cardOfDay {
                    Text(flipped ? card.back : card.front)
                        .font(.system(size: 11)).foregroundStyle(flipped ? Theme.done : Theme.secondary).lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8).background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.card))
                        .onHover { flipped = $0 }
                        .animation(.easeOut(duration: 0.15), value: flipped)
                        .help("Hover to flip")
                } else {
                    WeekBars(values: stats.week)
                }
            } else {
                Text("Open Anki once so Attending can find your collection.").font(.system(size: 11)).foregroundStyle(Theme.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(width: 270, height: 178, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.black.opacity(0.82)))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.08), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture(count: 2) { anki.openAnki() }
        .environment(\.colorScheme, .dark)
    }
}
