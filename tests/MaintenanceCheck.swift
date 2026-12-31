// sources: Maintenance.swift SystemCommand.swift
import AppKit
import SwiftUI

extension View {
    // Stand-in for the app's panel style, which cannot be compiled next to a second entry point.
    func atlasPanel() -> some View {
        background(Color(red: 0.055, green: 0.076, blue: 0.14).opacity(0.78))
            .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 21, style: .continuous).strokeBorder(.white.opacity(0.12)))
    }
}

func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

/// Fake runners. Nothing here starts a process.
@MainActor final class Fake {
    var listings: [CommandResult] = []
    var ran: [CommandInvocation] = []
    var asked: [PrivilegedCommand] = []
    var answer = Fake.exit(0)
    var hold: CheckedContinuation<Void, Never>?
    var holds = false

    nonisolated static func exit(_ status: Int32, _ out: String = "", _ err: String = "") -> CommandResult {
        .exited(status: status, output: CommandOutput(stdout: Data(out.utf8), stderr: Data(err.utf8)))
    }

    func model(_ index: MailIndex) -> MaintenanceModel {
        MaintenanceModel(run: { [unowned self] invocation in
            ran.append(invocation)
            return listings.count > 1 ? listings.removeFirst() : listings.first ?? .couldNotLaunch
        }, privileged: { [unowned self] command in
            asked.append(command)
            if holds { await withCheckedContinuation { hold = $0 } }
            return answer
        }, index: index)
    }
}

final class Switch {
    /// Answers for the next "is Mail running" checks; false once used up.
    var answers: [Bool] = []
    var checks = 0
    func running() -> Bool {
        checks += 1
        return answers.isEmpty ? false : answers.removeFirst()
    }
}

@main struct MaintenanceCheck {
    static let header = "Snapshots for volume group containing disk /:\n"
    static func listing(_ count: Int, other: Int = 0) -> CommandResult {
        var text = header
        for number in 0..<count { text += "com.apple.TimeMachine.2026-03-\(String(format: "%02d", number + 1))-101500.local\n" }
        for number in 0..<other { text += "com.apple.os.update-SAMPLE\(number)\n" }
        return Fake.exit(0, text)
    }

    static let fm = FileManager.default
    static let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("atlas-maintenance-" + UUID().uuidString, isDirectory: true)
    static let names = MailIndex.names

    /// An invented Mail folder. File contents say which file they are.
    static func mailFolder(_ versions: [String] = ["V9", "V10"], files: [String] = MailIndex.names) throws -> URL {
        let mail = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: mail, withIntermediateDirectories: true)
        for version in versions {
            let data = mail.appendingPathComponent("\(version)/MailData")
            try fm.createDirectory(at: data, withIntermediateDirectories: true)
            for name in files { try Data("\(version) \(name)".utf8).write(to: data.appendingPathComponent(name)) }
        }
        return mail
    }

    static func contents(_ folder: URL) -> [String: String] {
        var found: [String: String] = [:]
        for name in names {
            if let data = fm.contents(atPath: folder.appendingPathComponent(name).path) {
                found[name] = String(decoding: data, as: UTF8.self)
            }
        }
        return found
    }
    static func original(_ version: String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: names.map { ($0, "\(version) \($0)") })
    }
    static func folders(_ index: MailIndex) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: index.backupRoot.path)) ?? []).sorted()
    }
    static func index(_ mail: URL, _ state: Switch) -> MailIndex {
        var index = MailIndex(mailFolder: mail, isMailRunning: { state.running() })
        index.now = { Date(timeIntervalSince1970: 1_780_000_000) }
        return index
    }
    static func problem(_ work: () throws -> Void) -> MailProblem? {
        do { try work(); return nil } catch { return error as? MailProblem }
    }

    @MainActor static func main() async throws {
        alarm(60)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        parsing()
        try await commands()
        try await snapshots()
        try mailMoves()
        try mailRefusals()
        try await mailModel()
        try await renders()
        print("PASS maintenance: exact commands, honest results, snapshot parsing and counts, Mail index move, rollback, restore, refusals, renders")
    }

    static func parsing() {
        expect(SnapshotList.listing == CommandInvocation(tool: "/usr/bin/tmutil", arguments: ["listlocalsnapshots", "/"]), "listing command")
        expect(SnapshotList.parse(header) == SnapshotList(), "no snapshots")
        expect(SnapshotList.parse("Snapshots for disk /:\ncom.apple.TimeMachine.2018-08-03-130116\n")?.timeMachine.count == 1, "old format")
        let several = SnapshotList.parse(header + "com.apple.TimeMachine.2026-03-02-101500.local\n"
            + "com.apple.os.update-MSUPrepareUpdate\ncom.apple.TimeMachine.2026-03-01-090000.local\ncom.apple.os.update-0A1B\n")!
        expect(several.timeMachine.count == 2 && several.other == 2, "OS update names are not Time Machine snapshots")
        expect(several.timeMachine[0] < several.timeMachine[1], "oldest first")
        let parts = Calendar(identifier: .gregorian).dateComponents([.month, .day, .hour], from: several.timeMachine[0])
        expect(parts.month == 3 && parts.day == 1 && parts.hour == 9, "date read")
        for garbage in ["", "nonsense", "com.apple.TimeMachine.2026-03-01-090000.local", header + "Error: something went wrong\n",
                        header + "com.apple.TimeMachine.yesterday\n", header + "???\n"] {
            expect(SnapshotList.parse(garbage) == nil, "garbage accepted: \(garbage)")
        }
    }

    @MainActor static func commands() async throws {
        let fake = Fake()
        fake.listings = [listing(0)]
        let model = fake.model(index(try mailFolder(), Switch()))
        for (action, command, script) in [
            (MaintenanceAction.dns, PrivilegedCommand.flushDNS,
             "do shell script \"/usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder\" with administrator privileges"),
            (.spotlight, .rebuildSpotlightIndex, "do shell script \"/usr/bin/mdutil -E /\" with administrator privileges")] {
            fake.asked = []
            fake.answer = Fake.exit(0)
            await model.confirm()
            expect(fake.asked.isEmpty, "ran without a confirmation")
            model.ask(action)
            model.dismiss()
            await model.confirm()
            expect(fake.asked.isEmpty, "ran after Cancel")
            model.ask(action)
            expect(fake.asked.isEmpty, "asking already ran it")
            await model.confirm()
            expect(fake.asked == [command], "exact command")
            expect(command.invocation == CommandInvocation(tool: "/usr/bin/osascript",
                arguments: ["-e", "on run argv\n\(script)\nend run"]), "exact arguments")
            expect(model.results[action.card]?.kind == .success && model.running == nil, "success")

            fake.answer = Fake.exit(1, "", "it broke\n")
            model.ask(action)
            expect(model.results[action.card] == nil, "old result cleared")
            await model.confirm()
            expect(model.results[action.card] == MaintenanceResult(kind: .failure, text: "Failed (exit code 1): it broke"),
                   "non-zero exit must be a failure")

            fake.answer = .passwordCancelled
            model.ask(action)
            await model.confirm()
            expect(model.results[action.card] == MaintenanceResult(kind: .unchanged, text: "Cancelled, nothing changed."), "cancelled password")
            fake.answer = .couldNotLaunch
            model.ask(action)
            await model.confirm()
            expect(model.results[action.card]?.kind == .failure, "not started")
        }
        expect(PrivilegedCommand.thinSnapshots.invocation?.arguments
            == ["-e", "on run argv\ndo shell script \"/usr/bin/tmutil thinlocalsnapshots / 999999999999 4\" with administrator privileges\nend run"],
               "thin arguments")
        fake.answer = Fake.exit(0, "/:\n\tIndexing disabled.\n")
        model.ask(.spotlight)
        await model.confirm()
        expect(model.results[.spotlight]?.kind == .unchanged, "indexing off is not a success")
        fake.answer = Fake.exit(0, "/:\n\tError: unknown indexing state.\n")
        model.ask(.spotlight)
        await model.confirm()
        expect(model.results[.spotlight]?.kind == .failure, "mdutil error text")

        // One action at a time.
        fake.asked = []
        fake.answer = Fake.exit(0)
        fake.holds = true
        model.ask(.dns)
        let first = Task { await model.confirm() }
        while fake.hold == nil { await Task.yield() }
        model.ask(.spotlight)
        await model.confirm()
        let reads = fake.ran.count
        await model.refresh()
        expect(model.running == .dns && model.pending == nil && fake.asked == [.flushDNS] && fake.ran.count == reads, "second action while running")
        fake.hold?.resume()
        await first.value
        expect(model.running == nil, "released")
    }

    @MainActor static func snapshots() async throws {
        let fake = Fake()
        let model = fake.model(index(try mailFolder(), Switch()))
        for (result, state) in [(listing(1), 1), (listing(3, other: 2), 3), (listing(0), 0)] {
            fake.listings = [result]
            await model.refresh()
            guard case .listed(let list) = model.snapshots else { expect(false, "listed"); return }
            expect(list.timeMachine.count == state, "count")
        }
        expect(fake.ran.allSatisfy { $0 == SnapshotList.listing } && fake.asked.isEmpty, "listing needs no password")
        for bad in [Fake.exit(1, header), Fake.exit(0, "nonsense"), .timedOut, .couldNotLaunch,
                    .exited(status: 0, output: CommandOutput(stdout: Data(header.utf8), truncated: true))] {
            fake.listings = [bad]
            await model.refresh()
            expect(model.snapshots == .unavailable, "a list that could not be read is not 0")
            model.ask(.snapshots)
            await model.confirm()
            expect(fake.asked.isEmpty && model.results[.snapshots]?.kind == .failure, "no thinning without a list")
        }
        func thin(_ before: CommandResult, _ after: CommandResult, _ answer: CommandResult) async -> MaintenanceResult {
            fake.listings = [before, after]
            fake.answer = answer
            fake.asked = []
            fake.ran = []
            model.ask(.snapshots)
            await model.confirm()
            return model.results[.snapshots]!
        }
        var result = await thin(listing(3, other: 1), listing(0, other: 1), Fake.exit(0))
        expect(fake.asked == [.thinSnapshots] && fake.ran.count == 2, "list, thin, list")
        expect(result == MaintenanceResult(kind: .success, text: "Snapshots thinned. Before: 3. After: 0."), result.text)
        result = await thin(listing(2), listing(2), Fake.exit(0))
        expect(result.kind == .unchanged && result.text.contains("Before: 2. After: 2."), "kept snapshots are not a success")
        result = await thin(listing(2), Fake.exit(1), Fake.exit(0))
        expect(result.kind == .unchanged && result.text.contains("After: Not available."), result.text)
        result = await thin(listing(2), listing(1), Fake.exit(5))
        expect(result.kind == .failure && result.text.contains("exit code 5") && result.text.contains("After: 1."), result.text)
        result = await thin(listing(2), listing(2), .passwordCancelled)
        expect(result.text == "Cancelled, nothing changed." && fake.ran.count == 1, result.text)
        result = await thin(listing(0), listing(0), Fake.exit(0))
        expect(result.text == "Nothing to thin." && fake.asked.isEmpty, "nothing to thin")
    }

    static func mailMoves() throws {
        let state = Switch()
        let mail = try mailFolder(["V2", "V9", "V10"])
        try fm.createDirectory(at: mail.appendingPathComponent("V11"), withIntermediateDirectories: true)
        let index = index(mail, state)
        let data = mail.appendingPathComponent("V10/MailData")
        expect(try index.status() == 10, "V10 is newer than V9")
        try index.rebuild()
        expect(state.checks == 2, "Mail checked twice")
        expect(contents(data).isEmpty, "moved away")
        expect(contents(mail.appendingPathComponent("V9/MailData")) == original("V9"), "older format untouched")
        var backups = try index.backups()
        expect(backups.count == 1 && backups[0].version == 10, "one backup")
        expect(contents(backups[0].folder) == original("V10"), "same bytes in the backup")
        expect(backups[0].bytes == Int64(original("V10").values.reduce(0) { $0 + $1.utf8.count }), "size")
        var info = stat()
        expect(lstat(backups[0].folder.path, &info) == 0 && info.st_mode & 0o777 == 0o700, "private folder")
        expect(problem { try index.rebuild() } == .noIndex, "nothing left to move")

        // Restore with no current index.
        expect(try index.restore(backups[0]) == false, "nothing to keep aside")
        expect(contents(data) == original("V10") && folders(index).isEmpty, "restored")

        // Restore with a current index, at the same second: its own folder, nothing overwritten.
        try index.rebuild()
        for name in names { try Data("new \(name)".utf8).write(to: data.appendingPathComponent(name)) }
        backups = try index.backups()
        expect(try index.restore(backups[0]), "current index kept")
        expect(contents(data) == original("V10"), "old index back")
        backups = try index.backups()
        expect(backups.count == 1 && contents(backups[0].folder).values.allSatisfy { $0.hasPrefix("new ") }
            && contents(backups[0].folder).count == 3, "newer index is a backup")

        // Name collision: an existing folder is never reused.
        let taken = backups[0].folder.lastPathComponent
        try index.rebuild()
        expect(folders(index).count == 2 && folders(index).contains(taken), "second folder: \(folders(index))")
        expect(Set(try index.backups().map { contents($0.folder)["Envelope Index"]! }) == ["new Envelope Index", "V10 Envelope Index"],
               "both kept")

        // Only the main file is needed.
        let single = try mailFolder(["V10"], files: ["Envelope Index"])
        try Self.index(single, Switch()).rebuild()
        expect(contents(single.appendingPathComponent("V10/MailData")).isEmpty, "single file moved")
    }

    static func mailRefusals() throws {
        // Both checks.
        for answers in [[true], [false, true]] {
            let state = Switch()
            state.answers = answers
            let mail = try mailFolder()
            let index = index(mail, state)
            expect(problem { try index.rebuild() } == .mailRunning, "refused while Mail runs: \(answers)")
            expect(contents(mail.appendingPathComponent("V10/MailData")) == original("V10") && folders(index).isEmpty, "nothing moved")
        }
        let state = Switch()
        let mail = try mailFolder()
        let data = mail.appendingPathComponent("V10/MailData")
        try index(mail, state).rebuild()
        for name in names { try Data("new \(name)".utf8).write(to: data.appendingPathComponent(name)) }
        let backup = try index(mail, state).backups()[0]
        let current = contents(data)
        for answers in [[true], [false, true]] {
            state.answers = answers
            expect(problem { try index(mail, state).restore(backup) } == .mailRunning, "restore refused: \(answers)")
            expect(contents(data) == current && folders(index(mail, state)).count == 1, "restore changed nothing")
        }

        // A move that fails part way, at every position.
        for failing in 1...3 {
            let folder = try mailFolder()
            var index = index(folder, Switch())
            let real = index.move
            var count = 0
            index.move = { from, to in
                count += 1
                if count == failing { throw POSIXError(.EIO) }
                try real(from, to)
            }
            expect(problem { try index.rebuild() } == .moveFailed(putBack: true), "move \(failing)")
            expect(contents(folder.appendingPathComponent("V10/MailData")) == original("V10") && folders(index).isEmpty, "rolled back \(failing)")
        }
        // Restore moves three files aside and then three back. Fail each of the six.
        for failing in 1...6 {
            var broken = index(mail, Switch())
            let real = broken.move
            var count = 0
            broken.move = { from, to in
                count += 1
                if count == failing { throw POSIXError(.EIO) }
                try real(from, to)
            }
            expect(problem { try broken.restore(backup) } == .moveFailed(putBack: true), "restore move \(failing)")
            expect(contents(data) == current && contents(backup.folder) == original("V10") && folders(broken).count == 1,
                   "restore rolled back \(failing)")
        }
        // When putting back fails too, say so and lose nothing.
        let stuck = try mailFolder()
        var broken = index(stuck, Switch())
        let real = broken.move
        var count = 0
        broken.move = { from, to in
            count += 1
            if count > 1 { throw POSIXError(.EIO) }
            try real(from, to)
        }
        expect(problem { try broken.rebuild() } == .moveFailed(putBack: false), "not put back")
        let left = contents(stuck.appendingPathComponent("V10/MailData"))
        let saved = contents(broken.backupRoot.appendingPathComponent(folders(broken)[0]))
        expect(left.merging(saved) { a, _ in a } == original("V10"), "every file still exists")

        // An older format is not restored over a newer one.
        try fm.createDirectory(at: mail.appendingPathComponent("V11/MailData"), withIntermediateDirectories: true)
        expect(problem { try index(mail, Switch()).restore(backup) } == .olderFormat(backup: 10, current: 11), "older format")

        // Symbolic links.
        for target in ["V10/MailData/Envelope Index-wal", "V10/MailData", "V10", ""] {
            let folder = try mailFolder()
            let item = target.isEmpty ? folder : folder.appendingPathComponent(target)
            let real = base.appendingPathComponent(UUID().uuidString)
            try fm.moveItem(at: item, to: real)
            try fm.createSymbolicLink(at: item, withDestinationURL: real)
            guard case .symbolicLink = problem({ try index(folder, Switch()).rebuild() }) else {
                expect(false, "link followed: '\(target)'"); return
            }
        }
        let linked = try mailFolder()
        let elsewhere = base.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: index(linked, Switch()).backupRoot, withDestinationURL: elsewhere)
        expect(problem { try index(linked, Switch()).rebuild() } == .symbolicLink(MailIndex.backupFolderName), "linked backup folder")
        expect(contents(linked.appendingPathComponent("V10/MailData")) == original("V10"), "untouched")

        // Unreadable, absent, empty.
        for locked in ["", "V10/MailData"] {
            let folder = try mailFolder()
            let path = locked.isEmpty ? folder.path : folder.appendingPathComponent(locked).path
            expect(chmod(path, 0) == 0, "chmod")
            defer { chmod(path, 0o700) }
            expect(problem { _ = try index(folder, Switch()).status() } == .unreadable, "unreadable: '\(locked)'")
            expect(problem { try index(folder, Switch()).rebuild() } == .unreadable, "no rebuild when unreadable")
        }
        expect(problem { _ = try index(base.appendingPathComponent("absent"), Switch()).status() } == .noMailData, "no Mail folder")
        expect(problem { _ = try index(try mailFolder([]), Switch()).status() } == .noMailData, "no version folder")
        expect(problem { _ = try index(try mailFolder(["V10"], files: []), Switch()).status() } == .noIndex, "no index")
    }

    @MainActor static func mailModel() async throws {
        let state = Switch()
        let mail = try mailFolder()
        let fake = Fake()
        fake.listings = [listing(0)]
        let model = fake.model(index(mail, state))
        await model.refresh()
        expect(model.mail == .ready && model.backups.isEmpty, "ready")
        state.answers = [true]
        model.ask(.mailRebuild)
        await model.confirm()
        expect(model.results[.mail] == MaintenanceResult(kind: .failure, text: MailProblem.mailRunning.message), "running is a refusal")
        model.ask(.mailRebuild)
        await model.confirm()
        expect(model.results[.mail]?.kind == .success && model.backups.count == 1 && model.mail == .problem(.noIndex), "rebuilt and reread")
        model.ask(.mailRestore(model.backups[0]))
        await model.confirm()
        expect(model.results[.mail]?.kind == .success && model.mail == .ready && model.backups.isEmpty, "restored and reread")
        expect(fake.asked.isEmpty, "Mail needs no password")
    }

    @MainActor static func render(_ model: MaintenanceModel, _ name: String, width: CGFloat = 600) throws {
        let host = NSHostingView(rootView: MaintenanceSection(model: model).padding(24).frame(width: width)
            .background(Color(red: 0.044, green: 0.061, blue: 0.125)).environment(\.colorScheme, .dark))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { expect(false, "no image"); return }
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/maintenance-\(name).png"))
    }

    @MainActor static func renders() async throws {
        try fm.createDirectory(atPath: ".build", withIntermediateDirectories: true)
        let state = Switch()
        let mail = try mailFolder()
        try index(mail, state).rebuild()
        for name in names { try Data("new".utf8).write(to: mail.appendingPathComponent("V10/MailData/\(name)")) }
        let fake = Fake()
        fake.listings = [listing(7, other: 1)]
        let model = fake.model(index(mail, state))
        await model.refresh()
        try render(model, "normal")
        model.ask(.snapshots)
        try render(model, "confirmation")
        model.ask(.mailRestore(model.backups[0]))
        try render(model, "confirmation-restore", width: 420)
        model.dismiss()
        fake.holds = true
        model.ask(.spotlight)
        let work = Task { await model.confirm() }
        while fake.hold == nil { await Task.yield() }
        try render(model, "running")
        fake.hold?.resume()
        await work.value
        fake.holds = false
        fake.answer = .passwordCancelled
        model.ask(.dns)
        await model.confirm()
        fake.answer = Fake.exit(0)
        fake.listings = [listing(7, other: 1), listing(0, other: 1)]
        model.ask(.snapshots)
        await model.confirm()
        state.answers = [true]
        model.ask(.mailRebuild)
        await model.confirm()
        try render(model, "results")

        let empty = fake.model(index(try mailFolder(["V10"], files: []), Switch()))
        fake.listings = [listing(0)]
        await empty.refresh()
        try render(empty, "zero")
        let locked = try mailFolder()
        chmod(locked.path, 0)
        defer { chmod(locked.path, 0o700) }
        let unavailable = fake.model(index(locked, Switch()))
        fake.listings = [Fake.exit(1)]
        await unavailable.refresh()
        try render(unavailable, "unavailable")
    }
}
