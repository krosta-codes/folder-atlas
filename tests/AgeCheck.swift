// sources: Scan.swift
import Foundation
import Darwin

@main struct AgeCheck {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let year = 365 * 86_400
    static var today: Int { Int(now.timeIntervalSince1970) }

    static func file(_ url: URL, bytes: Int, modified: Int, accessed: Int) throws {
        try Data(count: bytes).write(to: url)
        var times = [timespec(tv_sec: accessed, tv_nsec: 0), timespec(tv_sec: modified, tv_nsec: 0)]
        guard utimensat(AT_FDCWD, url.path, &times, 0) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func names(_ list: [Entry]) -> [String] { list.map { $0.url.lastPathComponent } }
        let old = today - 2 * year, recent = today - 86_400

        let cases = root.appendingPathComponent("cases", isDirectory: true)
        try fm.createDirectory(at: cases, withIntermediateDirectories: false)
        for i in 0..<100 { try file(cases.appendingPathComponent("new-\(i)"), bytes: 1000 + i, modified: recent, accessed: recent) }
        try file(cases.appendingPathComponent("old-small"), bytes: 1, modified: old, accessed: old)
        try file(cases.appendingPathComponent("opened-lately"), bytes: 2, modified: old, accessed: recent)
        try file(cases.appendingPathComponent("changed-lately"), bytes: 3, modified: recent, accessed: old)
        try file(cases.appendingPathComponent("future-modified"), bytes: 4, modified: today + year, accessed: old)
        try file(cases.appendingPathComponent("future-opened"), bytes: 5, modified: old, accessed: today + 1)
        try file(cases.appendingPathComponent("no-modified"), bytes: 6, modified: 0, accessed: old)
        try file(cases.appendingPathComponent("no-opened"), bytes: 7, modified: old, accessed: 0)
        try file(cases.appendingPathComponent("edge-in"), bytes: 8, modified: today - year, accessed: today - year)
        try file(cases.appendingPathComponent("edge-out"), bytes: 9, modified: old, accessed: today - year + 1)
        let report = try measure(cases, now: now)
        precondition(report.largest.count == 100 && !names(report.largest).contains("old-small"))
        precondition(names(report.untouched) == ["edge-in", "old-small"], "untouched: \(names(report.untouched))")
        print("PASS small old file listed, recent access or change, future and missing dates excluded, exact boundary")

        let first = report.untouched[0]
        precondition(first.modified == today - year && first.accessed == today - year && !first.lastTouch.opened)
        precondition(report.rows.first { $0.url.lastPathComponent == "opened-lately" }?.lastTouch.opened == true)
        precondition(report.rows.first { $0.url.lastPathComponent == "opened-lately" }?.lastTouch.seconds == recent)
        // The same tree judged later: the one-second margin is now enough.
        let later = try measure(cases, now: now + 1)
        precondition(names(later.untouched) == ["edge-out", "edge-in", "old-small"])

        let many = root.appendingPathComponent("many", isDirectory: true)
        try fm.createDirectory(at: many, withIntermediateDirectories: false)
        for i in 1...150 { try file(many.appendingPathComponent("item-\(i)"), bytes: i, modified: old, accessed: old - i) }
        try file(many.appendingPathComponent("another"), bytes: 150, modified: old, accessed: old)
        let ranked = try measure(many, now: now)
        precondition(ranked.untouched.map(\.bytes) == [Int64(150)] + (52...150).reversed().map { Int64($0) })
        precondition(names(Array(ranked.untouched.prefix(2))) == ["another", "item-150"])
        precondition(names(ranked.untouched) == names(ranked.largest))
        precondition(!ranked.untouched[1].lastTouch.opened && ranked.untouched[1].lastTouch.seconds == old)
        print("PASS untouched list keeps the top 100 in size order with stable ties")
    }
}
