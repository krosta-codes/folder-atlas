// sources: Rules.swift SafeTrash.swift Duplicates.swift KeepOne.swift
import Foundation
import Darwin

/// Every move here is a rename inside the temporary folder. Nothing reaches the real Trash.
@main struct KeepOneCheck {
    static let fm = FileManager.default
    static let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    static var count = 0

    static func folder() throws -> URL {
        count += 1
        let dir = root.appendingPathComponent("case\(count)")
        try fm.createDirectory(at: dir.appendingPathComponent("binned"), withIntermediateDirectories: true)
        return dir
    }

    static func write(_ dir: URL, _ name: String, _ byte: UInt8 = 7, size: Int = 200_000) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: byte, count: size).write(to: url)
        return url
    }

    static func ticket(_ url: URL) -> TrashTicket {
        var info = stat()
        precondition(lstat(url.path, &info) == 0)
        return TrashTicket(url: url, info: info)!
    }

    static func files(_ urls: [URL]) -> [KeepFile] { urls.map { KeepFile(url: $0, ticket: ticket($0)) } }

    static func plan(_ groups: [[KeepFile]], _ selected: [URL], _ kind: KeepKind = .identical) -> KeepPlan {
        switch planKeepOne(groups: groups, selected: Set(selected), kind: kind) {
        case .success(let plan): return plan
        case .failure(let refusal): fatalError("Unexpected refusal: " + refusal.message)
        }
    }

    static func refusal(_ groups: [[KeepFile]], _ selected: [URL], _ kind: KeepKind = .identical,
                        contains text: String, line: UInt = #line) {
        switch planKeepOne(groups: groups, selected: Set(selected), kind: kind) {
        case .success: fatalError("Expected a refusal", line: line)
        case .failure(let refusal): precondition(refusal.message.contains(text), refusal.message, line: line)
        }
    }

    /// The injected move: the same checks as the real one, then a rename into "binned".
    static func binned(_ ticket: TrashTicket) throws -> URL {
        try validatedTrashMove(ticket) { source in
            precondition(source.path.hasPrefix(root.path + "/"))
            var bin = source.deletingLastPathComponent()
            while !fm.fileExists(atPath: bin.appendingPathComponent("binned").path) { bin.deleteLastPathComponent() }
            precondition(bin.path.hasPrefix(root.path + "/"))
            let target = bin.appendingPathComponent("binned/" + UUID().uuidString)
            try fm.moveItem(at: source, to: target)
            return target
        }
    }

    static func there(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }

    static func main() async throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try wholeGroups()
        try otherNames()
        try changesBeforeTheMove()
        try changesDuringTheRun()
        try similarPhotos()
        try await cancellation()
        try selectedElsewhere()
        helpers()
        try scale()
        precondition(cloneSpaceNotice.contains("APFS clones"))
        print("PASS keep-one rule: groups, spellings, links, changes before and during a run, photos, cancel, selection")
    }

    static func wholeGroups() throws {
        let dir = try folder()
        let a = try write(dir, "a"), b = try write(dir, "b"), c = try write(dir, "c")
        let d = try write(dir, "d", 8), e = try write(dir, "e", 8)
        let groups = [files([a, b, c]), files([d, e])]
        refusal(groups, [a, b, c], contains: "group 1")
        refusal(groups, [a, d, e], contains: "group 2")
        refusal(groups, [a, b, c, d, e], contains: "group 1")
        refusal(groups, [], contains: "Nothing is selected")
        refusal(groups, [dir.appendingPathComponent("stranger")], contains: "not part of these results")
        refusal([[KeepFile(url: a, ticket: nil), files([b])[0]]], [a], contains: "cannot be moved")
        // A ticket for some other file must never stand in.
        refusal([[KeepFile(url: a, ticket: ticket(c)), files([b])[0]]], [a], contains: "cannot be moved")
        refusal([files([a, a])], [a], contains: "no other copy")
        refusal([files([a])], [a], contains: "no other copy")
        // A file in two groups: each group has to keep one.
        refusal([files([a, b]), files([b, c])], [a, b], contains: "group 1")
        refusal([files([a, b]), files([b, c])], [b, c], contains: "group 2")
        let results = moveKeepingOne(plan(groups + [files([a, b])], [b, c, e, e]), perform: binned)
        precondition(results.count == 3 && results.allSatisfy { $0.destination != nil && $0.failure == nil })
        precondition(there(a) && there(d) && !there(b) && !there(c) && !there(e))
    }

    static func otherNames() throws {
        let dir = try folder()
        let a = try write(dir, "inner/a"), b = try write(dir, "inner/b")
        let alias = dir.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: dir.appendingPathComponent("inner"))
        let aliased = alias.appendingPathComponent("a")
        let dotted = URL(fileURLWithPath: dir.path + "/inner/../inner/a")
        let short = URL(fileURLWithPath: String(a.path.dropFirst("/private".count)))
        for other in [aliased, dotted, short] {
            precondition(other.path != a.path)
            refusal([[files([a])[0], KeepFile(url: other, ticket: nil)]], [a], contains: "no other copy")
        }
        let upper = dir.appendingPathComponent("inner/A")
        if there(upper) {
            refusal([files([a, upper])], [a], contains: "no other copy")
            // Both spellings selected is one move.
            precondition(plan([files([a, upper, b])], [a, upper]).sources.count == 1)
            // Another group holds the same file under its other name, and nothing else.
            refusal([files([a, b]), files([upper])], [a], contains: "group 2")
        }

        // Tickets first: the real one refuses files that already have two names.
        let fresh = try write(dir, "solo"), held = KeepFile(url: fresh, ticket: ticket(fresh))
        let hard = dir.appendingPathComponent("hard")
        try fm.linkItem(at: fresh, to: hard)
        refusal([[held, KeepFile(url: hard, ticket: nil)]], [fresh], contains: "no other copy")
        let symbolic = dir.appendingPathComponent("symbolic")
        try fm.createSymbolicLink(at: symbolic, withDestinationURL: a)
        refusal([[files([a])[0], KeepFile(url: symbolic, ticket: nil)]], [a], contains: "no other copy")
        let gone = dir.appendingPathComponent("gone")
        refusal([[files([a])[0], KeepFile(url: gone, ticket: nil)]], [a], contains: "no other copy")
        refusal([[files([a])[0], KeepFile(url: dir, ticket: nil)]], [a], contains: "no other copy")
        let trashed = try write(dir, ".Trash/a")
        refusal([[files([a])[0], KeepFile(url: trashed, ticket: nil)]], [a], contains: "no other copy")
    }

    /// Plans with two good files, changes the disk, then expects the selected file to stay.
    static func refusedAfter(_ expected: String, line: UInt = #line, _ change: (URL, URL, URL) throws -> Void) throws {
        let dir = try folder()
        let keeper = try write(dir, "keeper"), other = try write(dir, "other")
        let planned = plan([files([keeper, other])], [other])
        try change(dir, keeper, other)
        var moves = 0
        let results = moveKeepingOne(planned) { moves += 1; return try binned($0) }
        precondition(moves == 0 && results.count == 1 && results[0].destination == nil, line: line)
        precondition(results[0].failure!.contains(expected), results[0].failure!, line: line)
    }

    static func changesBeforeTheMove() throws {
        let differs = "no longer matches", none = "no other copy is left", changed = "changed since the scan"
        try refusedAfter(differs) { _, keeper, other in
            // Same size and same modification date, one byte differs.
            let date = try fm.attributesOfItem(atPath: keeper.path)[.modificationDate] as! Date
            var data = try Data(contentsOf: keeper)
            data[100_000] = 1
            let handle = try FileHandle(forWritingTo: keeper)
            try handle.write(contentsOf: data)
            try handle.close()
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: keeper.path)
            let size = try fm.attributesOfItem(atPath: keeper.path)[.size] as! Int
            precondition(size == 200_000 && there(other))
        }
        try refusedAfter(differs) { _, keeper, _ in try Data(repeating: 1, count: 200_000).write(to: keeper, options: .atomic) }
        try refusedAfter(differs) { _, keeper, _ in precondition(truncate(keeper.path, 10) == 0) }
        try refusedAfter(differs) { _, keeper, _ in
            try (Data(contentsOf: keeper) + Data([1])).write(to: keeper)
        }
        try refusedAfter(none) { _, keeper, _ in try fm.removeItem(at: keeper) }
        try refusedAfter(none) { dir, keeper, _ in
            try fm.moveItem(at: keeper, to: dir.appendingPathComponent("elsewhere"))
            try fm.createSymbolicLink(at: keeper, withDestinationURL: dir.appendingPathComponent("elsewhere"))
        }
        try refusedAfter(changed) { _, _, other in try Data(repeating: 2, count: 200_000).write(to: other) }
        try refusedAfter(changed) { _, keeper, other in
            // Both changed the same way: equal bytes, but not what was reviewed.
            for url in [keeper, other] { try Data(repeating: 2, count: 50).write(to: url) }
        }
        try refusedAfter(changed) { _, keeper, other in
            precondition(unlink(keeper.path) == 0)
            try fm.linkItem(at: other, to: keeper)
        }
        // The selected file takes the kept file's place: one file is left, so it stays.
        try refusedAfter(changed) { _, keeper, other in precondition(rename(other.path, keeper.path) == 0) }

        // A changed first choice is replaced by another unselected copy, checked the same way.
        let dir = try folder()
        let a = try write(dir, "a"), b = try write(dir, "b"), c = try write(dir, "c")
        let planned = plan([files([a, b, c])], [c])
        try Data([1]).write(to: a)
        let results = moveKeepingOne(planned, perform: binned)
        precondition(results[0].destination != nil && there(a) && there(b) && !there(c))
    }

    static func changesDuringTheRun() throws {
        for (damage, expected) in [("rewrite", "no longer matches"), ("delete", "no other copy")] {
            let dir = try folder()
            let keeper = try write(dir, "keeper"), first = try write(dir, "first"), second = try write(dir, "second")
            var moves = 0
            let results = moveKeepingOne(plan([files([keeper, first, second])], [first, second])) { ticket in
                let target = try binned(ticket)
                moves += 1
                if damage == "delete" { try fm.removeItem(at: keeper) }
                else { try Data(repeating: 9, count: 200_000).write(to: keeper) }
                return target
            }
            precondition(moves == 1 && results.count == 2 && results[0].destination != nil)
            precondition(results[1].destination == nil && results[1].failure!.contains(expected))
            precondition(there(second))
        }
        // One refused file does not stop the others, and a failing move is reported as failed.
        let dir = try folder()
        let a = try write(dir, "a"), b = try write(dir, "b"), c = try write(dir, "c")
        let d = try write(dir, "d", 8), e = try write(dir, "e", 8)
        let planned = plan([files([a, b, c]), files([d, e])], [b, c, e])
        try Data([1]).write(to: b)
        struct Failed: LocalizedError { var errorDescription: String? { "Move failed." } }
        let results = moveKeepingOne(planned) { ticket in
            if ticket.url == c { throw Failed() }
            return try binned(ticket)
        }
        precondition(results.map(\.source) == [b, c, e])
        precondition(results.map { $0.destination != nil } == [false, false, true])
        precondition(results[1].failure == "Move failed." && there(b) && there(c) && !there(e))
    }

    static func selectedElsewhere() throws {
        // A selected file of another group takes a kept file's name after planning.
        var dir = try folder()
        var k = try write(dir, "k"), m = try write(dir, "m")
        // Same bytes everywhere, so only the identity check can refuse this.
        var s = try write(dir, "s"), t = try write(dir, "t")
        var planned = plan([files([k, m]), files([t, s])], [m, s])
        precondition(rename(s.path, k.path) == 0)
        var moves = 0
        var results = moveKeepingOne(planned) { moves += 1; return try binned($0) }
        precondition(moves == 0 && results.allSatisfy { $0.destination == nil } && there(k) && there(m))

        // A file that already differs from its ticket at planning time never moves.
        dir = try folder()
        k = try write(dir, "k"); m = try write(dir, "m")
        s = try write(dir, "s", 8); t = try write(dir, "t", 8)
        let groups = [files([k, m]), files([t, s])]
        try Data(repeating: 8, count: 200_000).write(to: s)
        planned = plan(groups, [m, s])
        results = moveKeepingOne(planned, perform: binned)
        precondition(results.map { $0.destination != nil } == [true, false] && there(s))
        precondition(results[1].failure!.contains("changed since the scan"))
    }

    static func scale() throws {
        let dir = try folder()
        var groups: [[KeepFile]] = [], selected: [URL] = []
        for group in 0..<1000 {
            let urls = try (0..<5).map { try write(dir, "g\(group)-\($0)", UInt8(group % 251), size: 16) }
            groups.append(files(urls))
            selected += urls.dropFirst()
        }
        let clock = ContinuousClock()
        var start = clock.now
        let planned = plan(groups, selected)
        let planning = clock.now - start
        start = clock.now
        let results = moveKeepingOne(planned, perform: binned)
        let running = clock.now - start
        print("5000 files: planning \(planning), moving \(running)")
        fflush(stdout)
        precondition(results.count == 4000 && results.allSatisfy { $0.destination != nil })
        precondition(groups.allSatisfy { there($0[0].url) })
        precondition(planning < .seconds(1) && running < .seconds(15))
    }

    static func similarPhotos() throws {
        let dir = try folder()
        let a = try write(dir, "a.jpg", 1, size: 100), b = try write(dir, "b.jpg", 2, size: 150)
        let c = try write(dir, "c.jpg", 3, size: 170)
        refusal([files([a, b])], [a, b], .similar, contains: "no other similar photo")
        // Different content is fine: nothing claims the photos are equal.
        var results = moveKeepingOne(plan([files([a, b, c])], [c], .similar), perform: binned)
        precondition(results[0].destination != nil && !there(c))

        var planned = plan([files([a, b])], [b], .similar)
        try Data([4]).write(to: a)
        results = moveKeepingOne(planned, perform: binned)
        precondition(results[0].destination == nil && there(b))
        let message = results[0].failure!
        precondition(message.contains("similar") && !message.contains("identical") && !message.contains("copy"))
        refusal([[KeepFile(url: a, ticket: ticket(b)), files([b])[0]]], [b], .similar, contains: "no other similar photo")

        planned = plan([files([a, b])], [b], .similar)
        try fm.removeItem(at: a)
        results = moveKeepingOne(planned, perform: binned)
        precondition(results[0].destination == nil && there(b))

        // Without a ticket only presence can be checked, and an emptied file does not count.
        let d = try write(dir, "d.jpg", 4, size: 90)
        planned = plan([[KeepFile(url: d, ticket: nil), files([b])[0]]], [b], .similar)
        precondition(truncate(d.path, 0) == 0)
        results = moveKeepingOne(planned, perform: binned)
        precondition(results[0].destination == nil && there(b))
    }

    static func cancellation() async throws {
        let dir = try folder()
        let a = try write(dir, "a"), b = try write(dir, "b"), c = try write(dir, "c"), d = try write(dir, "d")
        let planned = plan([files([a, b, c, d])], [b, c, d])
        let (results, moves) = await Task { () -> ([TrashOutcome], Int) in
            var moves = 0
            let results = moveKeepingOne(planned) { ticket in
                let target = try binned(ticket)
                moves += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return target
            }
            return (results, moves)
        }.value
        precondition(moves == 1 && results.count == 3 && results[0].destination != nil && !there(b))
        precondition(results.dropFirst().allSatisfy { $0.destination == nil && $0.failure!.contains("stopped") })
        precondition(there(a) && there(c) && there(d))
    }

    static func helpers() {
        func file(_ name: String, _ time: TimeInterval?) -> DatedFile {
            DatedFile(url: URL(fileURLWithPath: "/private/tmp/" + name), date: time.map { Date(timeIntervalSince1970: $0) })
        }
        func names(_ keep: KeepChoice, _ groups: [[DatedFile]]) -> [String] {
            selectAllBut(keep, in: groups).map(\.lastPathComponent).sorted()
        }
        let group = [file("b", 2), file("a", 1), file("c", 3)]
        precondition(names(.newest, [group]) == ["a", "b"] && names(.oldest, [group]) == ["b", "c"])
        let equal = [file("z", 5), file("x", 5), file("y", 5)]
        for order in [equal, equal.reversed()] {
            precondition(names(.newest, [order]) == ["y", "z"] && names(.oldest, [order]) == ["y", "z"])
        }
        let partly = [file("a", nil), file("b", 1), file("c", 2)]
        precondition(names(.newest, [partly]) == ["b"] && names(.oldest, [partly]) == ["c"])
        precondition(names(.newest, [[file("a", nil), file("b", nil)]]) == [])
        precondition(names(.oldest, [[file("a", nil), file("b", 1)]]) == [])
        precondition(names(.newest, [[file("a", 1)], []]) == [])
        precondition(names(.newest, [[file("a", 1), file("a", 1)]]) == [])
        precondition(names(.newest, [[file("a", 1), file("b", 2)], [file("b", 2), file("c", 3)]]) == ["a"])
        precondition(names(.newest, [group, [file("d", 9), file("e", 8)]]) == ["a", "b", "e"])
    }
}
