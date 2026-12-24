import AppKit
import AttendingCore
import SQLite3
import SwiftUI

// MARK: - Med School Wrapped

/// The semester in review, story style: Anki (read from the collection), readings, questions,
/// focus and the subject that gave you the most trouble, then a card to share.
/// Everything is computed on this Mac from what Attending and Anki already keep.
extension Semester {
    var startKey: String { ActivityLog.dayKey(start) }
    var endKey: String { ActivityLog.dayKey(min(end, Date())) }
}

struct WrappedStats: Equatable {
    var semester: Semester
    var allTime = 0, reviews = 0, ankiMinutes = 0, ankiDays = 0, bestStreak = 0
    var bestDay: Date?, bestDayCount = 0
    /// Share of reviews done between 10 PM and 4 AM.
    var lateShare = 0.0
    /// The hour of the day (0–23) and weekday (1 = Sunday) with the most reviews.
    var peakHour: Int?, peakWeekday: Int?
    /// Reviews per month, oldest first, with short month names.
    var months: [(String, Int)] = []
    var pages = 0, chapters = 0, exams = 0
    var questions = 0, focusMinutes = 0, studyMinutes = 0
    var nemesis: String?, nemesisMisses = 0
    var allTimeMinutes = 0, since: Date?
    /// Worth its own slide only when there's clearly more than this semester.
    var showsAllTime: Bool { allTime > reviews * 5 / 4 }

    static func == (a: WrappedStats, b: WrappedStats) -> Bool {
        a.semester == b.semester && a.reviews == b.reviews && a.pages == b.pages && a.questions == b.questions && a.focusMinutes == b.focusMinutes
    }
    var ankiHours: String { ankiMinutes < 120 ? "\(ankiMinutes) minutes" : "\(Int((Double(ankiMinutes) / 60).rounded())) hours" }
    /// "143 hours, about 640 a day."
    var ankiTime: String { "\(ankiHours), about \((reviews / max(1, ankiDays)).formatted()) a day." }
    var isEmpty: Bool { reviews + pages + questions + focusMinutes + studyMinutes == 0 }

    /// A title for the semester, from what stood out.
    var title: (name: String, line: String) {
        if reviews > 0, lateShare >= 0.3 { return ("The Night Owl", "\(Int((lateShare * 100).rounded()))% of your reviews happened after 10 PM.") }
        if bestStreak >= 60 { return ("The Machine", "\(bestStreak) days in a row.") }
        if reviews >= 20_000 { return ("The Grinder", "\(reviews.formatted()) reviews in one semester.") }
        if pages >= 1_500 { return ("The Bookworm", "\(pages.formatted()) pages in one semester.") }
        if questions >= 1_000 { return ("The Question Bank", "\(questions.formatted()) questions answered.") }
        if bestStreak >= 21 { return ("The Consistent One", "\(bestStreak)-day streak. Showing up is the skill.") }
        return ("The Attending", "You showed up all semester.")
    }
}

@MainActor extension AppModel {
    /// Builds the semester's numbers; Anki is read off the main thread.
    func wrappedStats(for semester: Semester = .wrapping()) async -> WrappedStats {
        var stats = WrappedStats(semester: semester)
        let (start, end) = (semester.startKey, semester.endKey)
        stats.focusMinutes = activity.total("focus", from: start, to: end)
        stats.questions = activity.total("questions", from: start, to: end)
        stats.studyMinutes = activity.total(ScreenTime.Category.study.logKey, from: start, to: end) / 60
        // Readings: every tracker whose exam falls in the semester, checked-off pages in full.
        for case .loaded(let summary) in sheets.states.values {
            guard let exam = summary.examDate, exam >= semester.start, exam <= semester.end.addingTimeInterval(86_400) else { continue }
            stats.pages += summary.pagesDone
            stats.chapters += summary.chaptersDone
            stats.exams += 1
        }
        stats.pages = max(stats.pages, activity.total("pages", from: start, to: end))
        let misses = weakTopics.misses.filter { $0.day >= start && $0.day <= end }
        let bySubject = Dictionary(grouping: misses, by: \.subject).mapValues { $0.reduce(0) { $0 + $1.count } }
        if let worst = bySubject.max(by: { $0.value < $1.value }) { stats.nemesis = worst.key; stats.nemesisMisses = worst.value }
        if let path = anki.collectionPath {
            let range = (semester.start, min(semester.end.addingTimeInterval(86_400), Date()))
            if let anki = await Task.detached(priority: .userInitiated, operation: { WrappedAnki.read(path: path, from: range.0, to: range.1) }).value {
                stats.allTime = anki.allTime; stats.allTimeMinutes = anki.allTimeMinutes; stats.since = anki.since; stats.reviews = anki.reviews; stats.ankiMinutes = anki.minutes; stats.ankiDays = anki.days; stats.bestStreak = anki.bestStreak
                stats.bestDay = anki.bestDay; stats.bestDayCount = anki.bestDayCount; stats.lateShare = anki.lateShare; stats.months = anki.months
                stats.peakHour = anki.peakHour; stats.peakWeekday = anki.peakWeekday
            }
        }
        // Screen time started partway through (or misses another computer): a study total smaller
        // than the flashcards alone would only confuse, so it's left out.
        if stats.studyMinutes < stats.ankiMinutes { stats.studyMinutes = 0 }
        return stats
    }

    func showWrapped() { wrappedWindow.show(model: self) }

    /// Saves the summary card (1080 × 1920, story size) to Pictures › Attending, the Shelf and the clipboard.
    func shareWrapped(_ stats: WrappedStats) {
        let renderer = ImageRenderer(content: WrappedShareCard(stats: stats))
        renderer.scale = 1
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Attending", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Med School Wrapped \(stats.semester.name).png")
        guard (try? png.write(to: file)) != nil else { return }
        shelf.add([file])
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        raise(NotchAlert(title: "Your Wrapped is ready to share", subtitle: "On your Shelf and clipboard · Pictures › Attending", symbol: "sparkles", color: Theme.done, target: .shelf, image: image, fileURL: file), sound: "Glass")
    }
}

/// The semester's Anki numbers, straight from the collection's review log.
enum WrappedAnki {
    struct Result: Sendable { var since: Date?; var allTimeMinutes = 0, allTime = 0, reviews = 0, minutes = 0, days = 0, bestStreak = 0, bestDayCount = 0; var bestDay: Date?; var lateShare = 0.0; var months: [(String, Int)] = []; var peakHour: Int?, peakWeekday: Int? }

    nonisolated static func read(path: String, from start: Date, to end: Date) -> Result? {
        var db: OpaquePointer?
        let uriPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) != SQLITE_OK || sqlite3_exec(db, "SELECT 1 FROM col LIMIT 1", nil, nil, nil) != SQLITE_OK {
            sqlite3_close(db); db = nil
            guard sqlite3_open_v2("file:\(uriPath)?immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { sqlite3_close(db); return nil }
        }
        guard let db else { return nil }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 800)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, time FROM revlog WHERE id >= ?1 AND id < ?2 AND ease > 0", -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(start.timeIntervalSince1970 * 1000))
        sqlite3_bind_int64(statement, 2, Int64(end.timeIntervalSince1970 * 1000))
        let calendar = Calendar.current
        var result = Result()
        var perDay: [Date: Int] = [:], perMonth: [Date: Int] = [:]
        var late = 0, milliseconds: Int64 = 0
        var hours = [Int](repeating: 0, count: 24), weekdays = [Int](repeating: 0, count: 8)
        while sqlite3_step(statement) == SQLITE_ROW {
            let date = Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 0)) / 1000)
            milliseconds += min(sqlite3_column_int64(statement, 1), 60_000) // Anki caps answer time at 60 s
            result.reviews += 1
            let hour = calendar.component(.hour, from: date)
            if hour >= 22 || hour < 4 { late += 1 }
            hours[hour] += 1
            // Anki's day starts at 4 AM: a 1 AM review counts toward the day before.
            let day = calendar.startOfDay(for: date.addingTimeInterval(-4 * 3600))
            perDay[day, default: 0] += 1
            weekdays[calendar.component(.weekday, from: day)] += 1
            if let month = calendar.date(from: calendar.dateComponents([.year, .month], from: day)) { perMonth[month, default: 0] += 1 }
        }
        var total: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT count(), min(id), sum(min(time, 60000)) FROM revlog WHERE ease > 0", -1, &total, nil) == SQLITE_OK, sqlite3_step(total) == SQLITE_ROW {
            result.allTime = Int(sqlite3_column_int64(total, 0))
            if result.allTime > 0 { result.since = Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(total, 1)) / 1000) }
            result.allTimeMinutes = Int(sqlite3_column_int64(total, 2) / 60_000)
        }
        sqlite3_finalize(total)
        guard result.reviews > 0 else { return result }
        result.minutes = Int(milliseconds / 60_000)
        result.days = perDay.count
        result.peakHour = hours.indices.max { hours[$0] < hours[$1] }
        result.peakWeekday = weekdays.indices.max { weekdays[$0] < weekdays[$1] }
        result.lateShare = Double(late) / Double(result.reviews)
        if let best = perDay.max(by: { $0.value < $1.value }) { result.bestDay = best.key; result.bestDayCount = best.value }
        var run = 0, previous: Date?
        for day in perDay.keys.sorted() {
            run = previous.flatMap { calendar.date(byAdding: .day, value: 1, to: $0) } == day ? run + 1 : 1
            result.bestStreak = max(result.bestStreak, run)
            previous = day
        }
        result.months = perMonth.keys.sorted().map { ($0.formatted(.dateTime.month(.abbreviated)), perMonth[$0] ?? 0) }
        return result
    }
}

// MARK: - Window

/// A phone-shaped story window in the middle of the screen, easy to screen-record.
@MainActor final class WrappedWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    /// `preset` shows given numbers instead of this Mac's (for checks).
    func show(model: AppModel, preset: WrappedStats? = nil) {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(); return }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 405, height: 720), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.level = .floating
        window.delegate = self
        // A phone-shaped story: no traffic lights (the X in the corner closes it; Esc works too).
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(button)?.isHidden = true }
        window.contentView = NSHostingView(rootView: WrappedView(model: model, preset: preset, close: { [weak window] in window?.close() }))
        window.center()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) { window = nil }
    /// The window as a PNG (for checks and video captures).
    func snapshot(to url: URL) {
        guard let view = window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

// MARK: - Story

struct WrappedView: View {
    let model: AppModel
    var preset: WrappedStats?
    let close: () -> Void
    @State private var stats: WrappedStats?
    @State private var index = 0
    @State private var started = Date()
    @State private var paused = false
    private let slideSeconds = 4.2

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let stats {
                let slides = Self.slides(for: stats)
                let slide = slides[min(index, slides.count - 1)]
                WrappedSlideView(slide: slide, stats: stats).id(index)
                    .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: 1.04)), removal: .opacity))
                VStack(spacing: 0) {
                    progress(count: slides.count)
                    Spacer()
                    if slide.kind == .summary {
                        HStack(spacing: 10) {
                            PillButton(title: "Save and share", symbol: "square.and.arrow.up", tint: Theme.done, prominent: true) { model.shareWrapped(stats) }
                            PillButton(title: "Watch again", symbol: "arrow.counterclockwise") { go(to: 0) }
                        }.padding(.bottom, 22)
                    }
                }
                // Tap the right side for next, the left side for back (like a story).
                HStack(spacing: 0) {
                    Color.clear.contentShape(Rectangle()).onTapGesture { go(to: max(0, index - 1)) }
                    Color.clear.contentShape(Rectangle()).onTapGesture { go(to: min(slides.count - 1, index + 1)) }
                }
                .padding(.bottom, slide.kind == .summary ? 70 : 0)
                .padding(.top, 40)
                TimelineView(.periodic(from: .now, by: 0.1)) { context in
                    Color.clear.onChange(of: context.date) { _, now in
                        guard !paused, index < slides.count - 1, now.timeIntervalSince(started) >= slideSeconds else { return }
                        go(to: index + 1)
                    }
                }
            } else {
                VStack(spacing: 14) {
                    ProgressView().controlSize(.small)
                    Text("Wrapping your semester…").font(.system(size: 13)).foregroundStyle(Theme.secondary)
                }
            }
            VStack {
                HStack {
                    Spacer()
                    IconButton(symbol: "xmark", help: "Close", size: 26, tint: Theme.secondary) { close() }
                }.padding(.top, 34).padding(.horizontal, 12)
                Spacer()
            }
        }
        .preferredColorScheme(.dark)
        .frame(width: 405, height: 720)
        .task { stats = if let preset { preset } else { await model.wrappedStats() }; started = Date() }
        .onKeyPress(.rightArrow) { go(to: index + 1); return .handled }
        .onKeyPress(.leftArrow) { go(to: max(0, index - 1)); return .handled }
        .onKeyPress(.space) { paused.toggle(); started = Date(); return .handled }
        .onKeyPress(.escape) { close(); return .handled }
    }

    private func go(to target: Int) {
        guard let stats else { return }
        let last = Self.slides(for: stats).count - 1
        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) { index = min(max(0, target), last) }
        started = Date()
    }

    private func progress(count: Int) -> some View {
        TimelineView(.periodic(from: .now, by: 0.05)) { context in
            HStack(spacing: 4) {
                ForEach(0..<count, id: \.self) { i in
                    GeometryReader { geo in
                        let fill = i < index ? 1 : i > index ? 0 : (index == count - 1 ? 1 : min(1, context.date.timeIntervalSince(started) / slideSeconds))
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.22))
                            Capsule().fill(Color.white).frame(width: geo.size.width * fill)
                        }
                    }.frame(height: 3)
                }
            }
            .padding(.horizontal, 14).padding(.top, 14)
        }
    }

    static func slides(for stats: WrappedStats) -> [WrappedSlide] {
        var slides = [WrappedSlide(kind: .intro)]
        if stats.isEmpty { return [WrappedSlide(kind: .empty)] }
        if stats.reviews > 0, stats.showsAllTime { slides.append(.init(kind: .allTime)) }
        if stats.reviews > 0 { slides.append(.init(kind: .reviews)) }
        if stats.bestStreak > 1 { slides.append(.init(kind: .streak)) }
        if stats.peakHour != nil, stats.reviews >= 200 { slides.append(.init(kind: .hour)) }
        if stats.pages > 0 { slides.append(.init(kind: .pages)) }
        if stats.questions > 0 || stats.focusMinutes >= 60 || stats.studyMinutes >= 60 { slides.append(.init(kind: .grind)) }
        if stats.nemesis != nil { slides.append(.init(kind: .nemesis)) }
        slides.append(.init(kind: .title))
        slides.append(.init(kind: .summary))
        return slides
    }
}

struct WrappedSlide: Equatable {
    enum Kind { case empty, intro, allTime, reviews, streak, hour, pages, grind, nemesis, title, summary }
    var kind: Kind
    var colors: [Color] {
        switch kind {
        case .empty, .intro: [Color(red: 0.05, green: 0.27, blue: 0.29), Color(red: 0.02, green: 0.05, blue: 0.10)]
        case .allTime: [Color(red: 0.36, green: 0.16, blue: 0.66), Color(red: 0.05, green: 0.03, blue: 0.15)]
        case .reviews: [Color(red: 0.10, green: 0.22, blue: 0.55), Color(red: 0.03, green: 0.04, blue: 0.14)]
        case .streak: [Color(red: 0.62, green: 0.27, blue: 0.06), Color(red: 0.12, green: 0.04, blue: 0.02)]
        case .hour: [Color(red: 0.08, green: 0.34, blue: 0.44), Color(red: 0.02, green: 0.05, blue: 0.10)]
        case .pages: [Color(red: 0.08, green: 0.40, blue: 0.25), Color(red: 0.02, green: 0.08, blue: 0.05)]
        case .grind: [Color(red: 0.32, green: 0.16, blue: 0.62), Color(red: 0.06, green: 0.03, blue: 0.14)]
        case .nemesis: [Color(red: 0.55, green: 0.10, blue: 0.18), Color(red: 0.10, green: 0.02, blue: 0.04)]
        case .title: [Color(red: 0.30, green: 0.86, blue: 0.82), Color(red: 0.04, green: 0.20, blue: 0.30)]
        case .summary: [Color(red: 0.07, green: 0.08, blue: 0.11), Color.black]
        }
    }
}

/// One slide: a big number that counts up, a line above it and a line below.
struct WrappedSlideView: View {
    let slide: WrappedSlide
    let stats: WrappedStats
    @State private var shown = false

    var body: some View {
        ZStack {
            LinearGradient(colors: slide.colors, startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            Circle().fill(slide.colors[0].opacity(0.55)).frame(width: 420).blur(radius: 90).offset(x: shown ? 110 : -60, y: shown ? -220 : -120)
                .animation(.easeInOut(duration: 6), value: shown)
            content.padding(.horizontal, 30)
        }
        .onAppear { withAnimation(.spring(response: 0.7, dampingFraction: 0.8).delay(0.08)) { shown = true } }
    }

    @ViewBuilder private var content: some View {
        switch slide.kind {
        case .empty:
            VStack(spacing: 16) {
                Image(systemName: "stethoscope").font(.system(size: 52, weight: .semibold)).foregroundStyle(Color(red: 0.30, green: 0.86, blue: 0.82))
                Text("Nothing to wrap yet").font(.system(size: 30, weight: .heavy))
                Text("Wrapped is made from your Anki reviews, readings and questions. Open Anki once on this Mac, or add a reading tracker in Study, and your \(stats.semester.name) shows up here.")
                    .font(.system(size: 15)).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center)
            }.rise(shown)
        case .intro:
            VStack(spacing: 18) {
                Image(systemName: "stethoscope").font(.system(size: 64, weight: .semibold)).foregroundStyle(Color(red: 0.30, green: 0.86, blue: 0.82))
                    .scaleEffect(shown ? 1 : 0.3).rotationEffect(.degrees(shown ? 0 : -40))
                Text("Med School\nWrapped").font(.system(size: 46, weight: .heavy)).multilineTextAlignment(.center)
                Text(stats.semester.name).font(.system(size: 20, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
            }.rise(shown)
        case .allTime:
            stat(top: "You've done", value: stats.allTime, unit: "Anki reviews",
                 bottom: [stats.since.map { "Since \($0.formatted(.dateTime.month(.wide).year()))" }, stats.allTimeMinutes >= 120 ? "\((stats.allTimeMinutes / 60).formatted()) hours of flashcards" : nil].compactMap { $0 }.joined(separator: " · "))
        case .reviews:
            stat(top: "This semester you did", value: stats.reviews, unit: "Anki reviews",
                 bottom: stats.ankiTime) { months }
        case .streak:
            stat(top: "Your longest streak", value: stats.bestStreak, unit: "days in a row",
                 bottom: stats.bestDay.map { "Biggest day: \($0.formatted(.dateTime.month(.wide).day())) · \(stats.bestDayCount.formatted()) reviews" } ?? "")
        case .hour:
            VStack(spacing: 14) {
                Text("Your hour is").font(.system(size: 20, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
                Text(Self.clock(stats.peakHour ?? 0)).font(.system(size: 76, weight: .heavy, design: .rounded))
                    .scaleEffect(shown ? 1 : 1.4).opacity(shown ? 1 : 0)
                Text("That's when you do the most Anki").font(.system(size: 20, weight: .bold)).multilineTextAlignment(.center)
                if let day = stats.peakWeekday, (1...7).contains(day) {
                    Text("And \(Calendar.current.weekdaySymbols[day - 1])s are your biggest day.").font(.system(size: 15)).foregroundStyle(.white.opacity(0.7))
                }
            }.rise(shown)
        case .pages:
            stat(top: "You read", value: stats.pages, unit: "pages",
                 bottom: stats.exams > 0 ? "\(stats.chapters) chapters across \(stats.exams) exam\(stats.exams == 1 ? "" : "s")." : "Every one of them checked off.")
        case .grind:
            if stats.questions > 0 {
                stat(top: "You answered", value: stats.questions, unit: "practice questions",
                     bottom: stats.focusMinutes > 0 ? "And focused for \(WeekCard.hours(stats.focusMinutes)) with the timer." : "")
            } else if stats.focusMinutes >= 60 {
                stat(top: "You focused for", value: stats.focusMinutes / 60, unit: "hours",
                     bottom: "Timer on. Phone down.")
            } else {
                stat(top: "You spent", value: stats.studyMinutes / 60, unit: "hours studying",
                     bottom: "In Anki, your readings and question banks on this Mac.")
            }
        case .nemesis:
            VStack(spacing: 14) {
                Text("Your nemesis").font(.system(size: 20, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
                Text(stats.nemesis ?? "").font(.system(size: 64, weight: .heavy)).minimumScaleFactor(0.5).lineLimit(1)
                    .scaleEffect(shown ? 1 : 1.6).opacity(shown ? 1 : 0)
                Text("\(stats.nemesisMisses) missed questions. Next semester it's yours.").font(.system(size: 16)).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center)
            }.rise(shown)
        case .title:
            VStack(spacing: 16) {
                Text("Your semester title").font(.system(size: 18, weight: .semibold)).foregroundStyle(.black.opacity(0.6))
                Text(stats.title.name).font(.system(size: 48, weight: .heavy)).foregroundStyle(.black).multilineTextAlignment(.center)
                    .scaleEffect(shown ? 1 : 0.6).opacity(shown ? 1 : 0)
                Text(stats.title.line).font(.system(size: 17, weight: .medium)).foregroundStyle(.black.opacity(0.7)).multilineTextAlignment(.center)
            }.rise(shown)
        case .summary:
            WrappedSummary(stats: stats, scale: 0.34).rise(shown)
        }
    }

    static func clock(_ hour: Int) -> String { "\(hour % 12 == 0 ? 12 : hour % 12) \(hour < 12 ? "AM" : "PM")" }

    private var months: some View {
        let top = max(1, stats.months.map(\.1).max() ?? 1)
        return HStack(alignment: .bottom, spacing: 10) {
            ForEach(Array(stats.months.enumerated()), id: \.offset) { i, month in
                VStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 4).fill(.white.opacity(0.9))
                        .frame(width: 26, height: shown ? max(4, 90 * CGFloat(month.1) / CGFloat(top)) : 4)
                        .animation(.spring(response: 0.7, dampingFraction: 0.75).delay(0.3 + Double(i) * 0.08), value: shown)
                    Text(month.0).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.65))
                }
            }
        }.frame(height: 116)
    }

    private func stat<Extra: View>(top: String, value: Int, unit: String, bottom: String, @ViewBuilder extra: () -> Extra = { EmptyView() }) -> some View {
        VStack(spacing: 12) {
            Text(top).font(.system(size: 20, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
            Text((shown ? value : 0).formatted()).font(.system(size: 76, weight: .heavy, design: .rounded)).monospacedDigit()
                .contentTransition(.numericText(value: Double(shown ? value : 0)))
                .animation(.easeOut(duration: 1.4), value: shown)
                .minimumScaleFactor(0.5).lineLimit(1)
            Text(unit).font(.system(size: 22, weight: .bold))
            if !bottom.isEmpty { Text(bottom).font(.system(size: 15)).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center).padding(.top, 6) }
            extra().padding(.top, 14)
        }.rise(shown)
    }
}

private extension View {
    func rise(_ shown: Bool) -> some View { opacity(shown ? 1 : 0).offset(y: shown ? 0 : 24) }
}

/// The share card's content at any scale: 1 for the 1080 × 1920 image, smaller in the story.
struct WrappedSummary: View {
    let stats: WrappedStats
    var scale: CGFloat = 1
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14 * scale) {
                Image(systemName: "stethoscope").font(.system(size: 44 * scale, weight: .semibold)).foregroundStyle(Color(red: 0.30, green: 0.86, blue: 0.82))
                Text("Med School Wrapped").font(.system(size: 44 * scale, weight: .bold))
            }
            Text(stats.semester.name).font(.system(size: 38 * scale, weight: .medium)).foregroundStyle(.white.opacity(0.55)).padding(.top, 6 * scale)
            Text(stats.title.name).font(.system(size: 96 * scale, weight: .heavy)).foregroundStyle(Color(red: 0.30, green: 0.86, blue: 0.82))
                .minimumScaleFactor(0.5).lineLimit(1).padding(.top, 70 * scale)
            VStack(alignment: .leading, spacing: 34 * scale) {
                ForEach(rows.prefix(6), id: \.1) { value, label in row(value, label) }
            }.padding(.top, 70 * scale)
            Spacer(minLength: 0)
            if stats.months.count > 1 {
                let top = max(1, stats.months.map(\.1).max() ?? 1)
                HStack(alignment: .bottom, spacing: 26 * scale) {
                    ForEach(Array(stats.months.enumerated()), id: \.offset) { _, month in
                        VStack(spacing: 12 * scale) {
                            RoundedRectangle(cornerRadius: 10 * scale).fill(Color(red: 0.30, green: 0.86, blue: 0.82).opacity(0.85))
                                .frame(width: 74 * scale, height: max(8 * scale, 220 * scale * CGFloat(month.1) / CGFloat(top)))
                            Text(month.0).font(.system(size: 28 * scale, weight: .semibold)).foregroundStyle(.white.opacity(0.5))
                        }
                    }
                }.padding(.bottom, 60 * scale)
            }
            Text("Attending, the free app for med students").font(.system(size: 34 * scale, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
            Text("med-abdullah.github.io/attending").font(.system(size: 34 * scale, weight: .medium)).foregroundStyle(Color(red: 0.30, green: 0.86, blue: 0.82)).padding(.top, 8 * scale)
        }
        .foregroundStyle(.white)
        .padding(90 * scale)
        .frame(width: 1080 * scale, height: 1920 * scale, alignment: .topLeading)
    }
    /// The numbers worth showing off, best first; the card has room for six.
    private var rows: [(String, String)] {
        var rows: [(String, String)] = []
        if stats.reviews > 0 { rows.append((stats.reviews.formatted(), "Anki reviews · \(stats.ankiHours)")) }
        if stats.reviews > 0, stats.showsAllTime { rows.append((stats.allTime.formatted(), "all time")) }
        if stats.bestDayCount > 0 { rows.append((stats.bestDayCount.formatted(), "on my biggest day")) }
        if stats.bestStreak > 1 { rows.append(("\(stats.bestStreak)", "day streak")) }
        if stats.pages > 0 { rows.append((stats.pages.formatted(), "pages read")) }
        if stats.questions > 0 { rows.append((stats.questions.formatted(), "questions")) }
        if let nemesis = stats.nemesis { rows.append((nemesis, "my nemesis")) }
        if stats.focusMinutes >= 60 { rows.append((WeekCard.hours(stats.focusMinutes), "focused")) }
        else if stats.studyMinutes >= 60 { rows.append(("\(stats.studyMinutes / 60)h", "studying")) }
        if stats.reviews >= 200, let hour = stats.peakHour { rows.append((WrappedSlideView.clock(hour), "is my hour")) }
        return rows
    }
    private func row(_ value: String, _ label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 22 * scale) {
            Text(value).font(.system(size: 104 * scale, weight: .bold, design: .rounded)).monospacedDigit()
            Text(label).font(.system(size: 42 * scale, weight: .medium)).foregroundStyle(.white.opacity(0.62))
        }
    }
}

struct WrappedShareCard: View {
    let stats: WrappedStats
    var body: some View {
        WrappedSummary(stats: stats)
            .background(
                ZStack {
                    LinearGradient(colors: [Color(red: 0.06, green: 0.08, blue: 0.12), .black], startPoint: .top, endPoint: .bottom)
                    Circle().fill(Color(red: 0.07, green: 0.35, blue: 0.36).opacity(0.7)).frame(width: 1100).blur(radius: 220).offset(x: 380, y: -700)
                }
            )
            .environment(\.colorScheme, .dark)
    }
}

/// On Home near the semester's end: one line that opens Wrapped.
struct WrappedBanner: View {
    let model: AppModel
    @AppStorage("wrappedDismissed") private var dismissed = ""
    var body: some View {
        let semester = Semester.wrapping()
        if semester.isWrapSeason(), dismissed != semester.name {
            Button { model.showWrapped() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles").font(.system(size: 13, weight: .bold)).foregroundStyle(Color(red: 0.30, green: 0.86, blue: 0.82))
                    Text("Your \(semester.name) Wrapped is here").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("Watch").font(.system(size: 11, weight: .bold)).foregroundStyle(.black)
                        .padding(.horizontal, 11).frame(height: 22).background(Capsule().fill(Color(red: 0.30, green: 0.86, blue: 0.82)))
                    IconButton(symbol: "xmark", help: "Hide until next semester", size: 20) { dismissed = semester.name }
                }
                .padding(.horizontal, 12).frame(height: 40)
                .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(
                    LinearGradient(colors: [Color(red: 0.05, green: 0.27, blue: 0.29).opacity(0.85), Theme.card], startPoint: .leading, endPoint: .trailing)))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }
}
