// sources: StartupItems.swift SystemCommand.swift AtlasPanel.swift
import AppKit
import SwiftUI

#if !HEALTH_TEST
#error("Build with -D HEALTH_TEST, so the shared model cannot reach this Mac")
#endif

func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("startup-check-\(UUID().uuidString)")
let uid: uid_t = 4242

func exited(_ status: Int32, _ text: String = "") -> CommandResult {
    .exited(status: status, output: CommandOutput(stdout: Data(text.utf8)))
}

/// A pretend launchd. It only understands the exact arrays the app is meant to send.
@MainActor final class Launchd {
    var disabled: [String: Bool] = [:]     // "gui/label" or "system/label"
    var loaded: Set<String> = []
    var idle: Set<String> = []
    var calls: [[String]] = []
    var privileged: [PrivilegedCommand] = []
    var fail: Set<String> = []             // verbs that do nothing and report failure
    var lie: Set<String> = []              // verbs that do nothing and report success
    var cancel: Set<String> = []           // verbs whose password dialog is cancelled
    var silentExit: [String: Int32] = [:]  // verbs that work and report this status
    var listingFails = false
    var newStyle = true
    var labelsByPath: [String: String] = [:]
    var hold: CheckedContinuation<Void, Never>?
    var holds = false

    var changes: [[String]] { calls.filter { !$0[0].hasPrefix("print") } }

    func key(_ target: String) -> String {
        if target.hasPrefix("system/") { return target }
        expect(target.hasPrefix("gui/\(uid)/"), "domain in \(target)")
        return "gui/" + target.dropFirst("gui/\(uid)/".count)
    }

    func listing(_ prefix: String) -> String {
        var text = "\tdisabled services = {\n"
        for (key, value) in disabled where key.hasPrefix(prefix) {
            let word = newStyle ? (value ? "disabled" : "enabled") : "\(value)"
            text += "\t\t\"\(key.dropFirst(prefix.count))\" => \(word)\n"
        }
        return text + "\t}\n\tlogin item associations = {\n\t}\n"
    }

    func apply(_ verb: String, _ key: String) -> CommandResult {
        if cancel.contains(verb) { return .passwordCancelled }
        if fail.contains(verb) { return exited(5) }
        if lie.contains(verb) { return exited(0) }
        switch verb {
        case "disable": disabled[key] = true
        case "enable": disabled[key] = false
        case "bootout":
            guard loaded.contains(key) else { return exited(3) }
            loaded.remove(key)
        case "bootstrap":
            if disabled[key] == true { return exited(119) }
            if loaded.contains(key) { return exited(37) }
            loaded.insert(key)
        default: expect(false, "verb \(verb)")
        }
        return exited(silentExit[verb] ?? 0)
    }

    func run(_ invocation: CommandInvocation) async -> CommandResult {
        expect(invocation.tool == "/bin/launchctl", "tool")
        let a = invocation.arguments
        calls.append(a)
        switch a[0] {
        case "print-disabled":
            if listingFails { return exited(1) }
            expect(a == ["print-disabled", "system"] || a == ["print-disabled", "gui/\(uid)"], "listing array")
            return exited(0, listing(a[1] == "system" ? "system/" : "gui/"))
        case "print":
            let key = key(a[1])
            if !loaded.contains(key) { return exited(113) }
            return exited(0, "x = {\n\tstate = \(idle.contains(key) ? "not running" : "running")\n\t\tstate = active\n}\n")
        case "bootstrap":
            expect(a.count == 3 && a[1] == "gui/\(uid)", "bootstrap array")
            guard let label = labelsByPath[a[2]] else { expect(false, "bootstrap path \(a[2])"); return exited(1) }
            if holds { await withCheckedContinuation { hold = $0 } }
            return apply("bootstrap", "gui/" + label)
        default:
            expect(a.count == 2, "two arguments")
            return apply(a[0], key(a[1]))
        }
    }

    func root(_ command: PrivilegedCommand) async -> CommandResult {
        privileged.append(command)
        let key = "system/" + (command.label ?? "")
        switch command {
        case .disableDaemon: return apply("disable", key)
        case .enableDaemon: return apply("enable", key)
        case .bootoutDaemon: return apply("bootout", key)
        case .bootstrapDaemon: return apply("bootstrap", key)
        default: expect(false, "unexpected privileged command"); return .couldNotLaunch
        }
    }
}

@MainActor final class World {
    let root: URL
    let locations: StartupLocations
    let launchd = Launchd()
    let suite = "startup-check-\(UUID().uuidString)"
    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    init() {
        root = base.appendingPathComponent(UUID().uuidString)
        locations = StartupLocations(user: root.appendingPathComponent("user"), shared: root.appendingPathComponent("shared"),
                                     system: root.appendingPathComponent("system"))
        for place in StartupPlace.allCases {
            try! fm.createDirectory(at: locations.folder(place), withIntermediateDirectories: true)
        }
    }

    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    @discardableResult
    func add(_ place: StartupPlace, _ label: String, program: String = "/usr/bin/true", file: String? = nil,
             _ extra: [String: Any] = [:]) -> URL {
        let url = locations.folder(place).appendingPathComponent((file ?? label) + ".plist")
        var plist: [String: Any] = ["Label": label, "ProgramArguments": [program]]
        plist.merge(extra) { _, new in new }
        try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
        launchd.labelsByPath[url.path] = label
        return url
    }

    func model() -> StartupModel {
        StartupModel(rules: StartupRules(locations: locations, uid: uid, ownIdentifier: "local.folderatlas"),
                     run: { [launchd] in await launchd.run($0) }, privileged: { [launchd] in await launchd.root($0) },
                     defaults: defaults)
    }
}

@MainActor func item(_ model: StartupModel, _ label: String) -> StartupItem {
    guard let item = model.items.first(where: { $0.label == label }) else { expect(false, "no item \(label)"); exit(1) }
    return item
}

@MainActor func flip(_ model: StartupModel, _ label: String, _ enable: Bool) async -> StartupResult? {
    let id = item(model, label).id
    model.ask(id, enable: enable)
    expect(model.pending == StartupRequest(id: id, enable: enable), "asked for \(label)")
    await model.confirm()
    return model.results[id]
}

@MainActor func undo(_ model: StartupModel, _ label: String) async -> StartupResult? {
    let id = item(model, label).id
    model.askUndo(id)
    expect(model.pending?.isUndo == true, "undo asked")
    await model.confirm()
    return model.results[id]
}

@MainActor enum Checks {
    static func parsing() {
        let old = "disabled services = {\n\t\"a.b\" => true\n\t\"c\" => false\n}\n"
        let new = "\n\tdisabled services = {\n\t\t\"a.b\" => disabled\n\t\t\"c\" => enabled\n\t\t\"d\" => maybe\n\t\t\"e f\" => disabled\n\t}\n"
        expect(StartupInventory.overrides(old) == ["a.b": true, "c": false], "old format")
        let parsed = StartupInventory.overrides(new)!
        expect(parsed["a.b"] == true && parsed["c"] == false && parsed["e f"] == true, "new format")
        expect(parsed.keys.contains("d") && parsed["d"]! == nil, "unknown word is unknown, not enabled")
        for garbage in ["", "Could not find domain", "disabled services = {\n\t\"a\" => true\n", "disabled services = {\nnoise\n}\n"] {
            expect(StartupInventory.overrides(garbage) == nil, "garbage: \(garbage)")
        }
        expect(StartupInventory.overrides("disabled services = {\n}\n") == [:], "empty list")
        expect(StartupInventory.status(exited(113)) == (false, false), "not loaded")
        expect(StartupInventory.status(exited(1)) == (nil, nil), "unknown status")
        expect(StartupInventory.status(.timedOut) == (nil, nil), "timeout")
        expect(StartupInventory.status(exited(0, "a = {\n}\n")) == (true, nil), "no state line")

        expect(StartupInventory.when(["KeepAlive": true, "RunAtLoad": true], daemon: false) == "Always kept running", "kept")
        expect(StartupInventory.when(["RunAtLoad": true, "StartInterval": 60], daemon: false) == "At login and on a schedule", "both")
        expect(StartupInventory.when(["RunAtLoad": true], daemon: true) == "At startup", "daemon")
        expect(StartupInventory.when([:], daemon: false) == "On demand", "demand")
        expect(StartupInventory.owner(program: "/Applications/Some App.app/Contents/MacOS/helper") == "Some App", "app")
        expect(StartupInventory.owner(program: "/Library/Application Support/Vendor/agent") == "Vendor", "support folder")
        expect(StartupInventory.owner(program: "/usr/bin/true") == nil, "no guess")
    }

    static func inventory() async throws {
        let world = World()
        world.add(.user, "org.example.real", file: "misleading-name", ["RunAtLoad": true])
        world.add(.user, "org.example.script", program: "/bin/sh", ["ProgramArguments": ["/bin/sh", "/opt/homebrew/x/run.sh"]])
        world.add(.shared, "org.example.off", ["Disabled": true])
        world.add(.shared, "org.example.override", ["Disabled": true])
        world.add(.shared, "com.apple.thing")
        world.add(.shared, "org.example.system", program: "/System/Library/x")
        world.add(.user, "local.folderatlas.helper")
        world.add(.user, "org.example.own", program: "/Applications/Folder Atlas.app/Contents/MacOS/a")
        world.add(.user, "org.example.twice", file: "one")
        world.add(.shared, "org.example.twice", file: "two")
        world.add(.system, "org.example.daemon", ["KeepAlive": true])
        let user = world.locations.user
        try Data("not a plist".utf8).write(to: user.appendingPathComponent("broken.plist"))
        world.add(.user, "", file: "empty-label")
        try fm.createSymbolicLink(at: user.appendingPathComponent("linked.plist"),
                                  withDestinationURL: world.add(.system, "org.example.elsewhere"))
        try Data(repeating: 32, count: StartupInventory.sizeLimit + 1).write(to: user.appendingPathComponent("huge.plist"))
        try Data().write(to: user.appendingPathComponent("notes.txt"))
        world.launchd.disabled = ["gui/org.example.override": false]
        world.launchd.loaded = ["gui/org.example.real", "system/org.example.daemon"]
        let model = world.model()
        await model.refresh()

        expect(model.items.count == 16 && model.unavailable.isEmpty, "count \(model.items.count)")
        let unreadable = model.items.filter { $0.definition == nil }
        expect(Set(unreadable.map { $0.url.lastPathComponent }) == ["broken.plist", "empty-label.plist", "linked.plist", "huge.plist"], "unreadable")
        expect(unreadable.allSatisfy { $0.state == "Not readable" && model.rules.lock($0) != nil }, "no actions")
        let real = item(model, "org.example.real")
        expect(real.url.lastPathComponent == "misleading-name.plist" && real.state == "On, running", "label from the plist")
        expect(item(model, "org.example.script").name == "Homebrew", "script owner")
        expect(item(model, "org.example.off").state == "Switched off", "Disabled key counts without override")
        expect(item(model, "org.example.override").state == "On, not running", "override beats the key")
        expect(model.rules.lock(item(model, "com.apple.thing")) == "Part of macOS.", "apple")
        expect(model.rules.lock(item(model, "org.example.system")) == "Part of macOS.", "system path")
        expect(model.rules.lock(item(model, "local.folderatlas.helper")) == "Part of Folder Atlas.", "own label")
        expect(model.rules.lock(item(model, "org.example.own")) == "Part of Folder Atlas.", "own program")
        expect(model.items.filter { $0.label == "org.example.twice" }.allSatisfy { model.rules.lock($0) != nil }, "same name twice")
        for locked in ["com.apple.thing", "local.folderatlas.helper", "org.example.twice"] {
            model.ask(item(model, locked).id, enable: false)
            expect(model.pending == nil, "no question for \(locked)")
            expect(model.rules.command(.disable(item(model, locked))) == nil, "no command for \(locked)")
        }
        expect(world.launchd.changes.isEmpty && world.launchd.privileged.isEmpty, "reading changes nothing")

        world.launchd.listingFails = true
        await model.refresh()
        expect(item(model, "org.example.real").state == "Not available" && item(model, "org.example.real").enabled == nil, "no listing")
        model.ask(item(model, "org.example.real").id, enable: false)
        expect(model.pending == nil, "no switch without a state")

        chmod(world.locations.shared.path, 0)
        defer { chmod(world.locations.shared.path, 0o700) }
        await model.refresh()
        expect(model.unavailable == [.shared], "folder not available")
        try fm.removeItem(at: world.locations.system)
        await model.refresh()
        expect(model.unavailable == [.shared], "a missing folder is just empty")
    }

    static func arrays() async {
        let world = World()
        let user = world.add(.user, "org.example.user")
        let shared = world.add(.shared, "org.example.shared")
        world.add(.system, "org.example.daemon")
        world.launchd.loaded = ["gui/org.example.user", "gui/org.example.shared", "system/org.example.daemon"]
        let model = world.model()
        await model.refresh()
        for (label, url) in [("org.example.user", user), ("org.example.shared", shared)] {
            world.launchd.calls = []
            let off = await flip(model, label, false)
            expect(off == StartupResult(kind: .success, text: "Switched off."), "off \(label): \(String(describing: off))")
            expect(world.launchd.changes == [["disable", "gui/4242/\(label)"], ["bootout", "gui/4242/\(label)"]], "off arrays")
            world.launchd.calls = []
            let on = await flip(model, label, true)
            expect(on?.kind == .success, "on \(label)")
            expect(world.launchd.changes == [["enable", "gui/4242/\(label)"], ["bootstrap", "gui/4242", url.path]], "on arrays")
        }
        expect(world.launchd.privileged.isEmpty, "agents need no password")

        let daemon = item(model, "org.example.daemon")
        expect(model.passwordDialogs(StartupRequest(id: daemon.id, enable: false), daemon) == 2, "two dialogs announced")
        expect(model.confirmation(StartupRequest(id: daemon.id, enable: false), daemon).detail.contains("twice"), "said")
        world.launchd.calls = []
        let off = await flip(model, "org.example.daemon", false)
        expect(off?.kind == .success, "daemon off")
        let on = await flip(model, "org.example.daemon", true)
        expect(on?.kind == .success, "daemon on")
        let label = "org.example.daemon"
        expect(world.launchd.privileged == [.disableDaemon(label: label), .bootoutDaemon(label: label),
                                            .enableDaemon(label: label), .bootstrapDaemon(label: label)], "privileged cases")
        expect(world.launchd.changes.isEmpty, "daemons never go through the plain runner")

        world.launchd.loaded.remove("system/" + label)
        await model.refresh()
        world.launchd.privileged = []
        expect(model.passwordDialogs(StartupRequest(id: item(model, label).id, enable: false), item(model, label)) == 1, "one dialog when not loaded")
        let once = await flip(model, label, false)
        expect(once?.kind == .success && world.launchd.privileged == [.disableDaemon(label: label)], "one dialog")

        world.add(.system, "org.example.odd", file: "another-name")
        await model.refresh()
        world.launchd.disabled["system/org.example.odd"] = true
        await model.refresh()
        world.launchd.privileged = []
        let odd = await flip(model, "org.example.odd", true)
        expect(odd?.kind == .success && world.launchd.privileged == [.enableDaemon(label: "org.example.odd")], "no load from another file name")
    }

    static func hostile() async {
        let world = World()
        let labels = ["--x", "-x", ".x", "a/b", "a b", "../x", "x;rm", "com.apple.x", "COM.Apple.x", "a\nb", "a\"b"]
        for (index, label) in labels.enumerated() {
            world.add(index % 2 == 0 ? .user : .system, label, file: "hostile\(index)")
        }
        world.add(.user, "", file: "empty")
        let model = world.model()
        await model.refresh()
        expect(model.items.count == labels.count + 1, "all listed")
        for item in model.items {
            expect(model.rules.lock(item) != nil, "no switch for \(item.label ?? "empty")")
            for step in [StartupStep.status(item), .disable(item), .enable(item), .unload(item), .load(item)] {
                expect(model.rules.command(step) == nil, "hostile command \(item.label ?? "")")
            }
            model.ask(item.id, enable: false)
        }
        expect(model.pending == nil, "never asked")
        expect(world.launchd.calls.allSatisfy { $0[0] == "print-disabled" }, "no label reached launchctl")
        expect(world.launchd.privileged.isEmpty, "none reached root")
    }

    static func swapped() async throws {
        // The label changes between the list and the action.
        let world = World()
        world.add(.user, "org.example.a", file: "file")
        world.add(.system, "org.example.d")
        let model = world.model()
        await model.refresh()
        let listed = item(model, "org.example.a")
        model.ask(listed.id, enable: false)
        world.add(.user, "org.example.other", file: "file")
        expect(model.rules.command(.disable(listed)) == nil, "label checked again before the call")
        await model.confirm()
        expect(model.results[listed.id]?.kind == .failure && model.changes.isEmpty, "refused")

        // A symlink takes the place of the file.
        let daemon = item(model, "org.example.d")
        let copy = world.root.appendingPathComponent("copy.plist")
        try fm.moveItem(at: daemon.url, to: copy)
        try fm.createSymbolicLink(at: daemon.url, withDestinationURL: copy)
        expect(model.rules.command(.disable(daemon)) == nil && model.rules.command(.status(daemon)) == nil, "symlink")
        model.ask(daemon.id, enable: false)
        await model.confirm()
        expect(model.results[daemon.id]?.kind == .failure, "refused")

        // A file outside the three folders.
        let outside = StartupItem(url: copy, place: .system, definition: daemon.definition)
        expect(model.rules.command(.disable(outside)) == nil, "outside the folders")
        expect(world.launchd.changes.isEmpty && world.launchd.privileged.isEmpty, "nothing ran")
    }

    static func failures() async {
        let world = World()
        world.add(.user, "org.example.a")
        world.add(.system, "org.example.d")
        world.launchd.loaded = ["gui/org.example.a", "system/org.example.d"]
        let launchd = world.launchd
        let model = world.model()
        await model.refresh()
        func reset() async {
            launchd.fail = []; launchd.lie = []; launchd.cancel = []; launchd.silentExit = [:]
            launchd.disabled = [:]
            launchd.loaded = ["gui/org.example.a", "system/org.example.d"]
            await model.refresh()
        }

        launchd.fail = ["disable"]
        var result = await flip(model, "org.example.a", false)
        expect(result?.kind == .failure && model.changes.isEmpty, "first step failed")
        expect(!launchd.changes.contains { $0[0] == "bootout" }, "second step not tried")

        await reset()
        launchd.lie = ["disable"]
        result = await flip(model, "org.example.a", false)
        expect(result?.kind == .failure && result!.text.contains("reported success") && model.changes.isEmpty, "read back wins over exit 0")

        await reset()
        launchd.silentExit = ["disable": 5]
        result = await flip(model, "org.example.a", false)
        expect(result?.kind == .success, "read back wins over exit 5")

        await reset()
        launchd.fail = ["bootout"]
        result = await flip(model, "org.example.a", false)
        expect(result?.kind == .partial && result!.text.contains("log out"), "partial off")
        expect(item(model, "org.example.a").state == "Switched off, still running", "honest state")
        expect(model.undoable(item(model, "org.example.a")) != nil, "can be taken back")

        await reset()
        launchd.disabled = ["gui/org.example.a": true]
        launchd.loaded = []
        await model.refresh()
        launchd.fail = ["bootstrap"]
        result = await flip(model, "org.example.a", true)
        expect(result?.kind == .partial && item(model, "org.example.a").state == "On, not running", "partial on")

        await reset()
        launchd.loaded = []
        launchd.calls = []
        result = await flip(model, "org.example.a", false)
        expect(result?.kind == .success && !launchd.changes.contains { $0[0] == "bootout" }, "not loaded is not a failure")
        await reset()
        launchd.silentExit = ["bootout": 3]
        result = await flip(model, "org.example.a", false)
        expect(result?.kind == .success, "exit 3 with the service gone")

        await reset()
        let before = model.changes
        launchd.cancel = ["disable"]
        launchd.privileged = []
        result = await flip(model, "org.example.d", false)
        expect(result == StartupResult(kind: .unchanged, text: "Cancelled. Nothing was changed."), "cancelled")
        expect(model.changes == before && launchd.privileged.count == 1, "no record, no second dialog")

        await reset()
        launchd.cancel = ["bootout"]
        result = await flip(model, "org.example.d", false)
        expect(result?.kind == .partial && result!.text.contains("cancelled") && result!.text.contains("restart"), "second dialog cancelled")

        await reset()
        launchd.listingFails = true
        result = await flip(model, "org.example.a", false)
        expect(result?.kind == .failure && launchd.disabled.isEmpty, "no change without a state")
        launchd.listingFails = false

        // Switched off elsewhere since the list was read.
        await reset()
        launchd.disabled = ["gui/org.example.a": true]
        result = await flip(model, "org.example.a", false)
        expect(result?.kind == .unchanged, "already off")
    }

    static func undoing() async {
        let world = World()
        world.add(.user, "org.example.a")
        world.add(.user, "org.example.idle")
        world.launchd.loaded = ["gui/org.example.a"]
        var model = world.model()
        await model.refresh()
        _ = await flip(model, "org.example.a", false)
        model = world.model()
        await model.refresh()
        expect(model.changes.count == 1 && model.undoable(item(model, "org.example.a")) != nil, "survives a restart")
        var result = await undo(model, "org.example.a")
        expect(result?.kind == .success && item(model, "org.example.a").state == "On, running", "undo off")
        result = await undo(model, "org.example.a")
        expect(result?.kind == .success && item(model, "org.example.a").state == "Switched off", "undo on")

        world.launchd.calls = []
        _ = await flip(model, "org.example.idle", false)
        let idle = item(model, "org.example.idle")
        expect(model.confirmation(StartupRequest(id: idle.id, enable: true, isUndo: true), idle).detail.contains("not started"), "said")
        result = await undo(model, "org.example.idle")
        expect(result?.kind == .success && !world.launchd.changes.contains { $0[0] == "bootstrap" }, "undo does not start an idle item")

        // A refresh drops an open question.
        model.ask(item(model, "org.example.a").id, enable: true)
        await model.refresh()
        expect(model.pending == nil, "question dropped")

        // The state was changed back elsewhere.
        _ = await flip(model, "org.example.idle", false)
        world.launchd.disabled["gui/org.example.idle"] = false
        model.askUndo(item(model, "org.example.idle").id)
        world.launchd.calls = []
        await model.confirm()
        expect(model.results[item(model, "org.example.idle").id]?.kind == .failure && world.launchd.changes.isEmpty, "state differs")

        // The file is another one now.
        world.launchd.disabled["gui/org.example.idle"] = true
        world.add(.user, "org.example.idle", program: "/usr/bin/false")
        await model.refresh()
        expect(model.undoable(item(model, "org.example.idle")) == nil, "content changed")
        model.askUndo(item(model, "org.example.idle").id)
        expect(model.pending == nil, "undo refused")

        for index in 0..<30 { world.add(.user, "org.example.n\(index)") }
        await model.refresh()
        for index in 0..<30 { _ = await flip(model, "org.example.n\(index)", false) }
        expect(model.changes.count == StartupModel.recordLimit && world.model().changes.count == StartupModel.recordLimit, "bounded")
        expect(model.changes.last?.label == "org.example.n29", "newest kept")
    }

    /// The offscreen view reads the list when it appears; wait for that before acting.
    static func settle(_ model: StartupModel) async {
        for _ in 0..<20 { await Task.yield() }
        while model.reading { try? await Task.sleep(for: .milliseconds(5)) }
    }

    static func render(_ model: StartupModel, _ name: String, width: CGFloat = 640,
                       asking: (() -> Void)? = nil) async throws {
        let host = NSHostingView(rootView: AnyView(StartupSection(model: model).padding(24).frame(width: width)
            .background(Color(red: 0.044, green: 0.061, blue: 0.125)).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        await settle(model)
        // Appearing reads the list again and drops an open question, so the question comes afterwards.
        if let asking {
            asking()
            expect(model.pending != nil, "\(name): the question is open")
            try await Task.sleep(for: .milliseconds(50))
        }
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { expect(false, "no image"); return }
        host.cacheDisplay(in: host.bounds, to: image)
        host.rootView = AnyView(EmptyView())
        try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/startup-\(name).png"))
    }

    static func renders() async throws {
        try fm.createDirectory(atPath: ".build", withIntermediateDirectories: true)
        let world = World()
        let apps = ["Northwind Cloud Sync", "Paperjet Printer Tools", "Lumen Display Manager", "Orbit Backup", "Quill Notes",
                    "Harbor VPN", "Tidepool Updater"]
        for (index, app) in apps.enumerated() {
            let slug = app.split(separator: " ")[0].lowercased()
            world.add(index < 4 ? .user : .shared, "com.\(slug).agent.background-helper",
                      program: "/Applications/\(app).app/Contents/MacOS/\(slug)-helper", ["RunAtLoad": true])
            world.add(.system, "com.\(slug).daemon.privileged-service",
                      program: "/Library/Application Support/\(app)/bin/\(slug)d", ["KeepAlive": true])
        }
        world.add(.user, "org.example.nightly-report", program: "/opt/homebrew/bin/report", ["StartInterval": 3600])
        world.add(.user, "local.folderatlas.helper", program: "/Applications/Folder Atlas.app/Contents/MacOS/x")
        world.add(.shared, "com.apple.example-agent", program: "/System/Library/CoreServices/x")
        world.add(.shared, "org.example.on-demand-converter-with-a-very-long-identifier.for.layout", program: "/usr/local/bin/convert")
        try Data("x".utf8).write(to: world.locations.user.appendingPathComponent("old-leftover.plist"))
        world.add(.system, "org.example.metrics", ["RunAtLoad": true])
        let launchd = world.launchd
        launchd.loaded = ["gui/com.northwind.agent.background-helper", "gui/com.quill.agent.background-helper",
                          "system/com.northwind.daemon.privileged-service"]
        launchd.disabled = ["gui/com.orbit.agent.background-helper": true]
        let model = world.model()
        await model.refresh()
        expect(model.items.count == 20, "20 entries, got \(model.items.count)")
        try await render(model, "normal")
        try await render(model, "narrow", width: 420)

        func only(_ text: String) { model.filter = text }
        only("Northwind")
        try await render(model, "confirmation") {
            model.ask(item(model, "com.northwind.agent.background-helper").id, enable: false)
        }
        try await render(model, "confirmation-password", width: 420) {
            model.ask(item(model, "com.northwind.daemon.privileged-service").id, enable: false)
        }
        model.dismiss()
        launchd.holds = true
        launchd.disabled["gui/com.quill.agent.background-helper"] = true
        launchd.loaded.remove("gui/com.quill.agent.background-helper")
        await model.refresh()
        only("Quill")
        model.ask(item(model, "com.quill.agent.background-helper").id, enable: true)
        let work = Task { await model.confirm() }
        for _ in 0..<2000 where launchd.hold == nil { try await Task.sleep(for: .milliseconds(2)) }
        expect(launchd.hold != nil, "change is running")
        try await render(model, "running")
        launchd.hold?.resume()
        await work.value
        launchd.holds = false

        only("")
        _ = await flip(model, "com.northwind.agent.background-helper", false)
        launchd.cancel = ["bootout"]
        _ = await flip(model, "com.northwind.daemon.privileged-service", false)
        launchd.cancel = []
        launchd.fail = ["disable"]
        _ = await flip(model, "com.paperjet.agent.background-helper", false)
        launchd.fail = []
        launchd.cancel = ["disable"]
        _ = await flip(model, "com.lumen.daemon.privileged-service", false)
        launchd.cancel = []
        only("background-helper")
        try await render(model, "results")
        only("privileged-service")
        try await render(model, "results-partial")
        only("")
        let again = world.model()
        await again.refresh()
        again.filter = "Northwind"
        try await render(again, "undo") {
            again.askUndo(item(again, "com.northwind.agent.background-helper").id)
        }

        launchd.listingFails = true
        chmod(world.locations.shared.path, 0)
        defer { chmod(world.locations.shared.path, 0o700) }
        await again.refresh()
        again.filter = "o"
        try await render(again, "unavailable")
    }
}

@main struct StartupItemsCheck {
    @MainActor static func main() async throws {
        defer { try? fm.removeItem(at: base) }
        Checks.parsing()
        try await Checks.inventory()
        await Checks.arrays()
        await Checks.hostile()
        try await Checks.swapped()
        await Checks.failures()
        await Checks.undoing()
        try await Checks.renders()
        try? fm.removeItem(at: base)
        print("PASS startup items: inventory, print-disabled formats, command arrays, refusals, partial failure, undo, renders")
    }
}
