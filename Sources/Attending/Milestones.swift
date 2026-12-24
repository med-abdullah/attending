import AppKit
import SwiftUI
import AttendingCore

// MARK: - Milestone cards

/// Moments worth sharing: an Anki streak hitting a round number, or every reading for an exam
/// checked off. The notch says so once, with a Share button that makes a card.
struct Milestone: Equatable {
    enum Kind: Equatable { case streak(Int), readings(exam: String, pages: Int, chapters: Int) }
    var kind: Kind
    static let streaks = [30, 50, 100, 150, 200, 300, 365, 500, 730, 1000]

    var number: String { switch kind { case .streak(let days): days.formatted(); case .readings(_, let pages, let chapters): pages > 0 ? pages.formatted() : chapters.formatted() } }
    var unit: String { switch kind { case .streak: "days of Anki in a row"; case .readings(_, let pages, _): pages > 0 ? "pages read" : "chapters read" } }
    var heading: String { switch kind { case .streak: "Anki streak"; case .readings(let exam, _, _): exam } }
    var line: String {
        switch kind {
        case .streak(let days): days >= 365 ? "A whole year without missing one." : days >= 100 ? "Triple digits." : "Every single day."
        case .readings(_, let pages, let chapters): pages > 0 && chapters > 0 ? "All \(chapters) chapters. Done before the exam." : "Done before the exam."
        }
    }
    var symbol: String { switch kind { case .streak: "flame.fill"; case .readings: "book.closed.fill" } }
    var tint: Color { switch kind { case .streak: Theme.attention; case .readings: Theme.done } }
    var alertTitle: String { switch kind { case .streak(let days): "\(days)-day Anki streak"; case .readings(let exam, _, _): "Every \(exam) reading is done" } }
    var fileName: String { switch kind { case .streak(let days): "\(days)-day streak"; case .readings(let exam, _, _): "\(exam) readings done" } }
}

struct MilestoneCard: View {
    let milestone: Milestone
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "stethoscope").font(.system(size: 44, weight: .semibold)).foregroundStyle(Color(red: 0.30, green: 0.86, blue: 0.82))
                Text("Attending").font(.system(size: 44, weight: .bold))
            }
            Spacer()
            Image(systemName: milestone.symbol).font(.system(size: 120, weight: .semibold)).foregroundStyle(milestone.tint)
            Text(milestone.heading).font(.system(size: 54, weight: .semibold)).foregroundStyle(.white.opacity(0.65)).padding(.top, 36)
            Text(milestone.number).font(.system(size: 360, weight: .heavy, design: .rounded)).monospacedDigit().foregroundStyle(milestone.tint).minimumScaleFactor(0.4).lineLimit(1)
            Text(milestone.unit).font(.system(size: 64, weight: .bold))
            Text(milestone.line).font(.system(size: 42, weight: .medium)).foregroundStyle(.white.opacity(0.6)).padding(.top, 22)
            Spacer()
            Text("attending · the notch app for med students").font(.system(size: 30, weight: .medium)).foregroundStyle(.white.opacity(0.4))
        }
        .foregroundStyle(.white)
        .padding(90)
        .frame(width: 1080, height: 1920, alignment: .leading)
        .background(
            ZStack {
                LinearGradient(colors: [Color(red: 0.06, green: 0.08, blue: 0.12), .black], startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [milestone.tint.opacity(0.28), .clear], center: .init(x: 0.85, y: 0.12), startRadius: 0, endRadius: 900)
            }
        )
        .environment(\.colorScheme, .dark)
    }
}

@MainActor extension AppModel {
    func celebrate(_ milestone: Milestone) {
        var alert = NotchAlert(title: milestone.alertTitle, subtitle: "Nice. Want a card to share?", symbol: milestone.symbol, color: milestone.tint, target: .study)
        alert.actionTitle = "Share"
        alert.action = { [weak self] in self?.share(milestone) }
        raise(alert, sound: "Glass")
    }
    func share(_ milestone: Milestone) {
        let renderer = ImageRenderer(content: MilestoneCard(milestone: milestone))
        renderer.scale = 1
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Attending", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(milestone.fileName.replacingOccurrences(of: "/", with: "-") + ".png")
        guard (try? png.write(to: file)) != nil else { return }
        shelf.add([file])
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        raise(NotchAlert(title: "Your card is ready", subtitle: "On your Shelf and clipboard · Pictures › Attending", symbol: "photo.fill", color: Theme.done, target: .shelf, image: image, fileURL: file), sound: "Glass")
    }
    /// Right after today's first reviews carry the streak to a round number, once per streak.
    func checkStreakMilestone(_ stats: AnkiService.Stats) {
        guard stats.reviewedToday > 0, Milestone.streaks.contains(stats.streak) else { return }
        let key = "\(stats.streak) \(ActivityLog.dayKey(Date()))"
        guard UserDefaults.standard.string(forKey: "streakMilestone") != key else { return }
        UserDefaults.standard.set(key, forKey: "streakMilestone")
        celebrate(.init(kind: .streak(stats.streak)))
    }
    /// The last reading for an upcoming exam was just checked off.
    func checkReadingsMilestone(_ summary: SheetTracker.Summary) {
        guard let days = summary.daysLeft, let exam = summary.examDate, exam > Date().addingTimeInterval(-86_400), !summary.items.isEmpty, summary.pending.isEmpty else { return }
        var done = UserDefaults.standard.stringArray(forKey: "readingMilestones") ?? []
        guard !done.contains(summary.title) else { return }
        done.append(summary.title)
        UserDefaults.standard.set(Array(done.suffix(40)), forKey: "readingMilestones")
        guard days >= 0 else { return }
        celebrate(.init(kind: .readings(exam: summary.shortName, pages: summary.pagesTotal, chapters: summary.chaptersDone)))
    }
}
