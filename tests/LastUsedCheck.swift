// sources: LastUsed.swift
import Foundation

@main struct LastUsedCheck {
    static func main() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func day(_ y: Int, _ m: Int, _ d: Int, _ second: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12, second: second))!
        }
        let now = day(2026, 5, 31)
        precondition(LastUsed.valid(nil, now: now) == nil)
        precondition(LastUsed.valid(now.addingTimeInterval(1), now: now) == nil, "future")
        precondition(LastUsed.valid(Date(timeIntervalSinceReferenceDate: -1), now: now) == nil, "before 2001")
        precondition(LastUsed.valid(Date(timeIntervalSince1970: 0), now: now) == nil)
        precondition(LastUsed.valid(now, now: now) == now)
        for filter in LastUsedFilter.allCases {
            let included = filter.includes(nil, now: now, calendar: calendar)
            precondition(included == (filter == .all || filter == .unknown), "missing date in \(filter.title)")
        }
        // Calendar months: three before 31 May is 28 February, not 90 days.
        let edges: [(LastUsedFilter, Date, Date)] = [
            (.threeMonths, day(2026, 2, 28), day(2026, 2, 28, 1)),
            (.sixMonths, day(2025, 11, 30), day(2025, 11, 30, 1)),
            (.oneYear, day(2025, 5, 31), day(2025, 5, 31, 1))]
        for (filter, old, recent) in edges {
            precondition(filter.includes(old, now: now, calendar: calendar), "boundary \(filter.title)")
            precondition(!filter.includes(recent, now: now, calendar: calendar), "inside \(filter.title)")
            precondition(!LastUsedFilter.unknown.includes(old, now: now, calendar: calendar))
        }
        let utc = calendar.timeZone
        precondition(LastUsed.label(day(2026, 3, 12), timeZone: utc) == "Last opened 12 March 2026")
        precondition(LastUsed.label(nil) == "Last opened: Unknown")
        print("PASS last opened: missing, future and pre-2001 dates, calendar boundaries, labels")
    }
}
