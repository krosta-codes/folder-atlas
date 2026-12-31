import Foundation
import CoreServices

enum LastUsed {
    /// Spotlight has no date for many apps. Dates before 2001 or in the future are not believed either.
    static func valid(_ date: Date?, now: Date) -> Date? {
        guard let date, date.timeIntervalSinceReferenceDate >= 0, date <= now else { return nil }
        return date
    }

    /// Blocks on the metadata store, so call it off the main thread.
    static func read(_ url: URL, now: Date) -> Date? {
        guard let item = MDItemCreateWithURL(nil, url as CFURL) else { return nil }
        return valid(MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date, now: now)
    }

    static func label(_ date: Date?, timeZone: TimeZone = .current) -> String {
        guard let date else { return "Last opened: Unknown" }
        var style = Date.FormatStyle(locale: Locale(identifier: "en_GB"), timeZone: timeZone)
        style = style.day().month(.wide).year()
        return "Last opened " + date.formatted(style)
    }
}

enum LastUsedFilter: CaseIterable {
    case all, threeMonths, sixMonths, oneYear, unknown

    var title: String {
        switch self {
        case .all: "All"
        case .threeMonths: "Not opened for 3 months"
        case .sixMonths: "Not opened for 6 months"
        case .oneYear: "Not opened for 1 year"
        case .unknown: "Unknown date"
        }
    }

    /// A missing date never counts as old.
    func includes(_ date: Date?, now: Date, calendar: Calendar = .current) -> Bool {
        let months: Int
        switch self {
        case .all: return true
        case .unknown: return date == nil
        case .threeMonths: months = 3
        case .sixMonths: months = 6
        case .oneYear: months = 12
        }
        guard let date, let limit = calendar.date(byAdding: .month, value: -months, to: now) else { return false }
        return date <= limit
    }
}
