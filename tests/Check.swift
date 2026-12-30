// sources: Scan.swift
import Foundation
import Darwin

@main struct Check {
    struct Snapshot: Equatable {
        let inode: ino_t
        let mode: mode_t
        let size: off_t
        let modifiedSeconds: time_t
        let modifiedNanos: Int
        let contents: Data?
    }

    static func metadata(_ url: URL) throws -> stat {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return value
    }

    // Only used on the tiny link fixture. Never read through symbolic links.
    static func snapshot(_ root: URL) throws -> [String: Snapshot] {
        var entries: [String: Snapshot] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
            let item = root.appendingPathComponent(path)
            let info = try metadata(item)
            let regular = info.st_mode & S_IFMT == S_IFREG
            entries[path] = Snapshot(inode: info.st_ino, mode: info.st_mode, size: info.st_size,
                modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanos: info.st_mtimespec.tv_nsec,
                contents: regular ? try Data(contentsOf: item) : nil)
        }
        return entries
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        do {
            let cached = root.appendingPathComponent("cached", isDirectory: true)
            try fm.createDirectory(at: cached, withIntermediateDirectories: false)
            for i in 0..<12 { try Data([1]).write(to: cached.appendingPathComponent(String(i))) }
            let first = try measure(cached)
            try Data([1,2,3]).write(to: cached.appendingPathComponent("1"))
            let second = try measure(cached)
            try fm.moveItem(at: cached.appendingPathComponent("2"), to: cached.appendingPathComponent("renamed"))
            let third = try measure(cached)
            precondition(first.total == 12 && second.total == 14 && third.files == 12)
            precondition(third.rows.contains { $0.url.lastPathComponent == "renamed" })
            try fm.removeItem(at: cached)
            print("PASS repeat directory scan detects file edits and renames")
        }
        let empty = try measure(root)
        precondition(empty.rows.isEmpty && empty.largest.isEmpty && empty.total == 0 && empty.allocated == 0)
        do {
            _ = try measure(root.appendingPathComponent("missing"))
            fatalError("Missing folder reported as empty")
        } catch {}
        print("PASS empty and missing folders")

        let startup = root.appendingPathComponent("Startup", isDirectory: true)
        for folder in ["Users/test", "Applications", "System/Library", "System/Volumes/Data/Users/test", "Volumes/SSD", "dev", "private/var/vm"] {
            let at = startup.appendingPathComponent(folder, isDirectory: true)
            try fm.createDirectory(at: at, withIntermediateDirectories: true)
            try Data(count: 10).write(to: at.appendingPathComponent("item"))
        }
        let restricted = startup.appendingPathComponent("restricted", isDirectory: true)
        try fm.createDirectory(at: restricted, withIntermediateDirectories: false)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: restricted.path)
        var updates = [ScanProgress]()
        let summary = try measure(startup, systemScan: true, progress: { updates.append($0) })
        try fm.setAttributes([.posixPermissions: 448], ofItemAtPath: restricted.path)
        precondition(summary.files == 3 && summary.total == 30)
        precondition(summary.unreadable == 1 || geteuid() == 0)
        precondition(updates.first?.files == 1 && updates.last?.files == 3 && updates.last?.bytes == 30)
        try fm.removeItem(at: startup)
        print("PASS startup scan boundaries, unreadable directory and real progress totals")
        let nested = root.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        let hidden = nested.appendingPathComponent(".hidden")
        let small = root.appendingPathComponent("small")
        try Data(repeating: 91, count: 21).write(to: hidden)
        try Data(count: 8).write(to: small)
        try fm.linkItem(at: hidden, to: root.appendingPathComponent("z-alias"))
        try fm.createSymbolicLink(at: nested.appendingPathComponent("loop"), withDestinationURL: root)
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: nested)
        let before = try snapshot(root)
        let result = try measure(root)
        let physical = try (metadata(hidden).st_blocks + metadata(small).st_blocks) * 512
        precondition(result.total == 29 && result.files == 2 && result.skipped == 2)
        precondition(result.hardLinks == 1 && result.allocated == physical && result.unknownAllocated == 0)
        precondition(result.rows.map(\.bytes) == [21, 8, 0])
        precondition(result.rows.first?.url.lastPathComponent == "nested")
        precondition(result.largest.map { $0.url.lastPathComponent } == [".hidden", "small"])
        let second = try measure(nested)
        precondition(second.total == 21 && second.hardLinks == 0)
        do {
            _ = try measure(link)
            fatalError("Followed a symlink root")
        } catch {}
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try measure(root)
        }
        do { _ = try await task.value; fatalError("Ignored cancellation") } catch is CancellationError {}
        let after = try snapshot(root)
        precondition(before == after, "Fixture changed during scans")
        print("PASS hidden files, cycle, symlink root, hard links, cancellation and unchanged fixture")

        let sparse = root.appendingPathComponent("sparse")
        try Data([1]).write(to: sparse)
        let handle = try FileHandle(forWritingTo: sparse)
        let size: Int64 = 128 * 1024 * 1024
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
        let disk = try metadata(sparse).st_blocks * 512
        let updated = try measure(root)
        precondition(updated.total == 29 + size && updated.allocated == physical + disk)
        precondition(updated.largest.first?.allocated == disk)
        print("PASS sparse file accounting (\(disk) allocated, \(size) logical)")

        let many = root.appendingPathComponent("many")
        let deep = many.appendingPathComponent("deep")
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        for i in 1...150 {
            let parent = i.isMultiple(of: 2) ? deep : many
            try Data(count: i).write(to: parent.appendingPathComponent("item-\(i)"))
        }
        try Data(count: 150).write(to: many.appendingPathComponent("another"))
        var scope = DirectoryScope()
        precondition(scope.enter(device: 42, inode: 1))
        precondition(!scope.enter(device: 42, inode: 1))
        precondition(!scope.enter(device: 43, inode: 2))
        precondition(scope.enter(device: 42, inode: 2))
        let active = Task.detached {
            var count = 0
            do {
                _ = try measure(many, didMeasure: { n in
                    count = n
                    if n == 7 { withUnsafeCurrentTask { $0?.cancel() } }
                })
                fatalError("Scan continued after cancellation")
            } catch is CancellationError { precondition(count == 7) }
        }
        try await active.value
        print("PASS directory identity, volume boundaries and cancellation after seven files")
        let ranking = try measure(many)
        precondition(ranking.files == 151 && ranking.total == 11475)
        precondition(ranking.largest.allSatisfy { !$0.folder })
        precondition(ranking.largest.map(\.bytes) == [Int64(150)] + (52...150).reversed().map { Int64($0) })
        precondition(ranking.largest.first?.url.lastPathComponent == "another")
        let indexed = try measure(root, indexFrom: 0)
        guard let index = indexed.folders else { fatalError("Missing folder index") }
        let plain = try measure(root)
        precondition(indexed.total == plain.total && index.node(root)?.bytes == indexed.total)
        for folder in [many, deep] {
            let single = try measure(folder)
            guard let node = index.node(folder) else { fatalError("Folder missing from index") }
            precondition(node.bytes == single.total && node.allocated == single.allocated && node.files == single.files)
            precondition(node.entries(in: folder).allSatisfy { $0.url.deletingLastPathComponent().path == folder.path })
        }
        precondition(index.node(many)!.items == 77 && index.node(many)!.rows.count == 40 && index.node(many)!.rows[0].name == "deep")
        precondition(index.trail(to: deep).map(\.lastPathComponent) == [root.lastPathComponent, "many", "deep"])
        let coarse = try measure(root, indexFrom: 1_000_000_000).folders!
        precondition(coarse.nodes.count == 1 && coarse.node(root)?.bytes == indexed.total)
        precondition(ranking.folders == nil)
        print("PASS one indexed scan matches separate folder scans, row limit and size floor")
        print("PASS recursive top 100, stable tie ordering and totals beyond display limit")
    }
}
