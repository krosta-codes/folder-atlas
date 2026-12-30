// sources: Version.swift
import Foundation
@main struct VersionCheck {
    static func main() throws {
        precondition(AppVersion("v1.10.0")! > AppVersion("1.9.9")!)
        precondition(AppVersion("1.2")! == AppVersion("1.2.0")!)
        for text in ["1.0-beta", "01.2", "", "1..3", "1.2.3.4", "v", "-1"] {
            precondition(AppVersion(text) == nil)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func check(_ busy: Bool = false) -> UpdateResult {
            .check(installed: "1.2.0", checkout: root, busy: busy)
        }
        precondition(check() == .unavailable && check(true) == .deferred)
        for (text, expected) in [("1.2.0", UpdateResult.current), ("1.10.0", .newer("1.10.0")),
                                 ("1.1.9", .ahead), ("2.0.0-rc", .unavailable)] {
            try text.write(to: root.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
            precondition(check() == expected)
        }
        print("PASS numeric update versions, busy, unavailable, current, newer, ahead and invalid sources")
    }
}
