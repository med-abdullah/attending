import Foundation

/// A school term, for Med School Wrapped.
public struct Semester: Equatable, Sendable {
    public var name: String
    public var start: Date
    public var end: Date
    /// Wrapped stays up this many days after a semester ends.
    public static let afterglow = 31

    /// Fall (Aug–Dec), Spring (Jan–May) or Summer (Jun–Jul) containing `date`.
    public static func containing(_ date: Date = Date(), calendar: Calendar = .current) -> Semester {
        let year = calendar.component(.year, from: date), month = calendar.component(.month, from: date)
        func day(_ m: Int, _ d: Int) -> Date { calendar.date(from: DateComponents(year: year, month: m, day: d)) ?? date }
        switch month {
        case 1...5: return Semester(name: "Spring \(year)", start: day(1, 1), end: day(5, 31))
        case 6...7: return Semester(name: "Summer \(year)", start: day(6, 1), end: day(7, 31))
        default: return Semester(name: "Fall \(year)", start: day(8, 1), end: day(12, 31))
        }
    }
    /// The one Wrapped is about: the semester that just ended for its first weeks after, so it
    /// doesn't turn into an empty Spring on January 1; otherwise the current one so far.
    public static func wrapping(_ date: Date = Date(), calendar: Calendar = .current) -> Semester {
        let current = containing(date, calendar: calendar)
        guard let before = calendar.date(byAdding: .day, value: -1, to: current.start) else { return current }
        let last = containing(before, calendar: calendar)
        let since = calendar.dateComponents([.day], from: last.end, to: calendar.startOfDay(for: date)).day ?? .max
        // A short summer isn't worth holding back the fall for.
        return since <= afterglow && !last.name.hasPrefix("Summer") ? last : current
    }
    /// The month before the semester ends and the weeks after: Home offers Wrapped then.
    public func isWrapSeason(_ date: Date = Date(), calendar: Calendar = .current) -> Bool {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: end).day ?? .max
        return (-Semester.afterglow...30).contains(days)
    }
}
