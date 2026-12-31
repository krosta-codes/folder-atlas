// sources: Scan.swift Rules.swift SafeTrash.swift Duplicates.swift Review.swift
import Foundation

@main struct ReviewCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func file(_ path: String, _ contents: String, age: Double = 90) throws -> URL {
            let item = root.appendingPathComponent(path)
            try fm.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: item)
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-age * 86400)], ofItemAtPath: item.path)
            return item
        }
        let old = try file("Logs/archive.log", "review")
        let current = try file("Logs/current.log", "review", age: 1)
        _ = try file("Sample.app/Logs/private.log", "review")
        _ = try file("OneDrive/Logs/exclude.log", "review")
        _ = try file("Projects/different", "other!")
        try fm.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: old)
        let clean = try review(root, duplicates: false)
        precondition(clean.items.map(\.url) == [old])
        guard let ticket = clean.items.first?.ticket else { fatalError("Expected reviewable synthetic file") }
        let matches = try review(root, duplicates: true)
        precondition(matches.groups == 1 && Set(matches.items.map(\.url)) == [old, current])
        precondition(matches.items.allSatisfy { $0.ticket?.url == $0.url && $0.group == 1 && $0.modified != nil && $0.blocked == nil })
        let docs = try file("Documents/pair.txt", "identical")
        let download = try file("Downloads/pair.txt", "identical")
        _ = try file("Library/Caches/atlas/item.cache", "cache")
        _ = try file("Library/Logs/archive.log", "log")
        _ = try file("Downloads/archive.dmg", "image")
        let automatic = try reviewFolders(reviewLocations(home: root, duplicates: false), duplicates: false)
        precondition(automatic.items.count == 3)
        var updates = [ScanProgress]()
        let pairs = try reviewFolders(reviewLocations(home: root, duplicates: true), duplicates: true,
                                      progress: { updates.append($0) })
        precondition(Set(pairs.items.map(\.url)) == [docs, download] && pairs.skipped == 4)
        precondition(updates.last?.files == pairs.checked)
        print("PASS automatic cleanup, duplicate grouping across roots and missing locations")
        try Data("changed".utf8).write(to: old)
        do {
            _ = try validatedTrashMove(ticket) { _ in fatalError("Accepted a changed file") }
            fatalError("Missing validation error")
        } catch {}
        print("PASS end-to-end candidate and duplicate isolation, exclusions and stale review")
    }
}
