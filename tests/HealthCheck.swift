// sources: Health.swift Monitor.swift MonitorDetail.swift Readings.swift TopApps.swift SpeedTest.swift SystemCommand.swift Scan.swift Maintenance.swift AtlasPanel.swift
import Foundation

@main struct HealthCheck {
    static func main() throws {
        let start = HealthTicks(busy: 80, idle: 20)
        precondition(HealthTicks(busy: 90, idle: 50).percent(since: start) == 25)
        precondition(start.percent(since: start) == nil)
        precondition(HealthTicks(busy: 2, idle: 25).percent(since: start) == nil)
        precondition(atlasRate(["in": 60, "out": 30], since: ["in": 10, "out": 20], seconds: 2) == 30)
        precondition(atlasRate(["in": 0], since: ["in": 99], seconds: 1) == nil)
        precondition(atlasRate(["in": 1], since: [:], seconds: 1) == nil)
        let split = MemorySplit(app: 7, wired: 3, compressed: 2, cached: 100, free: 1000)
        precondition(usedMemory({ split }) == 12 && usedMemory({ split }) == split.used, "menu and panel count memory differently")
        precondition(usedMemory({ nil }) == nil)
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let good = dir.appendingPathComponent("good.plist")
        let bytes = try PropertyListSerialization.data(fromPropertyList: ["Label": "demo"], format: .binary, options: 0)
        try bytes.write(to: good)
        try Data("invalid".utf8).write(to: dir.appendingPathComponent("bad.plist"))
        try fm.createSymbolicLink(at: dir.appendingPathComponent("link.plist"), withDestinationURL: good)
        let result = atlasStartup([(dir, "fixture"), (dir.appendingPathComponent("missing"), "absent")], validate: true)
        precondition(result.inaccessible == 1 && result.items.map(\.issue) == [true, false])
        let after = try Data(contentsOf: good)
        precondition(after == bytes)
        print("PASS CPU, network, memory definition, startup inventory and plist checks on fixtures")
    }
}
