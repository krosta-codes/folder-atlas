import InterfaceStudio
import SwiftUI
import AppKit
import Darwin

// MARK: - What Homebrew says

struct OutdatedCask: Equatable, Sendable {
    let token: String
    let installed: [String]
    let current: String
    let pinned: Bool
}

struct CaskInfo: Equatable, Sendable {
    let token: String
    let name: String
    /// The version Homebrew has recorded as installed.
    let installed: String?
    let autoUpdates: Bool
    let appPaths: [String]
    /// Why this update needs a Terminal. Nil when it can run without a password.
    let terminalReason: String?
    let installsTools: Bool

    var isFolderAtlas: Bool {
        token == "folder-atlas" || appPaths.contains {
            $0 == Bundle.main.bundleURL.path || ($0 as NSString).lastPathComponent == "Folder Atlas.app"
        }
    }
}

enum BrewCommand {
    static let paths = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
    static let environment = [
        "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ANALYTICS": "1", "HOMEBREW_NO_INSTALL_CLEANUP": "1",
        "HOMEBREW_NO_ENV_HINTS": "1", "HOMEBREW_NO_ASK": "1", "HOMEBREW_NO_GITHUB_API": "1",
        "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK": "1", "HOMEBREW_NO_UPGRADE_QUIT_CASKS": "1",
        "HOMEBREW_NO_COLOR": "1", "HOMEBREW_NO_EMOJI": "1", "LC_ALL": "en_US.UTF-8"
    ]
    // Not --greedy: for casks without a version number it downloads each one to compare.
    static let outdated = ["outdated", "--cask", "--greedy-auto-updates", "--json=v2"]
    static let installedInfo = ["info", "--cask", "--json=v2", "--installed"]
    static let update = ["update"]

    static func info(_ token: String) -> [String]? {
        isValidToken(token) ? ["info", "--cask", "--json=v2", token] : nil
    }

    static func isValidToken(_ token: String) -> Bool {
        token.utf8.count <= 128 && !token.contains("..") &&
            token.range(of: #"\A[a-z0-9][a-z0-9@+._-]*\z"#, options: .regularExpression) != nil
    }

    /// The only place that builds an upgrade.
    static func upgradeArguments(token: String, listed: [OutdatedCask]) -> [String]? {
        guard isValidToken(token), listed.contains(where: { $0.token == token }) else { return nil }
        return ["upgrade", "--cask", token]
    }

    static func findBrew(_ candidates: [String] = paths) -> String? {
        candidates.first { path in
            var info = stat()
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return lstat(resolved, &info) == 0 && info.st_mode & S_IFMT == S_IFREG &&
                (info.st_uid == 0 || info.st_uid == geteuid()) && info.st_mode & 0o6022 == 0 &&
                access(resolved, X_OK) == 0
        }
    }

    private static func casks(_ data: Data) -> [[String: Any]]? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["casks"] as? [[String: Any]]
    }

    /// Nil when anything about the list is unreadable, so a damaged answer never looks like a short list.
    static func parseOutdated(_ data: Data) -> [OutdatedCask]? {
        guard let entries = casks(data) else { return nil }
        var result: [OutdatedCask] = []
        for entry in entries {
            let versions = entry["installed_versions"]
            guard let token = entry["name"] as? String, isValidToken(token),
                  let current = entry["current_version"] as? String,
                  let installed = versions as? [String] ?? (versions as? String).map({ [$0] }), !installed.isEmpty
            else { return nil }
            result.append(OutdatedCask(token: token, installed: installed, current: current,
                                       pinned: entry["pinned"] as? Bool ?? false))
        }
        return result
    }

    static func parseInfo(_ data: Data, writable: (String) -> Bool = BrewCommand.canReplace) -> [CaskInfo]? {
        guard let entries = casks(data) else { return nil }
        var result: [CaskInfo] = []
        for entry in entries {
            guard let token = entry["token"] as? String else { return nil }
            let (apps, reason) = inspect(entry["artifacts"], writable: writable)
            let depends = entry["depends_on"] as? [String: Any] ?? [:]
            func needs(_ key: String) -> Bool { !((depends[key] as? [Any])?.isEmpty ?? (depends[key] == nil)) }
            result.append(CaskInfo(
                token: token, name: (entry["name"] as? [String])?.first ?? token,
                installed: entry["installed"] as? String, autoUpdates: entry["auto_updates"] as? Bool ?? false,
                appPaths: apps,
                terminalReason: reason ?? (needs("cask") ? "It also installs other apps that it depends on." : nil),
                installsTools: needs("formula")))
        }
        return result
    }

    private static let movedKinds: Set<String> = [
        "app", "suite", "artifact", "appimage", "font", "colorpicker", "prefpane", "qlplugin", "mdimporter",
        "dictionary", "service", "input_method", "internet_plugin", "keyboard_layout", "audio_unit_plugin",
        "vst_plugin", "vst3_plugin", "screen_saver", "binary", "manpage", "bash_completion", "zsh_completion",
        "fish_completion", "pwsh_completion", "generated_completion", "stage_only"
    ]
    static let unreadable = "Homebrew's description of this app could not be read."

    /// The app bundles a cask installs, and why it cannot be updated without a Terminal.
    private static func inspect(_ artifacts: Any?, writable: (String) -> Bool) -> ([String], String?) {
        guard let list = artifacts as? [[String: Any]], !list.isEmpty else { return ([], unreadable) }
        var apps: [String] = []
        var reason: String?
        func block(_ text: String) { if reason == nil { reason = text } }
        for entry in list {
            let kinds = entry.keys.filter { $0 != "target" }
            guard kinds.count == 1, let kind = kinds.first else { block(unreadable); continue }
            let arguments = entry[kind] as? [Any] ?? []
            if movedKinds.contains(kind) {
                var target = entry["target"] as? String ??
                    arguments.compactMap { ($0 as? [String: Any])?["target"] as? String }.first
                if target == nil, kind == "app" || kind == "suite", let source = arguments.first as? String {
                    target = (source as NSString).lastPathComponent
                }
                guard var path = target else {
                    if kind == "artifact" { block(unreadable) }
                    continue
                }
                if !path.hasPrefix("/") {
                    guard kind == "app" || kind == "suite" else { continue }
                    path = "/Applications/" + path
                }
                if kind == "app" || kind == "suite" { apps.append(path) }
                if !writable(path) { block("Your account cannot change " + path + ".") }
                continue
            }
            switch kind {
            case "zap": break // Runs on uninstall with --zap only, never during an update.
            case "pkg": block("It installs a system package, which asks for your password.")
            case "installer": block("It runs its own installer, which can ask for your password.")
            case "uninstall":
                guard let steps = entry[kind] as? [[String: Any]] else { block(unreadable); break }
                for key in steps.flatMap(\.keys) {
                    switch key {
                    case "quit", "signal", "login_item", "trash", "on_upgrade": break
                    case "pkgutil", "delete", "launchctl", "kext", "rmdir":
                        block("Removing the old version can ask for your password.")
                    case "script", "early_script":
                        block("It runs its own script to remove the old version, which can ask for your password.")
                    default: block("It has a removal step that Folder Atlas does not know.")
                    }
                }
            default:
                block(kind.contains("flight") ? "It runs its own scripts during the update, which can ask for your password."
                      : "It has an installation step that Folder Atlas does not know.")
            }
        }
        return (apps, reason)
    }

    /// Whether this user can replace what is at `path`, or create it.
    static func canReplace(_ path: String) -> Bool {
        var parent = (path as NSString).deletingLastPathComponent
        while parent != "/", !FileManager.default.fileExists(atPath: parent) {
            parent = (parent as NSString).deletingLastPathComponent
        }
        guard access(parent, W_OK) == 0 else { return false }
        return !FileManager.default.fileExists(atPath: path) || access(path, W_OK) == 0
    }

    /// "4.2,88" reads as "4.2"; the build is shown only when it is the sole difference.
    static func versions(_ from: String, _ to: String) -> (String, String) {
        func short(_ value: String) -> String { String(value.split(separator: ",").first ?? Substring(value)) }
        if short(from) != short(to) { return (short(from), short(to)) }
        return (from.replacingOccurrences(of: ",", with: " build "), to.replacingOccurrences(of: ",", with: " build "))
    }

    static func lastRefresh(cache: URL) -> Date? {
        let folders = [cache.appendingPathComponent("api"), cache.appendingPathComponent("api/internal")]
        return folders.flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        }
        .filter { $0.lastPathComponent.hasSuffix(".jws.json") }
        .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        .max()
    }
}

// MARK: - A run that is never cut off

/// Starts a tool that outlives the app: its own process group, output straight into a file,
/// no timeout and no way to cancel. The end arrives as a process event.
enum DetachedRun {
    static func start(tool: String, arguments: [String], environment: [String: String], log: URL,
                      onExit: @escaping @Sendable (Int32?) -> Void) -> pid_t? {
        let descriptor = open(log.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, descriptor, 1)
        posix_spawn_file_actions_adddup2(&actions, descriptor, 2)
        if #available(macOS 26, *) {
            posix_spawn_file_actions_addchdir(&actions, "/")
        } else {
            posix_spawn_file_actions_addchdir_np(&actions, "/")
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK
            | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var argv = ([tool] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, tool, &actions, &attributes, &argv, &envp) == 0 else { return nil }
        watch(pid, onExit: onExit)
        return pid
    }

    /// The status is nil for a process this launch did not start, because macOS does not give it.
    static func watch(_ pid: pid_t, onExit: @escaping @Sendable (Int32?) -> Void) {
        let queue = DispatchQueue(label: "brew-run")
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        @Sendable func collect(exited: Bool) {
            guard !source.isCancelled else { return }
            var status: Int32 = 0
            var reaped: pid_t
            repeat { reaped = waitpid(pid, &status, exited ? 0 : WNOHANG) } while reaped == -1 && errno == EINTR
            if reaped == pid {
                source.cancel()
                let signal = status & 0x7f
                onExit(signal == 0 ? (status >> 8) & 0xff : 128 + signal)
            } else if reaped == -1 && (exited || kill(pid, 0) != 0) {
                source.cancel()
                onExit(nil) // Not a child of this process.
            }
        }
        source.setEventHandler { collect(exited: true) }
        // The process may have ended before the source was watching.
        source.setRegistrationHandler { collect(exited: false) }
        source.resume()
    }

    static func startTime(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_status != UInt32(SZOMB) else { return nil }
        return info.pbi_start_tvsec
    }
}

// MARK: - State

struct BrewRow: Identifiable, Equatable, Sendable {
    let cask: OutdatedCask
    let info: CaskInfo?
    var id: String { cask.token }
    var name: String { info?.name ?? cask.token }
    var from: String { cask.installed.last ?? "" }
    var shownVersions: (String, String) { BrewCommand.versions(from, cask.current) }
    var terminalReason: String? { info == nil ? BrewCommand.unreadable : info?.terminalReason }
    var command: String { "brew upgrade --cask " + cask.token }
}

enum BrewList: Equatable {
    case unread, notInstalled, noData, reading
    case failed(String)
    case listed([BrewRow])
}

/// Written before an update starts, so a restarted app can find out what happened.
struct BrewJob: Codable, Equatable {
    /// Nil for "brew update".
    var token: String?
    var name: String
    var from: String
    var to: String
    var appPath: String?
    var log: String
    var pid: Int32 = 0
    var started: UInt64 = 0
}

struct BrewReport: Equatable {
    enum Outcome: Equatable {
        case updated(String), unchanged(String), unverified
        case refreshed, refreshFailed, refreshUnknown
    }
    let name: String
    let outcome: Outcome
    var note: String?
    var tail = ""
    var log: URL?

    var headline: String {
        switch outcome {
        case .updated(let version): return "Updated to " + version
        case .unchanged(let version): return "Still at " + version
        case .unverified: return "Could not check"
        case .refreshed: return "List refreshed"
        case .refreshFailed: return "The list was not refreshed"
        case .refreshUnknown: return "Could not check the refresh"
        }
    }
    var good: Bool {
        switch outcome {
        case .updated, .refreshed: return true
        default: return false
        }
    }
}

@MainActor final class BrewUpdatesModel: ObservableObject {
    /// One per app, so an update stays visible and stays the only one after leaving the page.
#if HEALTH_TEST
    /// Test builds never reach the real Homebrew, its marker or its logs.
    static let shared = BrewUpdatesModel(brew: nil, run: { _, _ in .couldNotLaunch }, launch: { _, _, _, _, _ in nil },
                                         runningPaths: { [] }, library: URL(fileURLWithPath: "/nonexistent"),
                                         dataDate: { nil }, writable: { _ in false })
#else
    static let shared: BrewUpdatesModel = {
        let model = BrewUpdatesModel()
        model.restore()
        return model
    }()
#endif

    typealias Runner = @Sendable (CommandInvocation, [String: String]) async -> CommandResult
    typealias Launcher = (_ tool: String, _ arguments: [String], _ environment: [String: String], _ log: URL,
                          _ onExit: @escaping @Sendable (Int32?) -> Void) -> pid_t?

    @Published private(set) var list = BrewList.unread
    @Published private(set) var job: BrewJob?
    @Published private(set) var preparing: String?
    @Published var pending: BrewRow?
    @Published var report: BrewReport?
    @Published var message = ""
    @Published private(set) var refreshedAt: Date?
    /// App bundles Homebrew manages, outdated or not. Every other app updates itself or in the App Store.
    @Published private(set) var managedAppPaths: Set<String> = []

    /// True while Homebrew may be changing apps. Folder Atlas must not replace itself meanwhile.
    var running: Bool { job != nil || preparing != nil }

    private let brew: String?
    private let run: Runner
    private let launch: Launcher
    private let runningPaths: () -> [String]
    private let folder: URL
    private let logs: URL
    private let dataDate: () -> Date?
    private let writable: @Sendable (String) -> Bool
    private var reading = 0

    init(brew: String? = BrewCommand.findBrew(),
         run: @escaping Runner = {
             await SystemCommand.run($0, timeout: .seconds(180), outputLimit: 32 << 20, environment: $1)
         },
         launch: @escaping Launcher = { DetachedRun.start(tool: $0, arguments: $1, environment: $2, log: $3, onExit: $4) },
         runningPaths: @escaping () -> [String] = {
             NSWorkspace.shared.runningApplications.flatMap { [$0.bundleURL, $0.executableURL].compactMap { $0?.path } }
         },
         library: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"),
         dataDate: (() -> Date?)? = nil,
         writable: @escaping @Sendable (String) -> Bool = { BrewCommand.canReplace($0) }) {
        self.brew = brew
        self.run = run
        self.launch = launch
        self.runningPaths = runningPaths
        folder = library.appendingPathComponent("Application Support/Folder Atlas")
        logs = library.appendingPathComponent("Logs/Folder Atlas")
        self.dataDate = dataDate ?? { BrewCommand.lastRefresh(cache: library.appendingPathComponent("Caches/Homebrew")) }
        self.writable = writable
        if brew == nil { list = .notInstalled }
    }

    private var marker: URL { folder.appendingPathComponent("brew-job.json") }

    private func output(_ arguments: [String]) async -> Data? {
        guard let brew else { return nil }
        let result = await run(CommandInvocation(tool: brew, arguments: arguments), BrewCommand.environment)
        guard case .exited(0, let output) = result, !output.truncated else { return nil }
        return output.stdout
    }

    private func outdated() async -> [OutdatedCask]? {
        await output(BrewCommand.outdated).flatMap(BrewCommand.parseOutdated)
    }

    private func info(_ arguments: [String]) async -> [CaskInfo]? {
        await output(arguments).flatMap { BrewCommand.parseInfo($0, writable: writable) }
    }

    /// Reads what Homebrew already has on disk. Without any such data it waits to be asked,
    /// because Homebrew would then download it.
    func load(evenWithoutData: Bool = false) async {
        guard brew != nil else { list = .notInstalled; return }
        guard !running else { return }
        refreshedAt = dataDate()
        guard refreshedAt != nil || evenWithoutData else { list = .noData; return }
        reading += 1
        let mine = reading
        list = .reading
        pending = nil
        let casks = await outdated()
        let details = casks == nil ? nil : await info(BrewCommand.installedInfo)
        guard mine == reading else { return }
        guard let casks else {
            list = .failed("Homebrew did not return a readable list. This does not mean everything is up to date.")
            return
        }
        managedAppPaths = Set((details ?? []).flatMap(\.appPaths))
        let known = Dictionary((details ?? []).map { ($0.token, $0) }, uniquingKeysWith: { first, _ in first })
        list = .listed(casks.map { BrewRow(cask: $0, info: known[$0.token]) }
            .filter { $0.info?.isFolderAtlas != true && $0.cask.token != "folder-atlas" }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }

    private func isOpen(_ paths: [String]) -> Bool {
        runningPaths().contains { running in paths.contains { running == $0 || running.hasPrefix($0 + "/") } }
    }

    private func newLog(_ name: String) -> URL? {
        let files = FileManager.default
        for directory in [folder, logs] {
            try? files.createDirectory(at: directory, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
        }
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let log = logs.appendingPathComponent("brew-\(name)-\(stamp).log")
        return files.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) ? log : nil
    }

    private func save(_ job: BrewJob) -> Bool {
        guard let data = try? JSONEncoder().encode(job) else { return false }
        return (try? data.write(to: marker, options: .atomic)) != nil
    }

    private func start(_ new: BrewJob, arguments: [String]) -> Bool {
        guard let brew, save(new) else { return false }
        var environment = SystemCommand.environment(adding: BrewCommand.environment)
        environment["USER"] = NSUserName()
        let pid = launch(brew, arguments, environment, URL(fileURLWithPath: new.log)) { [weak self] status in
            Task { @MainActor in await self?.finish(status) }
        }
        guard let pid else {
            try? FileManager.default.removeItem(at: marker)
            return false
        }
        var running = new
        running.pid = pid
        running.started = DetachedRun.startTime(pid) ?? 0
        _ = save(running)
        job = running
        return true
    }

    /// Reads everything again, then starts exactly one upgrade.
    func upgrade(_ token: String) async {
        guard !running, brew != nil else { return }
        preparing = token
        defer { preparing = nil }
        pending = nil
        report = nil
        message = ""
        guard BrewCommand.isValidToken(token), let casks = await outdated() else {
            message = "Homebrew's list could not be read again. Nothing was started."
            return
        }
        guard let arguments = BrewCommand.upgradeArguments(token: token, listed: casks),
              let cask = casks.first(where: { $0.token == token }) else {
            message = token + " is no longer listed as outdated. Nothing was started."
            return
        }
        guard !cask.pinned else { message = token + " is pinned in Homebrew. Nothing was started."; return }
        guard let query = BrewCommand.info(token), let found = await info(query),
              let detail = found.first(where: { $0.token == token }) else {
            message = BrewCommand.unreadable + " Nothing was started."
            return
        }
        guard !detail.isFolderAtlas else { message = "Folder Atlas does not update itself here."; return }
        if let reason = detail.terminalReason { message = reason + " Nothing was started."; return }
        let open = "Quit " + detail.name + " first, then update it. Nothing was started."
        guard !isOpen(detail.appPaths) else { message = open; return }
        guard let log = newLog(token) else { message = "The log file could not be created. Nothing was started."; return }
        let new = BrewJob(token: token, name: detail.name, from: detail.installed ?? cask.installed.last ?? "",
                          to: cask.current, appPath: detail.appPaths.first, log: log.path)
        // Again, directly before the start: the app may have been opened while Homebrew was reading.
        guard !isOpen(detail.appPaths) else { message = open; return }
        if !start(new, arguments: arguments) { message = "Homebrew could not be started." }
    }

    /// "brew update": the only action here that contacts the network besides an upgrade.
    func refresh() {
        guard !running, brew != nil else { return }
        pending = nil
        report = nil
        message = ""
        guard let log = newLog("update"),
              start(BrewJob(token: nil, name: "Homebrew", from: "", to: "", log: log.path), arguments: BrewCommand.update)
        else { message = "Homebrew could not be started."; return }
    }

    /// Picks up an update that was still running, or ended, while the app was closed.
    func restore() {
        guard job == nil, let data = try? Data(contentsOf: marker) else { return }
        guard let saved = try? JSONDecoder().decode(BrewJob.self, from: data) else {
            try? FileManager.default.removeItem(at: marker)
            return
        }
        job = saved
        if saved.pid > 0, DetachedRun.startTime(saved.pid) == saved.started {
            DetachedRun.watch(saved.pid) { [weak self] status in
                Task { @MainActor in await self?.finish(status) }
            }
        } else {
            Task { await finish(nil) }
        }
    }

    private var finishing = false

    /// The exit status never decides success. Only the installed version, read again, does.
    func finish(_ status: Int32?) async {
        guard let done = job, !finishing else { return }
        finishing = true
        defer { finishing = false }
        var result: BrewReport
        if let token = done.token {
            let detail: CaskInfo?
            if let query = BrewCommand.info(token) {
                detail = await info(query)?.first { $0.token == token }
            } else {
                detail = nil
            }
            let outcome: BrewReport.Outcome
            var note: String?
            if let installed = detail?.installed {
                if installed == done.from {
                    outcome = .unchanged(BrewCommand.versions(done.from, done.to).0)
                } else if let path = done.appPath, !FileManager.default.fileExists(atPath: path) {
                    outcome = .unverified
                    note = "Homebrew records a new version, but the app is not in its place."
                } else {
                    outcome = .updated(BrewCommand.versions(done.from, installed).1)
                }
            } else {
                outcome = .unverified
                note = "Homebrew did not say which version is installed now."
            }
            if let status, status != 0 {
                note = [note, "Homebrew ended with an error (code \(status))."].compactMap { $0 }.joined(separator: " ")
            } else if status == nil {
                note = [note, "Folder Atlas was not open for the whole update, so see the log for errors."]
                    .compactMap { $0 }.joined(separator: " ")
            }
            result = BrewReport(name: done.name, outcome: outcome, note: note)
        } else {
            result = BrewReport(name: done.name,
                                outcome: status == 0 ? .refreshed : status == nil ? .refreshUnknown : .refreshFailed)
        }
        result.log = URL(fileURLWithPath: done.log)
        result.tail = Self.tail(done.log)
        try? FileManager.default.removeItem(at: marker)
        report = result
        job = nil
        await load()
    }

    static func tail(_ path: String, lines: Int = 8) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 8192 ? size - 8192 : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
            .replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        return text.split(whereSeparator: \.isNewline).suffix(lines).joined(separator: "\n")
    }
}

// MARK: - Apps that Homebrew does not manage

/// Folder Atlas never downloads or installs these; it only opens the place that does.
enum AppUpdateRoute: Equatable {
    case appStore, ownUpdater

    static func of(_ app: URL) -> AppUpdateRoute {
        FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/_MASReceipt/receipt").path)
            ? .appStore : .ownUpdater
    }
    var title: String { self == .appStore ? "Open App Store Updates" : "Open app" }
    var hint: String {
        self == .appStore ? "This app is updated in the App Store." : "Use the app's own updater, often in its app menu."
    }
    func destination(_ app: URL) -> URL {
        self == .appStore ? URL(string: "macappstore://showUpdatesPage")! : app
    }
}

struct OtherAppUpdateButton: View {
    let app: URL
    var open: (URL) -> Void = { NSWorkspace.shared.open($0) }

    var body: some View {
        let route = AppUpdateRoute.of(app)
        Button(route.title) { open(route.destination(app)) }
            .help(route.hint)
            .accessibilityLabel(route.title + " for " + app.deletingPathExtension().lastPathComponent)
            .accessibilityHint(route.hint)
    }
}

// MARK: - View

/// Does not scroll by itself; place it inside the page's scroll view.
struct BrewUpdatesSection: View {
    @ObservedObject private var model: BrewUpdatesModel
    private let filter: String

    init(model: BrewUpdatesModel? = nil, filter: String = "") {
        self.model = model ?? .shared
        self.filter = filter
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let job = model.job { runningCard(job) }
            else if let token = model.preparing {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking \(token) before the update…") }
            }
            if let report = model.report { reportCard(report) }
            if !model.message.isEmpty {
                Label(model.message, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            content
        }
        .task { if model.list == .unread { await model.load() } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Homebrew apps").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    .studioElement("brew.title", "Homebrew apps heading")
                Spacer()
                if model.list != .notInstalled {
                    Button("Refresh list") { model.refresh() }.disabled(model.running || model.list == .reading)
                        .accessibilityHint("Contacts the network")
                        .studioElement("brew.refresh", "Refresh Homebrew list")
                }
            }
            if model.list != .notInstalled {
                Text("Homebrew data last refreshed: " +
                     (model.refreshedAt?.formatted(date: .abbreviated, time: .shortened) ?? "Not available") +
                     ". Refresh list contacts GitHub and Homebrew's servers and also updates Homebrew itself.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.list {
        case .unread: EmptyView()
        case .notInstalled:
            note("Homebrew is not installed in its usual place, so there are no Homebrew apps to update.")
        case .noData:
            note("Homebrew has no downloaded app data yet. Reading the list now may contact the network.")
            Button("Read list") { Task { await model.load(evenWithoutData: true) } }
        case .reading:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Reading Homebrew's list…") }
        case .failed(let text):
            note(text)
            Button("Try again") { Task { await model.load() } }.disabled(model.running)
        case .listed(let rows):
            let shown = rows.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }
            if rows.isEmpty {
                note("No outdated Homebrew apps in Homebrew's data.")
            } else if shown.isEmpty {
                note("No outdated Homebrew app matches the filter.")
            }
            ForEach(shown) { row in
                if model.job?.token != row.id { rowCard(row) }
            }
            Text("Apps that update themselves appear only when the installed copy is behind. Casks without a version number are left out, because checking them would download them.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12).background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
    }

    private func rowCard(_ row: BrewRow) -> some View {
        let (from, to) = row.shownVersions
        return card {
            HStack(spacing: 10) {
                icon(row)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.name).fontWeight(.semibold).lineLimit(2)
                    Text("Installed \(from)   ·   New \(to)" + (row.info?.autoUpdates == true ? "   ·   Also updates itself" : ""))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
                Spacer()
                if row.cask.pinned {
                    Text("Pinned").foregroundStyle(.secondary)
                } else if row.terminalReason != nil {
                    Button("Copy command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(row.command, forType: .string)
                    }.accessibilityLabel("Copy the update command for " + row.name)
                } else if model.pending?.id != row.id {
                    Button("Update…") { model.message = ""; model.pending = row }.disabled(model.running)
                        .accessibilityLabel("Update " + row.name)
                }
            }
            if row.cask.pinned {
                note("You pinned this version in Homebrew, so it is not updated.").font(.callout).foregroundStyle(.secondary)
            } else if let reason = row.terminalReason {
                note(reason + " Run this in Terminal:").font(.callout).foregroundStyle(.secondary)
                Text(row.command).font(.callout.monospaced()).textSelection(.enabled)
            } else if model.pending?.id == row.id {
                confirmation(row, from, to)
            }
        }
    }

    @ViewBuilder private func confirmation(_ row: BrewRow, _ from: String, _ to: String) -> some View {
        Divider()
        Text("Update \(row.name) from \(from) to \(to)?").fontWeight(.semibold)
            .fixedSize(horizontal: false, vertical: true)
        note("Homebrew downloads the new version and replaces the app. Once started it cannot be stopped, because a half replaced app might not open. Quitting Folder Atlas does not stop it. Keep \(row.name) closed until it is done." +
             (row.info?.installsTools == true ? " Homebrew may also install tools this app needs." : ""))
            .font(.callout)
        HStack {
            Spacer()
            Button("Cancel") { model.pending = nil }.keyboardShortcut(.cancelAction)
            Button("Update \(row.name) to \(to)") { Task { await model.upgrade(row.id) } }
                .buttonStyle(.borderedProminent).disabled(model.running)
        }
    }

    @ViewBuilder private func icon(_ row: BrewRow) -> some View {
        if let path = row.info?.appPaths.first, FileManager.default.fileExists(atPath: path) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: 34, height: 34)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "shippingbox.fill").font(.title2).foregroundStyle(.secondary)
                .frame(width: 34, height: 34).accessibilityHidden(true)
        }
    }

    private func logButton(_ url: URL) -> some View {
        Button("Show log in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    private func runningCard(_ job: BrewJob) -> some View {
        card {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(job.token == nil ? "Refreshing Homebrew's list…"
                     : "Updating \(job.name) to \(BrewCommand.versions(job.from, job.to).1)…").fontWeight(.semibold)
            }.accessibilityElement(children: .combine)
            note("It cannot be stopped halfway. You can leave this page or quit Folder Atlas; Homebrew carries on.")
                .font(.callout).foregroundStyle(.secondary)
            logButton(URL(fileURLWithPath: job.log))
        }
    }

    private func reportCard(_ report: BrewReport) -> some View {
        card {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: report.good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(report.good ? Color.mint : Color.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.headline).font(.headline)
                    Text(report.name).font(.caption).foregroundStyle(.secondary)
                }.accessibilityElement(children: .combine)
                Spacer()
                Button("Dismiss") { model.report = nil }
            }
            if let text = report.note { note(text).font(.callout) }
            if !report.tail.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(report.tail.split(separator: "\n").enumerated()), id: \.offset) { _, line in
                        Text(String(line)).lineLimit(2).truncationMode(.middle)
                    }
                }
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(9)
                .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .ignore).accessibilityLabel("Last lines of the log: " + report.tail)
            }
            if let log = report.log { logButton(log) }
        }
    }
}
