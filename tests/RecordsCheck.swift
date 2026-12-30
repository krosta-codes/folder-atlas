// sources: Scan.swift Rules.swift SafeTrash.swift Duplicates.swift Review.swift Records.swift
import Foundation
@main struct RecordsCheck {
    static func main() throws {
        let suite = "atlas.fixture." + UUID().uuidString
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let store = Records(d)
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/atlas-" + UUID().uuidString)
        let logs = root.appendingPathComponent("Logs")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let first = logs.appendingPathComponent("old.log")
        try Data([1, 2, 3]).write(to: first)
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("another"))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 3600)], ofItemAtPath: first.path)
        let report = try smartScan(root: root, compare: true) { _,_ in }
        precondition(report.storage.total == 6 && report.cleanup?.items.count == 1 && report.duplicates?.groups == 1)
        let light = try smartScan(root: root, compare: false) { _,_ in }
        precondition(light.duplicates == nil && !light.compared)
        precondition(store.recommend(report.cleanup)?.contains("logs") == true)
        store.ignore(first)
        precondition(store.recommend(report.cleanup) == nil)
        precondition(Records(d).ignored == [Records.fingerprint(first)] && !store.ignored.contains(first.path))
        precondition(report.cleanup?.visibleItems(ignoring: store.ignored).isEmpty == true)
        store.resetIgnored()
        precondition(report.cleanup?.visibleItems(ignoring: store.ignored).count == 1)
        precondition(store.ignored.isEmpty)
        for i in 0...105 { store.record(ActivityRecord("Storage", i, 5)) }
        precondition(store.history.count == 100 && store.history.first?.files == 105)
        store.learn(first, delta: 2)
        precondition(store.recommend(report.cleanup)?.contains("past choices") == true)
        store.clear()
        precondition(d.object(forKey: "categoryVotes") == nil)
        d.set(false, forKey: "saveActivity")
        store.record(ActivityRecord("Storage", 0, 0))
        precondition(store.history.isEmpty)
        print("PASS combined scan, optional comparison, ignored file hashes, history limit, opt-out and reset")
    }
}
