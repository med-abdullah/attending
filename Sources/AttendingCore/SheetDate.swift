import Foundation

/// A date typed in a sheet arrives as midnight in the sheet's time zone ("Nov 23" from an Eastern
/// sheet is 05:00 UTC). Read on a Mac one zone west, that instant is still Nov 22, so exams and
/// countdowns would land a day early while traveling. This gives the day that was typed, here.
public enum SheetDate {
    public static func day(_ instant: Date) -> Date { day(instant, calendar: .current) }
    public static func day(_ instant: Date, calendar: Calendar) -> Date {
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let parts = utc.dateComponents([.year, .month, .day, .hour], from: instant)
        // Midnight anywhere in the Americas is the early hours of the same day in UTC. Anything else
        // (another part of the world, or a time of day) is read in this Mac's own zone.
        guard let hour = parts.hour, hour <= 12 else { return instant }
        return calendar.date(from: DateComponents(year: parts.year, month: parts.month, day: parts.day)) ?? instant
    }
}
