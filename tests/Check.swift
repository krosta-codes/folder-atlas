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

        let empty = try measure(root)
        precondition(empty.rows.isEmpty && empty.largest.isEmpty && empty.total == 0 && empty.allocated == 0)
        do {
            _ = try measure(root.appendingPathComponent("missing"))
            fatalError("Missing folder reported as empty")
        } catch {}
        print("PASS empty and missing folders")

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
        print("PASS recursive top 100, stable tie ordering and totals beyond display limit")
    }
}
