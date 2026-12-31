// sources: Duplicates.swift
import Foundation
import Darwin

@main struct DuplicateCheck {
    static func main() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("folder")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let a = dir.appendingPathComponent("a")
        let b = dir.appendingPathComponent("b")
        let c = dir.appendingPathComponent("c")
        let d = dir.appendingPathComponent("d")
        let e = dir.appendingPathComponent("e")
        let alias = root.appendingPathComponent("alias")
        let hard = root.appendingPathComponent("hard")
        let link = root.appendingPathComponent("link")
        var data = Data(repeating: 3, count: 300001)
        try data.write(to: a)
        try data.write(to: b)
        data[data.endIndex - 1] = 4
        try data.write(to: c)
        try Data([1]).write(to: d)
        try Data([1]).write(to: e)
        try fm.createSymbolicLink(at: alias, withDestinationURL: dir)
        try fm.createSymbolicLink(at: link, withDestinationURL: a)
        try fm.linkItem(at: a, to: hard)
        let files = [dir, link, alias.appendingPathComponent("a"), e, b, d, a, c, hard, b, root.appendingPathComponent("absent")]
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        let groups = try findDuplicates(files)
        precondition(groups == [[a,b], [d,e]])
        precondition(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == previous)
        let same = try sameContent(a, b), lastByte = try sameContent(a, c)
        let absent = try sameContent(a, root.appendingPathComponent("absent"))
        let symbolic = try sameContent(a, link), throughAlias = try sameContent(a, alias.appendingPathComponent("b"))
        precondition(same && !lastByte && !absent && !symbolic && !throughAlias)
        // A longer file that starts with the same bytes is different, in both directions.
        let longer = root.appendingPathComponent("longer")
        try (Data(contentsOf: a) + Data([9])).write(to: longer)
        let prefix = try sameContent(a, longer), reversed = try sameContent(longer, a)
        precondition(!prefix && !reversed)
        precondition(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == previous)
        var hits = 0
        let again = try findDuplicates(files) { hits += 1 }
        precondition(again == groups && hits >= 5)
        try data.write(to: b)
        let changed = try findDuplicates(files)
        precondition(changed == [[b,c],[d,e]])
        print("PASS incremental hashing and same-size replacement")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try findDuplicates(files)
        }
        do { _ = try await task.value; fatalError("Expected cancellation") } catch is CancellationError {}
        print("PASS exact duplicates across chunks, same-size mismatch, links, missing file, cancellation and thread policy restoration")
    }
}
