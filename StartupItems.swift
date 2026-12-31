import CryptoKit
import SwiftUI

// MARK: - Items

enum StartupPlace: String, Codable, CaseIterable, Sendable {
    case user, shared, system

    var title: String {
        switch self {
        case .user: return "Your account"
        case .shared: return "All users"
        case .system: return "System services"
        }
    }
    /// Agents run in your login session, daemons in the system domain.
    var isDaemon: Bool { self == .system }
}

struct StartupLocations: Sendable {
    let user: URL
    let shared: URL
    let system: URL

    func folder(_ place: StartupPlace) -> URL {
        switch place {
        case .user: return user
        case .shared: return shared
        case .system: return system
        }
    }
}

/// What a property list says. Nothing here comes from the file name.
struct StartupDefinition: Equatable, Sendable {
    var label: String
    var program: String?
    var script: String?
    var when: String
    var disabledKey: Bool
    var digest: String
}

struct StartupItem: Identifiable, Equatable, Sendable {
    let url: URL
    let place: StartupPlace
    /// Nil when the file could not be read or names no label.
    let definition: StartupDefinition?
    var isSharedName = false

    /// What `launchctl print-disabled` says, else the property list. Nil when macOS did not say.
    var enabled: Bool?
    var loaded: Bool?
    var running: Bool?

    var id: String { url.path }
    var label: String? { definition?.label }
    var owner: String { definition.flatMap { StartupInventory.owner(program: $0.script ?? $0.program) } ?? "Developer not known" }
    var name: String {
        guard let definition else { return url.lastPathComponent }
        return StartupInventory.owner(program: definition.script ?? definition.program) ?? definition.label
    }

    var state: String {
        guard definition != nil else { return "Not readable" }
        switch (enabled, running) {
        case (nil, _): return "Not available"
        case (false?, true?): return "Switched off, still running"
        case (false?, _): return "Switched off"
        case (true?, true?): return "On, running"
        case (true?, false?): return "On, not running"
        case (true?, nil): return "Not available"
        }
    }
}

enum StartupInventory {
    static let sizeLimit = 1_048_576

    /// A regular file of sensible size, never through a symlink.
    static func read(_ url: URL) -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= sizeLimit,
              let data = try? file.read(upToCount: sizeLimit + 1), data.count == info.st_size else { return nil }
        return data
    }

    static func definition(at url: URL, daemon: Bool) -> StartupDefinition? {
        guard let data = read(url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let label = plist["Label"] as? String, !label.isEmpty else { return nil }
        let arguments = plist["ProgramArguments"] as? [String] ?? []
        let program = plist["Program"] as? String ?? arguments.first ?? plist["BundleProgram"] as? String
        var script: String?
        if let program, ["sh", "bash", "zsh", "python", "python3", "node", "ruby", "perl", "env"]
            .contains(URL(fileURLWithPath: program).lastPathComponent) {
            script = arguments.dropFirst().first { $0.hasPrefix("/") }
        }
        return StartupDefinition(label: label, program: program, script: script, when: when(plist, daemon: daemon),
                                 disabledKey: plist["Disabled"] as? Bool ?? false,
                                 digest: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    static func when(_ plist: [String: Any], daemon: Bool) -> String {
        if plist["KeepAlive"] as? Bool == true { return "Always kept running" }
        var parts: [String] = []
        if plist["RunAtLoad"] as? Bool == true { parts.append(daemon ? "at startup" : "at login") }
        if plist["KeepAlive"] is [String: Any] { parts.append("kept running under some conditions") }
        if plist["StartInterval"] != nil || plist["StartCalendarInterval"] != nil { parts.append("on a schedule") }
        if parts.isEmpty { return "On demand" }
        let text = parts.joined(separator: " and ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// The app or developer in words, only where the path says it.
    static func owner(program: String?) -> String? {
        guard let program else { return nil }
        let parts = program.split(separator: "/").map(String.init)
        if let app = parts.first(where: { $0.hasSuffix(".app") }) { return String(app.dropLast(4)) }
        if let index = parts.firstIndex(of: "Application Support"), index + 2 < parts.count { return parts[index + 1] }
        if program.hasPrefix("/opt/homebrew/") || program.hasPrefix("/usr/local/Cellar/")
            || program.hasPrefix("/usr/local/opt/") { return "Homebrew" }
        return nil
    }

    /// Nil when the folder exists and cannot be listed. A folder that is not there holds nothing.
    static func list(_ place: StartupPlace, in folder: URL) -> [StartupItem]? {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                              options: .skipsHiddenFiles)
        } catch CocoaError.fileReadNoSuchFile { return [] } catch { return nil }
        return urls.filter { $0.pathExtension == "plist" }.map {
            let url = folder.appendingPathComponent($0.lastPathComponent)
            return StartupItem(url: url, place: place, definition: definition(at: url, daemon: place.isDaemon))
        }
    }

    /// `launchctl print-disabled`. True means switched off. macOS has written both `=> true` and
    /// `=> disabled`. Nil when the text is not the expected list.
    static func overrides(_ text: String) -> [String: Bool?]? {
        var inside = false, complete = false
        var result: [String: Bool?] = [:]
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if !inside {
                inside = line == "disabled services = {"
                continue
            }
            if line == "}" { complete = true; break }
            guard line.hasPrefix("\""), let arrow = line.range(of: "\" => ", options: .backwards) else { return nil }
            let label = String(line[line.index(after: line.startIndex)..<arrow.lowerBound])
            switch line[arrow.upperBound...] {
            case "true", "disabled": result.updateValue(true, forKey: label)
            case "false", "enabled": result.updateValue(false, forKey: label)
            default: result.updateValue(nil, forKey: label)
            }
        }
        return complete ? result : nil
    }

    /// `launchctl print <service>`: 113 means the service is not loaded.
    static func status(_ result: CommandResult) -> (loaded: Bool?, running: Bool?) {
        guard case .exited(let status, let output) = result else { return (nil, nil) }
        if status == 113 { return (false, false) }
        guard status == 0 else { return (nil, nil) }
        let state = output.text.split(separator: "\n").first { $0.hasPrefix("\tstate = ") }
        return (true, state.map { $0 == "\tstate = running" })
    }
}

// MARK: - Commands

enum StartupStep {
    case overrides(daemons: Bool)
    case status(StartupItem)
    case disable(StartupItem), enable(StartupItem)
    case unload(StartupItem), load(StartupItem)
}

enum StartupCommand: Equatable {
    case plain(CommandInvocation)
    case privileged(PrivilegedCommand)
}

struct StartupRules: Sendable {
    let locations: StartupLocations
    let uid: uid_t
    let ownIdentifier: String

    /// Why this item has no switch, or nil.
    func lock(_ item: StartupItem) -> String? {
        guard let definition = item.definition else { return "The file could not be read or names no valid item." }
        let label = definition.label.lowercased()
        let paths = [definition.program, definition.script].compactMap { $0 }
        if label.hasPrefix("com.apple") || paths.contains(where: { $0.hasPrefix("/System/") }) { return "Part of macOS." }
        if label == ownIdentifier.lowercased() || label.hasPrefix(ownIdentifier.lowercased() + ".")
            || paths.contains(where: { $0.contains("/Folder Atlas.app/") }) { return "Part of Folder Atlas." }
        if !SystemCommand.isValidDaemonLabel(definition.label) {
            return "Its name has characters that Folder Atlas does not pass to system tools."
        }
        if item.isSharedName { return "Another startup file uses the same name, so one switch would change both." }
        return nil
    }

    /// The file is still in its folder, is a plain file and still says what the list showed.
    func isUnchanged(_ item: StartupItem) -> Bool {
        guard let definition = item.definition,
              item.url.path == locations.folder(item.place).appendingPathComponent(item.url.lastPathComponent).path,
              item.url.pathExtension == "plist" else { return false }
        return StartupInventory.definition(at: item.url, daemon: item.place.isDaemon) == definition
    }

    /// macOS loads a system service here only from the file named after it.
    func canLoad(_ item: StartupItem) -> Bool {
        !item.place.isDaemon || item.url.lastPathComponent == (item.label ?? "") + ".plist"
    }

    /// The only place that builds a launchctl call.
    func command(_ step: StartupStep) -> StartupCommand? {
        func launchctl(_ arguments: [String]) -> StartupCommand {
            .plain(CommandInvocation(tool: "/bin/launchctl", arguments: arguments))
        }
        let item: StartupItem
        switch step {
        case .overrides(let daemons): return launchctl(["print-disabled", daemons ? "system" : "gui/\(uid)"])
        case .status(let value), .disable(let value), .enable(let value), .unload(let value), .load(let value):
            item = value
        }
        guard let label = item.label, SystemCommand.isValidDaemonLabel(label), isUnchanged(item) else { return nil }
        let daemon = item.place.isDaemon
        let target = (daemon ? "system" : "gui/\(uid)") + "/" + label
        if case .status = step { return launchctl(["print", target]) }
        guard lock(item) == nil else { return nil }
        switch step {
        case .disable: return daemon ? .privileged(.disableDaemon(label: label)) : launchctl(["disable", target])
        case .enable: return daemon ? .privileged(.enableDaemon(label: label)) : launchctl(["enable", target])
        case .unload: return daemon ? .privileged(.bootoutDaemon(label: label)) : launchctl(["bootout", target])
        case .load:
            guard canLoad(item) else { return nil }
            return daemon ? .privileged(.bootstrapDaemon(label: label)) : launchctl(["bootstrap", "gui/\(uid)", item.url.path])
        case .overrides, .status: return nil
        }
    }
}

// MARK: - Model

/// One change this app made, kept so it can be taken back.
struct StartupChange: Codable, Equatable {
    var path: String
    var label: String
    var place: StartupPlace
    var digest: String
    var wasEnabled: Bool
    var wasLoaded: Bool?
    var isEnabled: Bool
    var date: Date
}

struct StartupRequest: Equatable {
    var id: String
    var enable: Bool
    var isUndo = false
}

struct StartupResult: Equatable {
    enum Kind { case success, partial, failure, unchanged }
    var kind: Kind
    var text: String
}

@MainActor final class StartupModel: ObservableObject {
    typealias Runner = (CommandInvocation) async -> CommandResult
    typealias PrivilegedRunner = (PrivilegedCommand) async -> CommandResult

    static let recordKey = "startupChanges"
    static let recordLimit = 20

#if HEALTH_TEST
    /// Test builds never reach the real folders, launchctl or the app's settings.
    static let shared = StartupModel(
        rules: StartupRules(locations: StartupLocations(user: URL(fileURLWithPath: "/nonexistent/user"),
                                                        shared: URL(fileURLWithPath: "/nonexistent/shared"),
                                                        system: URL(fileURLWithPath: "/nonexistent/system")),
                            uid: 0, ownIdentifier: "local.folderatlas"),
        run: { _ in .couldNotLaunch }, privileged: { _ in .couldNotLaunch },
        defaults: UserDefaults(suiteName: "local.folderatlas.unused-test")!)
#else
    static let shared = StartupModel(
        rules: StartupRules(
            locations: StartupLocations(
                user: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents"),
                shared: URL(fileURLWithPath: "/Library/LaunchAgents"),
                system: URL(fileURLWithPath: "/Library/LaunchDaemons")),
            uid: getuid(), ownIdentifier: Bundle.main.bundleIdentifier ?? "local.folderatlas"),
        run: { await SystemCommand.run($0, timeout: .seconds(15), outputLimit: 1 << 20) },
        privileged: { await SystemCommand.run($0) },
        defaults: .standard)
#endif

    @Published var items: [StartupItem] = []
    @Published var unavailable: Set<StartupPlace> = []
    @Published var reading = false
    @Published var loadedOnce = false
    @Published var pending: StartupRequest?
    @Published var running: String?
    @Published var results: [String: StartupResult] = [:]
    @Published var changes: [StartupChange]
    @Published var filter = ""

    let rules: StartupRules
    private let run: Runner
    private let privileged: PrivilegedRunner
    private let defaults: UserDefaults

    init(rules: StartupRules, run: @escaping Runner, privileged: @escaping PrivilegedRunner, defaults: UserDefaults) {
        self.rules = rules
        self.run = run
        self.privileged = privileged
        self.defaults = defaults
        changes = defaults.data(forKey: Self.recordKey)
            .flatMap { try? JSONDecoder().decode([StartupChange].self, from: $0) } ?? []
    }

    func refresh() async {
        guard !reading, running == nil else { return }
        reading = true
        // A question asked about the old list must not be answered against the new one.
        pending = nil
        defer { reading = false }
        let locations = rules.locations
        let found = await Task.detached(priority: .utility) {
            StartupPlace.allCases.map { ($0, StartupInventory.list($0, in: locations.folder($0))) }
        }.value
        var next = found.flatMap { $0.1 ?? [] }
        let names = next.compactMap { item in item.label.map { "\(item.place.isDaemon)/\($0)" } }
        let repeated = Set(Dictionary(grouping: names, by: { $0 }).filter { $0.value.count > 1 }.keys)
        for index in next.indices {
            next[index].isSharedName = next[index].label.map { repeated.contains("\(next[index].place.isDaemon)/\($0)") } ?? false
        }
        let agents = await overrides(daemons: false), daemons = await overrides(daemons: true)
        for index in next.indices {
            next[index] = await state(next[index], next[index].place.isDaemon ? daemons : agents)
        }
        unavailable = Set(found.filter { $0.1 == nil }.map(\.0))
        items = next.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
        loadedOnce = true
    }

    private func overrides(daemons: Bool) async -> [String: Bool?]? {
        guard case .plain(let invocation)? = rules.command(.overrides(daemons: daemons)),
              case .exited(0, let output) = await run(invocation), !output.truncated else { return nil }
        return StartupInventory.overrides(output.text)
    }

    private func state(_ item: StartupItem, _ list: [String: Bool?]?) async -> StartupItem {
        var item = item
        item.enabled = nil
        (item.loaded, item.running) = (nil, nil)
        guard let definition = item.definition else { return item }
        if let list {
            if let override = list[definition.label] { item.enabled = override.map { !$0 } }
            else { item.enabled = !definition.disabledKey }
        }
        if case .plain(let invocation)? = rules.command(.status(item)) {
            (item.loaded, item.running) = StartupInventory.status(await run(invocation))
        }
        return item
    }

    private func reread(_ item: StartupItem) async -> StartupItem {
        await state(item, await overrides(daemons: item.place.isDaemon))
    }

    private func execute(_ step: StartupStep) async -> CommandResult {
        switch rules.command(step) {
        case .plain(let invocation): return await run(invocation)
        case .privileged(let command): return await privileged(command)
        case nil: return .couldNotLaunch
        }
    }

    // MARK: Asking

    func ask(_ id: String, enable: Bool) {
        guard running == nil, let item = items.first(where: { $0.id == id }), rules.lock(item) == nil,
              item.enabled != nil, item.enabled != enable else { return }
        results[id] = nil
        pending = StartupRequest(id: id, enable: enable)
    }

    /// The record that can be taken back for this item: same file, same content, still in the recorded state.
    func undoable(_ item: StartupItem) -> StartupChange? {
        changes.last {
            $0.path == item.id && $0.place == item.place && $0.label == item.label
                && $0.digest == item.definition?.digest && $0.isEnabled == item.enabled && rules.lock(item) == nil
        }
    }

    func askUndo(_ id: String) {
        guard running == nil, let item = items.first(where: { $0.id == id }), let change = undoable(item) else { return }
        results[id] = nil
        pending = StartupRequest(id: id, enable: change.wasEnabled, isUndo: true)
    }

    func dismiss() { pending = nil }

    /// Undoing a switch off of something that was not loaded must not start it.
    private func leavesUnloaded(_ item: StartupItem, _ request: StartupRequest) -> Bool {
        request.isUndo && request.enable && undoable(item)?.wasLoaded == false
    }

    /// Password dialogs this change will show.
    func passwordDialogs(_ request: StartupRequest, _ item: StartupItem) -> Int {
        guard item.place.isDaemon else { return 0 }
        let second = request.enable
            ? item.loaded != true && rules.canLoad(item) && !leavesUnloaded(item, request) : item.loaded != false
        return second ? 2 : 1
    }

    func confirmation(_ request: StartupRequest, _ item: StartupItem) -> (question: String, detail: String, button: String) {
        let name = item.name == item.label ? item.name : "\(item.name) (\(item.label ?? ""))"
        let moment = item.place.isDaemon ? "when your Mac starts" : "at login"
        var detail = request.enable ? "\(name) can start \(moment) again, and macOS is asked to load it now."
            : "\(name) no longer starts \(moment) and is stopped now. Some features of the app may stop working."
        if leavesUnloaded(item, request) {
            detail = "\(name) can start \(moment) again. It was not loaded before, so it is not started now."
        } else if request.enable && !rules.canLoad(item) {
            detail = "\(name) can start again at the next restart of your Mac."
        }
        if item.place == .shared { detail += " This changes your account only." }
        if item.place.isDaemon { detail += " This changes it for every user." }
        switch passwordDialogs(request, item) {
        case 1: detail += " macOS asks for an administrator password once."
        case 2: detail += " macOS asks for an administrator password twice."
        default: break
        }
        let verb = request.enable ? "Switch on" : "Switch off"
        return ("\(request.isUndo ? "Undo: \(verb.lowercased())" : verb) \(item.name)?", detail, "\(verb) \(item.name)")
    }

    // MARK: Changing

    func confirm() async {
        guard running == nil, !reading, let request = pending,
              let index = items.firstIndex(where: { $0.id == request.id }) else { return }
        pending = nil
        running = request.id
        defer { running = nil }
        let (result, item) = await change(items[index], request)
        if let now = items.firstIndex(where: { $0.id == request.id }) { items[now] = item }
        results[request.id] = result
    }

    private func change(_ listed: StartupItem, _ request: StartupRequest) async -> (StartupResult, StartupItem) {
        let enable = request.enable
        func failed(_ text: String) -> StartupResult { StartupResult(kind: .failure, text: text) }
        guard rules.isUnchanged(listed), rules.lock(listed) == nil else {
            return (failed("This item changed since the list was read. Nothing was changed. Refresh the list."), listed)
        }
        let before = await reread(listed)
        guard let wasEnabled = before.enabled else {
            return (failed("macOS did not say whether this item is on. Nothing was changed."), before)
        }
        if request.isUndo && undoable(before) == nil {
            return (failed("This item is no longer in the state that was recorded. Nothing was changed."), before)
        }
        if wasEnabled == enable {
            return (StartupResult(kind: .unchanged, text: "It was already switched \(enable ? "on" : "off")."), before)
        }
        let leaveUnloaded = leavesUnloaded(before, request)

        let first = await execute(enable ? .enable(before) : .disable(before))
        if first == .passwordCancelled { return (StartupResult(kind: .unchanged, text: "Cancelled. Nothing was changed."), before) }
        var after = await reread(before)
        if after.enabled == wasEnabled {
            return (failed(first.succeeded ? "macOS reported success, but the item is still switched \(wasEnabled ? "on" : "off")."
                           : "macOS did not switch it \(enable ? "on" : "off"). Nothing was changed."), after)
        }
        if after.enabled == nil {
            guard first.succeeded else { return (failed("The change failed and its state could not be read."), after) }
            record(before, enabled: enable)
            return (StartupResult(kind: .partial, text: "macOS accepted the change, but its state could not be read back. "
                                  + "Refresh the list to check."), after)
        }
        record(before, enabled: enable)

        var second: CommandResult?
        if enable {
            if after.loaded != true && !leaveUnloaded && rules.canLoad(after) { second = await execute(.load(after)) }
        } else if after.loaded != false {
            second = await execute(.unload(after))
        }
        if second != nil { after = await reread(after) }
        let cancelled = second == .passwordCancelled ? " The second password request was cancelled." : ""

        if !enable {
            if after.enabled != false { return (failed("The item is switched on again. Refresh the list."), after) }
            switch after.loaded {
            case false?: return (StartupResult(kind: .success, text: "Switched off."), after)
            case true?:
                return (StartupResult(kind: .partial, text: "Partly done. It will not start again, but it is still loaded "
                                      + "until you \(after.place.isDaemon ? "restart your Mac" : "log out")." + cancelled), after)
            case nil:
                return (StartupResult(kind: .partial, text: "Switched off, but macOS did not say whether it stopped."
                                      + cancelled), after)
            }
        }
        if after.enabled != true { return (failed("The item is switched off again. Refresh the list."), after) }
        if after.loaded == true { return (StartupResult(kind: .success, text: "Switched on."), after) }
        if leaveUnloaded { return (StartupResult(kind: .success, text: "Switched on. It was not loaded before, so it was not started."), after) }
        let later = after.place.isDaemon ? "after a restart" : "at your next login"
        if !rules.canLoad(after) { return (StartupResult(kind: .success, text: "Switched on. It can start \(later)."), after) }
        return (StartupResult(kind: .partial, text: "Partly done. Switched on, but macOS did not load it now. "
                              + "It should load \(later)." + cancelled), after)
    }

    private func record(_ before: StartupItem, enabled: Bool) {
        guard let definition = before.definition, let was = before.enabled else { return }
        changes.removeAll { $0.path == before.id }
        changes.append(StartupChange(path: before.id, label: definition.label, place: before.place,
                                     digest: definition.digest, wasEnabled: was, wasLoaded: before.loaded,
                                     isEnabled: enabled, date: Date()))
        changes = Array(changes.suffix(Self.recordLimit))
        defaults.set(try? JSONEncoder().encode(changes), forKey: Self.recordKey)
    }

    func visible(_ place: StartupPlace) -> [StartupItem] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        return items.filter { item in
            item.place == place && (query.isEmpty || [item.name, item.label ?? "", item.definition?.program ?? "",
                                                      item.url.lastPathComponent]
                .contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }
}

// MARK: - View

struct StartupSection: View {
    @ObservedObject var model: StartupModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if !model.loadedOnce {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Reading startup items…") }
            } else {
                if model.items.count > 8 {
                    TextField("Filter by name", text: $model.filter).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                        .accessibilityLabel("Filter startup items")
                }
                ForEach(StartupPlace.allCases, id: \.self) { group($0) }
            }
        }
        // Not `.task`: leaving the page must not cancel a read that a quick return would then skip.
        .onAppear { Task { await model.refresh() } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Login & background items").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(model.reading || model.running != nil).help("Read the list again")
                    .accessibilityLabel("Read startup items again")
            }
            note("Programs that start by themselves. Switching one off keeps its file, so you can switch it on again.")
            note("Apps under Open at Login can only be switched off in System Settings, because macOS lets no other app do it.")
            Link("Open Login Items Settings",
                 destination: URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 480, alignment: .leading)
    }

    @ViewBuilder private func group(_ place: StartupPlace) -> some View {
        let rows = model.visible(place)
        VStack(alignment: .leading, spacing: 10) {
            Text(place.title).font(.headline).accessibilityAddTraits(.isHeader)
            if model.unavailable.contains(place) {
                Text("Not available").foregroundStyle(.secondary)
            } else if rows.isEmpty {
                Text(model.filter.isEmpty ? "No startup files here." : "No match.").foregroundStyle(.secondary)
            } else {
                ForEach(rows) { row($0) }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .atlasPanel()
    }

    private func row(_ item: StartupItem) -> some View {
        let lock = model.rules.lock(item)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    if let definition = item.definition {
                        if item.name != definition.label { detail(definition.label) }
                        detail("Starts " + Self.short(definition.script ?? definition.program))
                            .help(definition.script ?? definition.program ?? "")
                        detail(definition.when)
                    }
                }.accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 6) {
                    if lock == nil, let enabled = item.enabled {
                        Toggle("Start \(item.name)", isOn: Binding(get: { enabled }, set: { model.ask(item.id, enable: $0) }))
                            .toggleStyle(.switch).labelsHidden().tint(.teal)
                            .disabled(model.running != nil || model.reading)
                            .accessibilityLabel("\(item.name), \(item.label ?? "")")
                    }
                    Text(item.state).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }
            }
            if let reason = lock ?? (item.enabled == nil ? "No switch, because macOS did not say whether it is on." : nil) {
                Label(reason, systemImage: "lock").font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let request = model.pending, request.id == item.id { confirmation(request, item) }
            if model.running == item.id {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(item.place.isDaemon ? "Working. If macOS asks for a password, this waits for you." : "Working…")
                        .fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
            }
            if let result = model.results[item.id] { outcome(result) }
            if let change = model.undoable(item), model.running != item.id, model.pending?.id != item.id {
                HStack {
                    detail("Switched \(change.isEnabled ? "on" : "off") here on "
                           + change.date.formatted(date: .abbreviated, time: .shortened))
                    Spacer()
                    Button("Undo…") { model.askUndo(item.id) }.disabled(model.running != nil || model.reading)
                        .accessibilityLabel("Undo the change to \(item.name)")
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    private func detail(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
    }

    private func confirmation(_ request: StartupRequest, _ item: StartupItem) -> some View {
        let text = model.confirmation(request, item)
        return VStack(alignment: .leading, spacing: 8) {
            Text(text.question).fontWeight(.semibold)
            Text(text.detail).lineSpacing(3).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 480, alignment: .leading)
            HStack {
                Button("Cancel", role: .cancel) { model.dismiss() }
                Button(text.button) { Task { await model.confirm() } }.buttonStyle(.borderedProminent).tint(.teal)
                    .disabled(model.reading)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain).accessibilityLabel("Confirm change to \(item.name)")
    }

    private func outcome(_ result: StartupResult) -> some View {
        let style: (symbol: String, color: Color, word: String) = switch result.kind {
        case .success: ("checkmark.circle.fill", .mint, "Done")
        case .partial: ("exclamationmark.circle.fill", .orange, "Partly done")
        case .failure: ("exclamationmark.triangle.fill", .orange, "Problem")
        case .unchanged: ("info.circle", .secondary, "Note")
        }
        return Label {
            Text(result.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: style.symbol).foregroundStyle(style.color).accessibilityLabel(style.word)
        }
    }

    private static func short(_ path: String?) -> String {
        guard let path else { return "a program that is not named" }
        let parts = path.split(separator: "/")
        if let app = parts.firstIndex(where: { $0.hasSuffix(".app") }), app < parts.count - 1 {
            return "\(parts.last!) in \(parts[app])"
        }
        return (path as NSString).abbreviatingWithTildeInPath
    }
}
