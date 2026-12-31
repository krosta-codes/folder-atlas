// sources: BrewUpdates.swift SystemCommand.swift
import AppKit
import SwiftUI

func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

func outdatedJSON(_ casks: [[String: Any]]) -> Data { json(["formulae": [Any](), "casks": casks]) }

func entry(_ token: String, _ from: String, _ to: String, pinned: Bool = false) -> [String: Any] {
    ["name": token, "installed_versions": [from], "current_version": to, "pinned": pinned,
     "pinned_version": NSNull(), "something_new": 1]
}

func cask(_ token: String, _ name: String, _ installed: String?, _ artifacts: [[String: Any]],
          auto: Bool = false, depends: [String: Any] = [:]) -> [String: Any] {
    ["token": token, "name": [name], "installed": installed ?? NSNull() as Any, "auto_updates": auto,
     "artifacts": artifacts, "depends_on": depends, "unknown_key": ["a": 1]]
}

/// Answers like brew and records every call.
final class Fake: @unchecked Sendable {
    var outdated = outdatedJSON([])
    var infos: [[String: Any]] = []
    var result: CommandResult?
    var infoResult: CommandResult?
    var calls: [[String]] = []
    var environments: [[String: String]] = []

    func run(_ invocation: CommandInvocation, _ environment: [String: String]) -> CommandResult {
        expect(invocation.tool == "/opt/homebrew/bin/brew", "absolute tool")
        calls.append(invocation.arguments)
        environments.append(environment)
        if let result { return result }
        if invocation.arguments.first == "info" {
            if let infoResult { return infoResult }
            let wanted = invocation.arguments.last == "--installed" ? infos
                : infos.filter { $0["token"] as? String == invocation.arguments.last }
            return .exited(status: 0, output: CommandOutput(stdout: json(["formulae": [Any](), "casks": wanted])))
        }
        return .exited(status: 0, output: CommandOutput(stdout: outdated))
    }
}

final class Launches {
    var arguments: [[String]] = []
    var environments: [[String: String]] = []
    var logs: [URL] = []
    var exits: [@Sendable (Int32?) -> Void] = []
    var fails = false
}

final class Processes { var answers: [[String]] = [] }

@main struct BrewUpdatesCheck {
    static let files = FileManager.default
    static let root = files.temporaryDirectory.appendingPathComponent("brew-check-\(UUID().uuidString)")
    static var apps: String { root.appendingPathComponent("Applications").path }

    static func folder(_ name: String) -> URL {
        let url = root.appendingPathComponent(name)
        try! files.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func appArtifacts(_ name: String, _ extra: [[String: Any]] = []) -> [[String: Any]] {
        [["app": [name + ".app"], "target": apps + "/" + name + ".app"],
         ["uninstall": [["quit": "org.example." + name, "trash": "~/Library/Caches/x"]]],
         ["zap": [["delete": "/Library/x", "pkgutil": "x"]]]] + extra
    }

    @MainActor static func model(_ fake: Fake, _ launches: Launches, _ processes: Processes = Processes(),
                                 library: URL? = nil, brew: String? = "/opt/homebrew/bin/brew",
                                 data: Date? = Date(timeIntervalSince1970: 1_760_000_000)) -> BrewUpdatesModel {
        BrewUpdatesModel(
            brew: brew,
            run: { fake.run($0, $1) },
            launch: { tool, arguments, environment, log, onExit in
                expect(tool == "/opt/homebrew/bin/brew", "launch tool")
                if launches.fails { return nil }
                launches.arguments.append(arguments)
                launches.environments.append(environment)
                launches.logs.append(log)
                launches.exits.append(onExit)
                return getpid()
            },
            runningPaths: { processes.answers.isEmpty ? [] : processes.answers.removeFirst() },
            library: library ?? folder("lib-" + UUID().uuidString),
            dataDate: { data },
            writable: { !$0.hasPrefix("/locked/") })
    }

    static func wait(_ what: String, _ condition: () async -> Bool) async {
        for _ in 0..<600 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        expect(false, "timed out: " + what)
    }

    static func main() async throws {
        _ = folder("Applications")
        defer { try? files.removeItem(at: root) }
        parsing()
        commands()
        classification()
        try await listing()
        try await refusals()
        try await results()
        try await launcher()
        try await restart()
        try await renders()
        print("PASS brew updates: parsing, exact commands, refusals, terminal cases, three results, detached launcher")
    }

    static func parsing() {
        let two = BrewCommand.parseOutdated(outdatedJSON([
            entry("alpha", "1.0", "1.1"),
            ["name": "beta", "installed_versions": ["1", "2"], "current_version": "3", "pinned": true],
            ["name": "old-style", "installed_versions": "4", "current_version": "5"]]))
        expect(two?.map(\.token) == ["alpha", "beta", "old-style"], "three casks")
        expect(two?[1].installed == ["1", "2"] && two?[1].pinned == true, "multiple installed versions")
        expect(two?[2].installed == ["4"], "string form")
        expect(BrewCommand.parseOutdated(outdatedJSON([])) == [], "none")
        expect(BrewCommand.parseOutdated(Data("{nope".utf8)) == nil, "broken")
        expect(BrewCommand.parseOutdated(Data("{}".utf8)) == nil, "no casks key is not an empty list")
        expect(BrewCommand.parseOutdated(outdatedJSON([entry("a", "1", "2"), ["name": "b"]])) == nil, "one bad entry")
        expect(BrewCommand.parseOutdated(outdatedJSON([entry("--force", "1", "2")])) == nil, "hostile token in list")
        let whole = outdatedJSON([entry("alpha", "1.0", "1.1")])
        expect(BrewCommand.parseOutdated(whole.prefix(whole.count - 4)) == nil, "truncated")
        expect(BrewCommand.parseInfo(Data("[]".utf8)) == nil, "info broken")
        expect(BrewCommand.versions("4.2,88", "4.3,90") == ("4.2", "4.3"), "short versions")
        expect(BrewCommand.versions("4.2,88", "4.2,90") == ("4.2 build 88", "4.2 build 90"), "build only")

        let cache = folder("cache")
        expect(BrewCommand.lastRefresh(cache: cache) == nil, "no data")
        _ = folder("cache/api/internal")
        files.createFile(atPath: cache.appendingPathComponent("api/internal/packages.x.jws.json").path, contents: Data())
        expect(BrewCommand.lastRefresh(cache: cache) != nil, "data date")
    }

    static func commands() {
        expect(BrewCommand.outdated == ["outdated", "--cask", "--greedy-auto-updates", "--json=v2"], "outdated")
        expect(!BrewCommand.outdated.contains("--greedy") && !BrewCommand.outdated.contains("--greedy-latest"),
               "never downloads to list")
        expect(BrewCommand.installedInfo == ["info", "--cask", "--json=v2", "--installed"], "installed")
        expect(BrewCommand.info("alpha") == ["info", "--cask", "--json=v2", "alpha"], "info")
        expect(BrewCommand.info("--force") == nil, "info token")
        for key in ["HOMEBREW_NO_AUTO_UPDATE", "HOMEBREW_NO_ANALYTICS", "HOMEBREW_NO_INSTALL_CLEANUP",
                    "HOMEBREW_NO_UPGRADE_QUIT_CASKS", "HOMEBREW_NO_ASK"] {
            expect(BrewCommand.environment[key] == "1", key)
        }
        let listed = BrewCommand.parseOutdated(outdatedJSON([entry("alpha", "1", "2"), entry("firefox@beta", "1", "2")]))!
        expect(BrewCommand.upgradeArguments(token: "alpha", listed: listed) == ["upgrade", "--cask", "alpha"], "upgrade")
        expect(BrewCommand.upgradeArguments(token: "firefox@beta", listed: listed) != nil, "versioned token")
        expect(BrewCommand.upgradeArguments(token: "beta", listed: listed) == nil, "valid but not listed")
        for bad in ["--force", "a b", "../x", "", "-a", "a/b", "a;b", "a\n", "A", "a..b"] {
            let forged = [OutdatedCask(token: bad, installed: ["1"], current: "2", pinned: false)]
            expect(BrewCommand.upgradeArguments(token: bad, listed: forged) == nil, "refused \(bad)")
        }
        expect(BrewCommand.findBrew(["/nonexistent/brew"]) == nil, "not installed")
        expect(BrewCommand.paths == ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"], "two fixed paths")
    }

    static func reason(_ artifacts: [[String: Any]], depends: [String: Any] = [:]) -> String? {
        BrewCommand.parseInfo(json(["casks": [cask("x", "X", "1", artifacts, depends: depends)]]),
                              writable: { !$0.hasPrefix("/locked/") })![0].terminalReason
    }

    static func classification() {
        let fine = appArtifacts("Alpha", [["binary": ["$APPDIR/a"], "target": "/opt/homebrew/bin/a"]])
        expect(reason(fine) == nil, "plain app runs here")
        expect(reason(fine, depends: ["macos": [">=": ["12"]], "formula": ["x"]]) == nil, "formula dependency")
        expect(reason(fine, depends: ["cask": ["y"]]) != nil, "cask dependency")
        let cases: [[String: Any]] = [
            ["pkg": ["a.pkg"]], ["installer": [["manual": "a.app"]]], ["installer": [["script": ["sudo": true]]]],
            ["uninstall": [["pkgutil": "a"]]], ["uninstall": [["delete": "/a"]]], ["uninstall": [["launchctl": "a"]]],
            ["uninstall": [["kext": "a"]]], ["uninstall": [["script": ["executable": "a"]]]],
            ["uninstall": [["rmdir": "/a"]]], ["uninstall": [["brand_new": "a"]]], ["uninstall": ["odd"]],
            ["postflight": NSNull()], ["preflight_steps": [Any]()], ["hologram": ["a"]], ["artifact": ["a"]],
            ["app": ["A.app"], "target": "/locked/A.app"], ["app": ["A.app"], "pkg": ["a"]]]
        for blocked in cases { expect(reason(fine + [blocked]) != nil, "needs Terminal: \(blocked)") }
        expect(reason([]) != nil, "no artifacts listed")
        let none = BrewCommand.parseInfo(json(["casks": [["token": "x"]]]))![0]
        expect(none.terminalReason == BrewCommand.unreadable, "artifacts missing")
        let renamed = BrewCommand.parseInfo(json(["casks": [cask("x", "X", "1", [["app": ["A.app", ["target": "B.app"]]]])]]),
                                            writable: { _ in true })![0]
        expect(renamed.appPaths == ["/Applications/B.app"], "renamed target")

        let locked = folder("locked")
        chmod(locked.path, 0o500)
        expect(!BrewCommand.canReplace(locked.appendingPathComponent("A.app").path), "parent not writable")
        chmod(locked.path, 0o700)
        expect(BrewCommand.canReplace(locked.appendingPathComponent("A.app").path), "writable")
        let receipt = folder("Store.app/Contents/_MASReceipt")
        files.createFile(atPath: receipt.appendingPathComponent("receipt").path, contents: Data())
        let store = root.appendingPathComponent("Store.app")
        expect(AppUpdateRoute.of(store) == .appStore, "receipt")
        expect(AppUpdateRoute.appStore.destination(store).absoluteString == "macappstore://showUpdatesPage", "page")
        let other = folder("Other.app")
        expect(AppUpdateRoute.of(other) == .ownUpdater && AppUpdateRoute.ownUpdater.destination(other) == other, "own")
    }

    @MainActor static func listing() async throws {
        let fake = Fake()
        fake.outdated = outdatedJSON([entry("zeta", "1", "2"), entry("alpha", "1", "2"), entry("folder-atlas", "1", "2")])
        fake.infos = [cask("zeta", "Zeta", "1", appArtifacts("Zeta")), cask("alpha", "Alpha", "1", appArtifacts("Alpha")),
                      cask("current", "Current", "9", appArtifacts("Current")),
                      cask("folder-atlas", "Folder Atlas", "1", appArtifacts("Folder Atlas"))]
        let subject = model(fake, Launches())
        await subject.load()
        guard case .listed(let rows) = subject.list else { expect(false, "listed"); return }
        expect(rows.map(\.name) == ["Alpha", "Zeta"], "sorted, without itself")
        expect(fake.calls == [BrewCommand.outdated, BrewCommand.installedInfo], "exact calls")
        expect(fake.environments.allSatisfy { $0 == BrewCommand.environment }, "exact environment")
        expect(subject.managedAppPaths.contains(apps + "/Current.app"), "up to date casks are still managed")
        expect(!subject.running, "idle")

        fake.infoResult = .timedOut
        await subject.load()
        guard case .listed(let unknown) = subject.list else { expect(false, "listed"); return }
        expect(unknown.allSatisfy { $0.terminalReason == BrewCommand.unreadable }, "no info means Terminal")
        fake.infoResult = nil

        for bad: CommandResult in [.timedOut, .couldNotLaunch, .exited(status: 1, output: CommandOutput(stdout: fake.outdated)),
                                   .exited(status: 0, output: CommandOutput(stdout: fake.outdated, truncated: true))] {
            fake.result = bad
            await subject.load()
            guard case .failed = subject.list else { expect(false, "not a list: \(bad)"); return }
        }

        let quiet = Fake()
        let empty = model(quiet, Launches(), data: nil)
        await empty.load()
        expect(empty.list == .noData && quiet.calls.isEmpty, "no data, nothing runs")
        let missing = model(quiet, Launches(), brew: nil)
        await missing.load()
        missing.refresh()
        await missing.upgrade("alpha")
        expect(missing.list == .notInstalled && quiet.calls.isEmpty, "brew missing")
    }

    static func standard() -> Fake {
        let fake = Fake()
        fake.outdated = outdatedJSON([entry("alpha", "1.0", "1.1"), entry("beta", "2", "3")])
        fake.infos = [cask("alpha", "Alpha", "1.0", appArtifacts("Alpha")),
                      cask("beta", "Beta", "2", appArtifacts("Beta"))]
        return fake
    }

    @MainActor static func refusals() async throws {
        let launches = Launches()
        let fake = standard()
        let processes = Processes()
        let subject = model(fake, launches, processes)

        await subject.upgrade("gamma")
        expect(launches.arguments.isEmpty && subject.message.contains("no longer listed"), "not in the list")
        for bad in ["--force", "a b", "../x"] { await subject.upgrade(bad) }
        expect(launches.arguments.isEmpty, "hostile tokens")

        processes.answers = [[apps + "/Alpha.app/Contents/MacOS/Alpha"]]
        await subject.upgrade("alpha")
        expect(launches.arguments.isEmpty && subject.message.hasPrefix("Quit Alpha"), "running at first check")
        processes.answers = [[], [apps + "/Alpha.app"]]
        await subject.upgrade("alpha")
        expect(launches.arguments.isEmpty && subject.message.hasPrefix("Quit Alpha"), "opened before the start")
        expect(processes.answers.isEmpty && !subject.running, "both checks ran")

        fake.infos[0] = cask("alpha", "Alpha", "1.0", [["pkg": ["a.pkg"]]])
        await subject.upgrade("alpha")
        expect(launches.arguments.isEmpty && subject.message.contains("password"), "pkg refused")
        fake.infoResult = .exited(status: 1, output: CommandOutput())
        await subject.upgrade("alpha")
        expect(launches.arguments.isEmpty, "unreadable info refused")
        fake.infoResult = nil
        fake.outdated = outdatedJSON([entry("alpha", "1.0", "1.1", pinned: true)])
        await subject.upgrade("alpha")
        expect(launches.arguments.isEmpty && subject.message.contains("pinned"), "pinned")

        let good = standard()
        let one = model(good, launches)
        launches.fails = true
        await one.upgrade("alpha")
        expect(!one.running && one.message.contains("could not be started"), "launch failure")
        launches.fails = false

        async let first: Void = one.upgrade("alpha")
        async let second: Void = one.upgrade("beta")
        _ = await (first, second)
        expect(launches.arguments.count == 1, "double start refused")
        await one.upgrade("beta")
        one.refresh()
        expect(launches.arguments.count == 1 && one.running, "nothing starts while one runs")
        expect(launches.arguments[0] == ["upgrade", "--cask", launches.arguments[0][2]], "exact upgrade arguments")
        for (key, value) in BrewCommand.environment { expect(launches.environments[0][key] == value, "env " + key) }
        expect(launches.environments[0]["HOME"] != nil && launches.environments[0]["PATH"] != nil, "base environment")
        let mode = try files.attributesOfItem(atPath: launches.logs[0].path)[.posixPermissions] as? Int
        expect(mode == 0o600, "private log")
    }

    @MainActor static func run(_ installed: String?, exit: Int32?, appExists: Bool = true) async -> BrewReport {
        let launches = Launches()
        let fake = standard()
        let subject = model(fake, launches)
        let app = apps + "/Alpha.app"
        try? files.removeItem(atPath: app)
        if appExists { try! files.createDirectory(atPath: app, withIntermediateDirectories: true) }
        await subject.upgrade("alpha")
        expect(launches.exits.count == 1 && subject.running, "started")
        try! Data("==> Upgrading alpha\n\u{1B}[34m==>\u{1B}[0m last line\n".utf8).write(to: launches.logs[0])
        fake.infos[0] = cask("alpha", "Alpha", installed, appArtifacts("Alpha"))
        launches.exits[0](exit)
        await wait("report") { await MainActor.run { subject.report != nil && !subject.running } }
        return subject.report!
    }

    @MainActor static func results() async throws {
        let updated = await run("1.1", exit: 0)
        expect(updated.outcome == .updated("1.1") && updated.note == nil, "updated")
        expect(updated.tail == "==> Upgrading alpha\n==> last line" && updated.log != nil, "log tail")
        let still = await run("1.0", exit: 0)
        expect(still.outcome == .unchanged("1.0"), "exit 0 alone is not success")
        let failed = await run("1.0", exit: 1)
        expect(failed.outcome == .unchanged("1.0") && failed.note?.contains("code 1") == true, "non-zero exit")
        let half = await run("1.1", exit: 1)
        expect(half.outcome == .updated("1.1") && half.note?.contains("code 1") == true, "new version with an error")
        let unknown = await run(nil, exit: 0)
        expect(unknown.outcome == .unverified && unknown.headline == "Could not check", "no version")
        let gone = await run("1.1", exit: 0, appExists: false)
        expect(gone.outcome == .unverified, "app missing")

        for (status, outcome) in [(Int32(0), BrewReport.Outcome.refreshed), (1, .refreshFailed)] {
            let launches = Launches()
            let subject = model(standard(), launches)
            subject.refresh()
            expect(launches.arguments == [["update"]] && subject.running, "brew update")
            launches.exits[0](status)
            await wait("refresh") { await MainActor.run { subject.report != nil } }
            expect(subject.report?.outcome == outcome, "refresh result")
        }
    }

    final class Ended: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int32?] = []
        func add(_ value: Int32?) { lock.lock(); values.append(value); lock.unlock() }
        var all: [Int32?] { lock.lock(); defer { lock.unlock() }; return values }
    }

    static func script(_ name: String, _ body: String) -> String {
        let path = root.appendingPathComponent(name).path
        try! Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: URL(fileURLWithPath: path))
        chmod(path, 0o700)
        return path
    }

    static func launcher() async throws {
        let tool = script("quiet.sh", """
        echo "start $1"
        sleep 3
        i=0
        while [ $i -lt 4000 ]; do echo "line $i ................................"; i=$((i+1)); done
        echo "done on stderr" >&2
        exit 3
        """)
        let log = root.appendingPathComponent("quiet.log")
        let ended = Ended()
        let pid = DetachedRun.start(tool: tool, arguments: ["x y"], environment: ["PATH": "/usr/bin:/bin"], log: log) {
            ended.add($0)
        }
        expect(pid != nil && getpgid(pid!) == pid!, "own process group")
        expect(DetachedRun.startTime(pid!) != nil, "start time")
        await wait("quiet run") { !ended.all.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        expect(ended.all == [3], "exit status, once")
        let text = try String(contentsOf: log, encoding: .utf8)
        expect(text.utf8.count > 131_072 && text.hasPrefix("start x y\n") && text.contains("line 3999 ")
               && text.hasSuffix("done on stderr\n"), "full log")

        let fast = Ended()
        expect(DetachedRun.start(tool: "/usr/bin/true", arguments: [], environment: [:], log: log) { fast.add($0) } != nil, "fast")
        await wait("fast exit") { !fast.all.isEmpty }
        expect(fast.all == [0], "immediate exit is seen")
        expect(DetachedRun.start(tool: "/nonexistent", arguments: [], environment: [:], log: log) { _ in } == nil, "no tool")
    }

    @MainActor static func restart() async throws {
        let library = folder("restart")
        let support = folder("restart/Application Support/Folder Atlas")
        let marker = support.appendingPathComponent("brew-job.json")
        let log = root.appendingPathComponent("restart.log")
        files.createFile(atPath: log.path, contents: Data())
        let sleeper = script("sleep.sh", "sleep 1")
        let pid = DetachedRun.start(tool: sleeper, arguments: [], environment: [:], log: log) { _ in }!
        var job = BrewJob(token: "alpha", name: "Alpha", from: "1.0", to: "1.1", log: log.path,
                          pid: pid, started: DetachedRun.startTime(pid)!)
        try JSONEncoder().encode(job).write(to: marker)
        let fake = standard()
        let alive = model(fake, Launches(), library: library)
        alive.restore()
        expect(alive.running && alive.report == nil && fake.calls.isEmpty, "still running, nothing claimed")
        await wait("restored end") { await MainActor.run { alive.report != nil } }
        expect(alive.report?.outcome == .unchanged("1.0") && !files.fileExists(atPath: marker.path), "checked after end")

        job.pid = 999_999
        try JSONEncoder().encode(job).write(to: marker)
        fake.infos = []
        let dead = model(fake, Launches(), library: library)
        dead.restore()
        await wait("ended while closed") { await MainActor.run { dead.report != nil } }
        expect(dead.report?.outcome == .unverified && dead.report?.note?.contains("not open") == true, "no false claim")

        try Data("junk".utf8).write(to: marker)
        let junk = model(fake, Launches(), library: library)
        junk.restore()
        expect(!junk.running && !files.fileExists(atPath: marker.path), "damaged marker")
    }

    @MainActor static func render(_ subject: BrewUpdatesModel, _ name: String, width: CGFloat = 640) throws {
        let host = NSHostingView(rootView: BrewUpdatesSection(model: subject).padding(22).frame(width: width)
            .background(Color(red: 0.044, green: 0.061, blue: 0.125)).environment(\.colorScheme, .dark).tint(.mint))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { expect(false, "no image"); return }
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/brew-\(name).png"))
    }

    @MainActor static func renders() async throws {
        try files.createDirectory(atPath: ".build", withIntermediateDirectories: true)
        let fake = Fake()
        fake.outdated = outdatedJSON([
            entry("visual-studio-code", "1.104.2", "1.106.0"), entry("google-chrome", "141.0.7390.55", "143.0.7499.170"),
            entry("microsoft-teams", "25241.203.3947", "25306.804.4102"), entry("handbrake-app", "1.9.2", "1.10.2", pinned: true)])
        fake.infos = [
            cask("visual-studio-code", "Microsoft Visual Studio Code", "1.104.2", appArtifacts("Code"), auto: true),
            cask("google-chrome", "Google Chrome", "141.0.7390.55", appArtifacts("Chrome"), auto: true),
            cask("microsoft-teams", "Microsoft Teams", "25241.203.3947", [["pkg": ["t.pkg"]]]),
            cask("handbrake-app", "HandBrake", "1.9.2", appArtifacts("HandBrake"))]
        let launches = Launches()
        let subject = model(fake, launches)
        await subject.load()
        try render(subject, "list")
        try render(subject, "needs-terminal", width: 480)
        guard case .listed(let rows) = subject.list else { expect(false, "rows"); return }
        subject.pending = rows.first { $0.id == "visual-studio-code" }
        try render(subject, "confirmation")
        try? files.createDirectory(atPath: apps + "/Code.app", withIntermediateDirectories: true)
        await subject.upgrade("visual-studio-code")
        try render(subject, "running")

        let log = "==> Downloading https://update.code.visualstudio.com/1.106.0/darwin-arm64/stable\n==> Upgrading visual-studio-code\n==> Moving App 'Code.app' to '/Applications/Code.app'\nvisual-studio-code was successfully upgraded!"
        for (name, installed, status) in [("updated", "1.106.0" as String?, Int32(0)),
                                          ("unchanged", "1.104.2", 1), ("could-not-check", nil, 0)] {
            fake.infos[0] = cask("visual-studio-code", "Microsoft Visual Studio Code", "1.104.2", appArtifacts("Code"), auto: true)
            if !subject.running { await subject.upgrade("visual-studio-code") }
            try Data(log.utf8).write(to: launches.logs.last!)
            fake.infos[0] = cask("visual-studio-code", "Microsoft Visual Studio Code", installed, appArtifacts("Code"), auto: true)
            subject.report = nil
            launches.exits.last!(status)
            await wait(name) { await MainActor.run { subject.report != nil && !subject.running && subject.list != .reading } }
            try render(subject, "result-" + name)
        }

        let none = model(Fake(), Launches())
        await none.load()
        try render(none, "nothing-outdated")
        try render(model(Fake(), Launches(), brew: nil), "brew-missing")
    }
}
