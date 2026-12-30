// sources: Rules.swift SafeTrash.swift
import Foundation
import Darwin

@main struct TrashCheck {
    static func metadata(_ file: URL) -> stat {
        var info = stat()
        precondition(lstat(file.path, &info) == 0)
        return info
    }

    static func expectRejection(_ ticket: TrashTicket) {
        do {
            _ = try validatedTrashMove(ticket) { _ in fatalError("Unsafe move attempted") }
            fatalError("Expected refusal")
        } catch { }
    }

    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("folder")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = dir.appendingPathComponent("test")
        try Data([1]).write(to: file)
        let initial = metadata(file)
        let ticket = TrashTicket(url: file, info: initial)!
        for path in ["/tmp/test", "/Volumes/Macintosh HD/private/test", "/Volumes/Macintosh HD/Users/test"] {
            let item = URL(fileURLWithPath: path, isDirectory: false)
            precondition(!reviewAllowed(item) && TrashTicket(url: item, info: initial) == nil)
        }
        let userTemp = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("test", isDirectory: false)
        precondition(reviewAllowed(userTemp) && TrashTicket(url: userTemp, info: initial) != nil)
        var calls = 0
        let simulated = try validatedTrashMove(ticket) { source in
            calls += 1
            precondition(source == file)
            return root
        }
        precondition(simulated == root && calls == 1 && fm.fileExists(atPath: file.path))
        var foreign = initial
        foreign.st_uid &+= 1
        precondition(TrashTicket(url: file, info: foreign) == nil)
        precondition(TrashTicket(url: dir, info: metadata(dir)) == nil)
        let home = fm.homeDirectoryForCurrentUser
        for path in ["Library/Mail/file", ".ssh/key", "Example.app/file", "Library/Caches/../../Library/Mail/file"] {
            precondition(TrashTicket(url: home.appendingPathComponent(path), info: initial) == nil)
        }
        for path in ["Library/Caches/sample", "Library/Logs/sample"] {
            precondition(TrashTicket(url: home.appendingPathComponent(path), info: initial) != nil)
        }
        precondition(TrashTicket(url: URL(fileURLWithPath: "/System/example"), info: initial) == nil)

        let link = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: dir)
        precondition(TrashTicket(url: link, info: metadata(link)) == nil)
        expectRejection(TrashTicket(url: link.appendingPathComponent("test"), info: initial)!)
        let leaf = root.appendingPathComponent("leaf")
        try fm.createSymbolicLink(at: leaf, withDestinationURL: file)
        expectRejection(TrashTicket(url: leaf, info: initial)!)
        var stale = initial
        stale.st_mtimespec.tv_sec -= 1
        expectRejection(TrashTicket(url: file, info: stale)!)
        stale = initial
        stale.st_ctimespec.tv_sec -= 1
        expectRejection(TrashTicket(url: file, info: stale)!)
        try Data([1, 2]).write(to: file)
        expectRejection(ticket)
        let changed = TrashTicket(url: file, info: metadata(file))!
        try Data([2, 1]).write(to: file, options: .atomic)
        expectRejection(changed)
        let fresh = TrashTicket(url: file, info: metadata(file))!
        try fm.linkItem(at: file, to: root.appendingPathComponent("hard"))
        expectRejection(fresh)
        precondition(TrashTicket(url: file, info: metadata(file)) == nil)
        let second = dir.appendingPathComponent("second")
        try Data([2]).write(to: second)
        let valid = TrashTicket(url: second, info: metadata(second))!
        let batch = trashSelection([ticket, valid, valid]) { item in
            try validatedTrashMove(item) { source in
                precondition(source == second)
                calls += 1
                return root
            }
        }
        precondition(batch.count == 2 && calls == 2 && batch[0].failure != nil && batch[1].destination == root)
        precondition(fm.fileExists(atPath: second.path))
        print("PASS Trash safeguards with simulated moves only")
    }
}
