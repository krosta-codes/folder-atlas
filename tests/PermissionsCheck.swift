// sources: Permissions.swift SystemCommand.swift
import AppKit
import SwiftUI
import SQLite3

/// Records what would have run. Nothing is ever started.
final class FakeRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = [CommandInvocation]()
    var result = CommandResult.exited(status: 0, output: CommandOutput())
    var effect: () -> Void = {}
    var seen: [CommandInvocation] { lock.withLock { calls } }
    func run(_ invocation: CommandInvocation) async -> CommandResult {
        lock.withLock { calls.append(invocation) }
        effect()
        return result
    }
}

@main struct PermissionsCheck {
    static let fm = FileManager.default
    static let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("atlas-tcc-" + UUID().uuidString, isDirectory: true)
    static let schema = """
        CREATE TABLE access (service TEXT NOT NULL, client TEXT NOT NULL, client_type INTEGER NOT NULL,
          auth_value INTEGER, auth_reason INTEGER, auth_version INTEGER, csreq BLOB, policy_id INTEGER,
          indirect_object_identifier_type INTEGER, indirect_object_identifier TEXT NOT NULL DEFAULT 'UNUSED',
          indirect_object_code_identity BLOB, flags INTEGER, last_modified INTEGER);
        """

    static func sql(_ url: URL, _ text: String) {
        var database: OpaquePointer?
        precondition(sqlite3_open(url.path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        precondition(sqlite3_exec(database, text, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database)))
    }

    static func row(_ service: String, _ client: String, _ type: Int = 0, _ value: String = "2", _ target: String = "UNUSED") -> String {
        "INSERT INTO access (service, client, client_type, auth_value, indirect_object_identifier_type, indirect_object_identifier) "
            + "VALUES ('kTCCService\(service)', '\(client)', \(type), \(value), 0, '\(target)');"
    }

    static func database(_ name: String, _ text: String) -> URL {
        let folder = base.appendingPathComponent(name, isDirectory: true)
        try! fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("TCC.db")
        sql(url, text)
        return url
    }

    static func state(of url: URL) -> [String: Data] {
        let folder = url.deletingLastPathComponent()
        var result = [String: Data]()
        for name in try! fm.contentsOfDirectory(atPath: folder.path) {
            result[name] = (try? Data(contentsOf: folder.appendingPathComponent(name))) ?? Data()
        }
        return result
    }

    static func main() async throws {
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        reading()
        unreadable()
        arguments()
        try await resets()
        try await renders()
        print("PASS values, both databases, unreadable and unknown layouts, no writes, three arguments, refused IDs, reset results, renders")
    }

    static func reading() {
        let system = database("system", schema
            + row("Accessibility", "org.example.zero", 0, "0")
            + row("SystemPolicyAllFiles", "org.example.one", 0, "1")
            + row("ListenEvent", "org.example.two", 0, "2")
            + row("ScreenCapture", "org.example.three", 0, "3")
            + row("Accessibility", "org.example.seven", 0, "7")
            + row("Accessibility", "org.example.null", 0, "NULL")
            + row("Accessibility", "org.example.word", 0, "'yes'")
            + row("Accessibility", "/usr/local/bin/sample", 1)
            + row("Accessibility", "org.example.odd", 9)
            + row("Calendar", "org.example.other"))
        let user = database("user", schema
            + row("Camera", "org.example.cam")
            + row("Microphone", "org.example.mic")
            + row("AppleEvents", "org.example.script", 0, "2", "org.example.finder"))
        let before = (state(of: system), state(of: user))
        let found = TCCStore.snapshot(TCCDatabases(system: system, user: user))
        precondition(state(of: system) == before.0 && state(of: user) == before.1, "reading changed files")
        precondition(found.readableCount == 2 && !found.needsFullDiskAccess && found.entries.count == 12)
        func entry(_ client: String) -> PermissionEntry { found.entries.first { $0.client == client }! }
        precondition(entry("org.example.zero").state == .denied && entry("org.example.one").state == .unknown)
        precondition(entry("org.example.two").state == .allowed && entry("org.example.three").state == .limited)
        for client in ["org.example.seven", "org.example.null", "org.example.word"] {
            precondition(entry(client).state == .unknown, client)
        }
        precondition(entry("/usr/local/bin/sample").kind == .path && entry("org.example.odd").kind == .other)
        precondition(entry("org.example.cam").scope == .user && entry("org.example.two").scope == .system)
        precondition(entry("org.example.script").target == "org.example.finder" && entry("org.example.cam").target == nil)
        precondition(Set(found.entries.map(\.service)) == Set(TCCService.allCases))

        // Write-ahead databases: closed cleanly, and with changes still in the log.
        let closed = database("wal-closed", "PRAGMA journal_mode=WAL;" + schema + row("Camera", "org.example.cam"))
        let quiet = state(of: closed)
        precondition(TCCStore.read(closed, scope: .user).entries.count == 1)
        precondition(state(of: closed) == quiet, "side files left behind: \(state(of: closed).keys.sorted())")

        let live = database("wal-open", "PRAGMA journal_mode=WAL;" + schema)
        var writer: OpaquePointer?
        precondition(sqlite3_open(live.path, &writer) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        precondition(sqlite3_exec(writer, row("Camera", "org.example.cam"), nil, nil, nil) == SQLITE_OK)
        let names = state(of: live).keys.sorted()
        let main = try! Data(contentsOf: live), log = try! Data(contentsOf: URL(fileURLWithPath: live.path + "-wal"))
        precondition(TCCStore.read(live, scope: .user).entries.count == 1, "the log was ignored")
        precondition(state(of: live).keys.sorted() == names)
        precondition(try! Data(contentsOf: live) == main && Data(contentsOf: URL(fileURLWithPath: live.path + "-wal")) == log)

        // A log without its index cannot be read without creating one.
        let orphan = database("wal-orphan", "SELECT 1;")
        try! main.write(to: orphan)
        try! log.write(to: URL(fileURLWithPath: orphan.path + "-wal"))
        precondition(TCCStore.read(orphan, scope: .user) == .notReadable(.unfinishedWrite))
        precondition(state(of: orphan).count == 2)
    }

    static func unreadable() {
        let good = database("good", schema + row("Camera", "org.example.cam"))
        let gone = base.appendingPathComponent("nowhere/TCC.db")
        precondition(TCCStore.read(gone, scope: .user) == .notReadable(.missing))
        precondition(!fm.fileExists(atPath: gone.path), "reading created a database")

        let other = database("other-table", "CREATE TABLE admin (key TEXT, value INTEGER);")
        precondition(TCCStore.read(other, scope: .system) == .notReadable(.unknownSchema), "unknown layout read as a list")
        let old = database("old-layout", "CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, allowed INTEGER);")
        precondition(TCCStore.read(old, scope: .system) == .notReadable(.missingColumns(["auth_value", "indirect_object_identifier"])))

        let junk = base.appendingPathComponent("junk.db")
        try! Data(String(repeating: "not a database ", count: 20).utf8).write(to: junk)
        precondition(TCCStore.read(junk, scope: .user) == .notReadable(.notADatabase))

        let locked = database("locked", schema)
        precondition(chmod(locked.path, 0) == 0)
        precondition(TCCStore.read(locked, scope: .system) == .notReadable(.noAccess))
        precondition(chmod(locked.path, 0o600) == 0)

        var holder: OpaquePointer?
        precondition(sqlite3_open(good.path, &holder) == SQLITE_OK)
        precondition(sqlite3_exec(holder, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
        let clock = ContinuousClock(), start = ContinuousClock().now
        precondition(TCCStore.read(good, scope: .user) == .notReadable(.busy))
        precondition(clock.now - start < .seconds(3), "busy wait is not bounded")
        sqlite3_close(holder)

        let half = TCCStore.snapshot(TCCDatabases(system: gone, user: good))
        precondition(half.readableCount == 1 && half.system.problem == .missing && half.entries.count == 1)
        precondition(!half.needsFullDiskAccess)
    }

    static func arguments() {
        precondition(TCCService.allCases.map(\.rawValue) == ["Accessibility", "SystemPolicyAllFiles", "ListenEvent",
                     "ScreenCapture", "Camera", "Microphone", "AppleEvents"])
        precondition(TCCService(rawValue: "All") == nil)
        for service in TCCService.allCases {
            let built = PermissionReset.invocation(service, bundleID: "org.example.app")
            precondition(built == CommandInvocation(tool: "/usr/bin/tccutil", arguments: ["reset", service.rawValue, "org.example.app"]))
            precondition(built!.arguments.count == 3)
            for bad in ["", " ", "\t\n", "-", "-a", "--all", "org.example app", " org.example", "org.example\n", "org..example",
                        ".org", "org.", "/usr/bin/x", "org.example;rm", "org.example\0", "org.éxample", String(repeating: "a", count: 256)] {
                precondition(PermissionReset.invocation(service, bundleID: bad) == nil, "accepted \(bad.debugDescription)")
            }
        }
    }

    static func entry(_ client: String, _ service: TCCService = .camera, _ kind: TCCClientKind = .bundleID) -> PermissionRow {
        PermissionRow(entry: PermissionEntry(service: service, client: client, kind: kind, state: .allowed, scope: .user),
                      name: client, targetName: nil, icon: nil)
    }

    @MainActor static func resets() async throws {
        let fill = schema + row("Camera", "org.example.cam") + row("Camera", "org.example.keep")
        let system = database("reset-system", schema)
        let user = database("reset-user", fill)
        let runner = FakeRunner()
        func model() async -> PermissionsModel {
            let model = PermissionsModel(databases: TCCDatabases(system: system, user: user), ownBundleID: "org.example.atlas",
                                         lookup: { _, _ in nil }, run: { await runner.run($0) }, openSettings: { _ in })
            await model.load()
            return model
        }
        func attempt(_ change: @escaping () -> Void) async -> ResetOutcome {
            try? fm.removeItem(at: user)
            sql(user, fill)
            runner.effect = change
            let model = await model()
            model.ask(model.rows.first { $0.entry.client == "org.example.cam" }!)
            precondition(model.pending != nil && model.outcome == nil)
            await model.confirm()
            return model.outcome!
        }
        let remove = { sql(user, "DELETE FROM access WHERE client = 'org.example.cam';") }

        // Asking alone runs nothing.
        let first = await model()
        first.ask(first.rows[0])
        first.dismiss()
        await first.confirm()
        precondition(runner.seen.isEmpty && first.pending == nil)

        var outcome = await attempt(remove)
        precondition(outcome == .reset, "\(outcome)")
        precondition(runner.seen == [CommandInvocation(tool: "/usr/bin/tccutil", arguments: ["reset", "Camera", "org.example.cam"])])
        outcome = await attempt({})
        precondition(outcome == .stillListed)
        outcome = await attempt { sql(user, "DROP TABLE access;") }
        precondition(outcome == .couldNotCheck)

        runner.result = .exited(status: 70, output: CommandOutput(stderr: Data("tccutil: No such bundle identifier\n".utf8)))
        outcome = await attempt(remove)
        guard case .failed(let message) = outcome else { fatalError("A failed exit passed as \(outcome)") }
        precondition(message.contains("70") && message.contains("No such bundle identifier"))
        for result in [CommandResult.couldNotLaunch, .timedOut, .cancelled] {
            runner.result = result
            outcome = await attempt(remove)
            guard case .failed = outcome else { fatalError("\(result) passed as \(outcome)") }
        }

        // Path entries and bad identifiers never reach the runner.
        let count = runner.seen.count
        let guarded = await model()
        for row in [entry("/usr/local/bin/sample", .camera, .path), entry("org.example.odd", .camera, .other),
                    entry(""), entry("-all")] {
            precondition(!guarded.canReset(row.entry))
            guarded.ask(row)
            precondition(guarded.pending == nil)
            guarded.pending = row
            await guarded.confirm()
            guarded.pending = nil
        }
        precondition(runner.seen.count == count)
        precondition(guarded.isOwn(entry("org.example.Atlas").entry) && !guarded.isOwn(entry("org.example.cam").entry))
    }

    @MainActor static func render(_ view: some View, _ size: CGSize, _ name: String) async throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height, alignment: .top)
            .background(Color(red: 0.044, green: 0.061, blue: 0.125)).environment(\.colorScheme, .dark))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("No image for \(name)") }
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: ".build/permissions-\(name).png"))
    }

    @MainActor static func renders() async throws {
        let names = ["Sample Video Meetings", "Northwind Remote Desktop for Support Teams", "Paper Notes", "Studio Recorder",
                     "Window Tiler", "Terminal Sample", "Cloud Drive Sync Client", "Automator Sample", "Menu Clock", "Keyboard Remapper"]
        var apps = [String: String]()
        var system = schema, user = schema
        var number = 0
        for service in TCCService.allCases {
            for index in 0..<(service == .accessibility ? 10 : 8) {
                let name = names[(index + number) % names.count]
                let id = "org.example." + name.lowercased().replacingOccurrences(of: " ", with: "-")
                apps[id] = name
                let text = row(service.rawValue, id, 0, ["2", "2", "0", "3", "1"][index % 5],
                               service == .automation ? "org.example.target\(index % 3)" : "UNUSED")
                if [.camera, .microphone, .automation].contains(service) { user += text } else { system += text }
            }
            number += 1
        }
        for target in 0..<3 { user += row("AppleEvents", "org.example.automator-sample", 0, "2", "org.example.target\(target)") }
        system += row("Accessibility", "/Library/Application Support/Sample Vendor/bin/sample-input-helper", 1)
        system += row("SystemPolicyAllFiles", "org.example.removed-long-gone-utility.helper.agent")
        apps["org.example.folder-atlas"] = "Folder Atlas"
        system += row("SystemPolicyAllFiles", "org.example.folder-atlas")
        for (index, name) in ["Finder", "System Events", "Mail"].enumerated() { apps["org.example.target\(index)"] = name }

        let full = TCCDatabases(system: database("long-system", system), user: database("long-user", user))
        let names_ = apps
        func model(_ databases: TCCDatabases) async -> PermissionsModel {
            let model = PermissionsModel(databases: databases, ownBundleID: "org.example.folder-atlas",
                lookup: { id, _ in names_[id].map { PermissionApp(name: $0, icon: NSImage(named: NSImage.applicationIconName)) } },
                run: { _ in .exited(status: 0, output: CommandOutput()) }, openSettings: { _ in })
            await model.load()
            return model
        }
        let long = await model(full)
        precondition(long.rows.count >= 60, "\(long.rows.count)")
        try await render(PermissionsPane(model: long), CGSize(width: 640, height: 1100), "long")
        try await render(PermissionsPane(model: long), CGSize(width: 560, height: 700), "narrow")
        long.query = "denied"
        precondition(!long.visible.isEmpty && long.visible.allSatisfy { $0.entry.state == .denied })
        long.query = "mail"
        precondition(long.visible.contains { $0.targetName == "Mail" })
        long.query = ""

        let script = long.rows.first { $0.entry.client == "org.example.automator-sample" && $0.entry.service == .automation }!
        long.ask(script)
        precondition(long.targets(of: script) == ["Finder", "Mail", "System Events"], "\(long.targets(of: script))")
        try await render(PermissionResetSheet(model: long), CGSize(width: 488, height: 340), "confirm")
        long.dismiss()
        long.ask(long.rows.first { $0.entry.client == "org.example.folder-atlas" }!)
        try await render(PermissionResetSheet(model: long), CGSize(width: 488, height: 340), "confirm-own")
        await long.confirm()
        precondition(long.outcome == .stillListed)
        try await render(PermissionResetSheet(model: long), CGSize(width: 488, height: 260), "result")

        precondition(chmod(full.system.path, 0) == 0 && chmod(full.user.path, 0) == 0)
        let none = await model(full)
        precondition(none.snapshot!.needsFullDiskAccess && none.snapshot!.readableCount == 0)
        try await render(PermissionsPane(model: none), CGSize(width: 640, height: 460), "no-access")
        precondition(chmod(full.user.path, 0o600) == 0)
        let part = await model(full)
        precondition(part.snapshot!.readableCount == 1 && !part.rows.isEmpty)
        try await render(PermissionsPane(model: part), CGSize(width: 640, height: 760), "partial")
    }
}
