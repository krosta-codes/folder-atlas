// sources: Scan.swift Rules.swift FileRequest.swift
import Foundation
@main struct DiscoveryCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/atlas-query-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        for name in ["Mix.MOV","other.mp3",".hidden.mov"] {
            try Data(repeating: 0, count: 2100).write(to: root.appendingPathComponent(name))
        }
        let results = try FileRequest("videos over 2 KB").search([root])
        let old = try FileRequest("videos older than 10 days").search([root])
        let named = try FileRequest("files named mix").search([root])
        precondition(results.map(\.url) == named.map(\.url) && named.count == 1 && old.isEmpty)
        precondition(FileRequest("audio over 20 MB").minimum == 20000000)
        precondition(!SchedulePolicy.due(hours: 0, last: 0, now: 86400))
        precondition(SchedulePolicy.due(hours: 168, last: 0, now: 604800))
        precondition(!SchedulePolicy.warn(free: 1, threshold: 10, last: 1, now: 86400))
        precondition(SchedulePolicy.warn(free: 1, threshold: 10, last: 0, now: 86400))
        print("PASS local file query, hidden file exclusion, scheduling and alert cooldown")
    }
}
