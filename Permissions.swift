import InterfaceStudio
import SwiftUI
import AppKit
import SQLite3

// The permission records macOS keeps in its two TCC databases, read and never written.
// Column meanings are undocumented by Apple, so anything unexpected is reported, not guessed.

/// The only services this page shows or resets. There is deliberately no "All".
enum TCCService: String, CaseIterable, Sendable {
    case accessibility = "Accessibility"
    case fullDiskAccess = "SystemPolicyAllFiles"
    case inputMonitoring = "ListenEvent"
    case screenRecording = "ScreenCapture"
    case camera = "Camera"
    case microphone = "Microphone"
    case automation = "AppleEvents"

    var databaseName: String { "kTCCService" + rawValue }

    var title: String {
        switch self {
        case .accessibility: "Accessibility"
        case .fullDiskAccess: "Full Disk Access"
        case .inputMonitoring: "Input Monitoring"
        case .screenRecording: "Screen Recording"
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .automation: "Automation"
        }
    }

    var symbol: String {
        switch self {
        case .accessibility: "accessibility"
        case .fullDiskAccess: "internaldrive"
        case .inputMonitoring: "keyboard"
        case .screenRecording: "rectangle.dashed.badge.record"
        case .camera: "camera"
        case .microphone: "mic"
        case .automation: "gearshape.2"
        }
    }

    var meaning: String {
        switch self {
        case .accessibility: "Can control your Mac: click, type and read windows."
        case .fullDiskAccess: "Can read protected files, such as Mail and Messages."
        case .inputMonitoring: "Can see what you type, also in other apps."
        case .screenRecording: "Can see what is on your screen."
        case .camera: "Can use the camera."
        case .microphone: "Can use the microphone."
        case .automation: "Can control the named app."
        }
    }

    /// Apps cannot ask for Full Disk Access, only the user can turn it on.
    var nextStep: String {
        self == .fullDiskAccess ? "The app has no access until you turn it on again in System Settings."
            : "The app has to ask again the next time it needs it."
    }

    var settingsURL: URL {
        let anchor = switch self {
        case .accessibility: "Privacy_Accessibility"
        case .fullDiskAccess: "Privacy_AllFiles"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .screenRecording: "Privacy_ScreenCapture"
        case .camera: "Privacy_Camera"
        case .microphone: "Privacy_Microphone"
        case .automation: "Privacy_Automation"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?" + anchor)!
    }
}

enum PermissionState: Equatable, Sendable {
    case allowed, denied, limited, unknown

    init(authValue: Int64?) {
        switch authValue {
        case 0: self = .denied
        case 2: self = .allowed
        case 3: self = .limited
        default: self = .unknown
        }
    }

    var word: String {
        switch self {
        case .allowed: "Allowed"
        case .denied: "Denied"
        case .limited: "Limited"
        case .unknown: "Unknown"
        }
    }

    var symbol: String {
        switch self {
        case .allowed: "checkmark.circle.fill"
        case .denied: "xmark.circle"
        case .limited: "circle.lefthalf.filled"
        case .unknown: "questionmark.circle"
        }
    }
}

enum TCCScope: String, Sendable {
    case system, user
    var label: String { self == .system ? "All users" : "Your account" }
    var databaseLabel: String { self == .system ? "list for this Mac" : "list for your account" }
}

enum TCCClientKind: Equatable, Sendable {
    case bundleID, path, other
}

struct PermissionEntry: Equatable, Identifiable, Sendable {
    let service: TCCService
    let client: String
    let kind: TCCClientKind
    let state: PermissionState
    let scope: TCCScope
    /// The controlled app, for Automation only.
    var target: String?

    var id: String { [scope.rawValue, service.rawValue, client, target ?? ""].joined(separator: "\u{1f}") }
}

enum TCCUnreadable: Equatable, Sendable {
    case missing
    case noAccess
    case notADatabase
    case busy
    case unfinishedWrite
    case unknownSchema
    case missingColumns([String])
    case failed(Int32)

    var reason: String {
        switch self {
        case .missing: "The database file was not found."
        case .noAccess: "macOS does not let Folder Atlas open it without Full Disk Access."
        case .notADatabase: "The file is not a database."
        case .busy: "macOS was writing to it. Try Refresh."
        case .unfinishedWrite: "It has an unfinished write that cannot be read without changing files. Try Refresh later."
        case .unknownSchema: "Its layout is unknown to this version of Folder Atlas."
        case .missingColumns(let names): "Its layout is unknown to this version of Folder Atlas. Missing: \(names.joined(separator: ", "))."
        case .failed(let code): "Reading it failed with database error \(code)."
        }
    }
}

enum TCCRead: Equatable, Sendable {
    case read([PermissionEntry])
    case notReadable(TCCUnreadable)

    var entries: [PermissionEntry] {
        if case .read(let entries) = self { return entries }
        return []
    }
    var problem: TCCUnreadable? {
        if case .notReadable(let problem) = self { return problem }
        return nil
    }
}

struct TCCDatabases: Sendable {
    let system: URL
    let user: URL

    static var standard: TCCDatabases {
        let tail = "Library/Application Support/com.apple.TCC/TCC.db"
        return TCCDatabases(system: URL(fileURLWithPath: "/" + tail),
                            user: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(tail))
    }
}

struct PermissionSnapshot: Equatable, Sendable {
    let system: TCCRead
    let user: TCCRead

    subscript(scope: TCCScope) -> TCCRead { scope == .system ? system : user }
    var entries: [PermissionEntry] { system.entries + user.entries }
    var readableCount: Int { [system, user].filter { $0.problem == nil }.count }
    var needsFullDiskAccess: Bool { system.problem == .noAccess || user.problem == .noAccess }
}

enum TCCStore {
    private static let columns = ["service", "client", "client_type", "auth_value", "indirect_object_identifier"]

    static func snapshot(_ databases: TCCDatabases) -> PermissionSnapshot {
        PermissionSnapshot(system: read(databases.system, scope: .system), user: read(databases.user, scope: .user))
    }

    static func read(_ url: URL, scope: TCCScope) -> TCCRead {
        // A plain open first, because it tells a missing file from a refused one.
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: return .notReadable(.missing)
            case EPERM, EACCES: return .notReadable(.noAccess)
            default: return .notReadable(.failed(SQLITE_CANTOPEN))
            }
        }
        var header = [UInt8](repeating: 0, count: 20)
        let length = Darwin.read(descriptor, &header, header.count)
        close(descriptor)
        guard length == header.count, header.starts(with: Array("SQLite format 3\0".utf8)) else {
            return .notReadable(.notADatabase)
        }

        // Opening a write-ahead database can create its side files. Without pending changes in a log,
        // "immutable" reads the file alone and touches nothing.
        var immutable = false
        if header[18] == 2 || header[19] == 2 {
            var log = stat()
            let pending = stat(url.path + "-wal", &log) == 0 && log.st_size > 0
            let indexed = access(url.path + "-shm", F_OK) == 0
            if pending && !indexed { return .notReadable(.unfinishedWrite) }
            immutable = !pending
        }

        var handle: OpaquePointer?
        let address = url.absoluteURL.absoluteString + (immutable ? "?mode=ro&immutable=1" : "?mode=ro")
        let opened = sqlite3_open_v2(address, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK, let database = handle else { return .notReadable(problem(opened)) }
        sqlite3_busy_timeout(database, 500)

        var found = Set<String>()
        let schema = rows(database, "PRAGMA table_info(access)") { found.insert(text($0, 1)?.lowercased() ?? "") }
        guard schema == SQLITE_DONE else { return .notReadable(problem(schema)) }
        guard !found.isEmpty else { return .notReadable(.unknownSchema) }
        let missing = columns.filter { !found.contains($0) }
        guard missing.isEmpty else { return .notReadable(.missingColumns(missing)) }

        let wanted = TCCService.allCases.map { "'\($0.databaseName)'" }.joined(separator: ",")
        let targetKind = found.contains("indirect_object_identifier_type") ? "indirect_object_identifier_type" : "0"
        var entries = [PermissionEntry]()
        let query = "SELECT \(columns.joined(separator: ", ")), \(targetKind) FROM access WHERE service IN (\(wanted))"
        let status = rows(database, query) { row in
            guard let name = text(row, 0), let service = TCCService.allCases.first(where: { $0.databaseName == name }),
                  let client = text(row, 1), !client.isEmpty else { return }
            let kind: TCCClientKind = switch integer(row, 2) {
            case 0: client.hasPrefix("/") ? .path : .bundleID
            case 1: .path
            default: .other
            }
            var target = service == .automation ? text(row, 4) : nil
            if target == "UNUSED" || target?.isEmpty == true { target = nil }
            entries.append(PermissionEntry(service: service, client: client, kind: kind,
                                           state: PermissionState(authValue: integer(row, 3)), scope: scope, target: target))
        }
        // Half a list would look complete, so any error drops it.
        guard status == SQLITE_DONE else { return .notReadable(problem(status)) }
        return .read(entries)
    }

    private static func problem(_ code: Int32) -> TCCUnreadable {
        switch code & 0xff {
        case SQLITE_BUSY, SQLITE_LOCKED: .busy
        case SQLITE_NOTADB, SQLITE_CORRUPT: .notADatabase
        case SQLITE_AUTH, SQLITE_PERM: .noAccess
        default: .failed(code)
        }
    }

    private static func rows(_ database: OpaquePointer, _ sql: String, _ each: (OpaquePointer) -> Void) -> Int32 {
        var statement: OpaquePointer?
        var status = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard status == SQLITE_OK, let statement else { return status }
        while true {
            status = sqlite3_step(statement)
            guard status == SQLITE_ROW else { return status }
            each(statement)
        }
    }

    private static func text(_ row: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(row, column).map { String(cString: $0) }
    }

    private static func integer(_ row: OpaquePointer, _ column: Int32) -> Int64? {
        sqlite3_column_type(row, column) == SQLITE_INTEGER ? sqlite3_column_int64(row, column) : nil
    }
}

enum ResetOutcome: Equatable, Sendable {
    case reset
    case stillListed
    case couldNotCheck
    case failed(String)

    var title: String {
        switch self {
        case .reset: "Reset"
        case .stillListed: "Still listed"
        case .couldNotCheck: "Could not check"
        case .failed: "Reset failed"
        }
    }
}

enum PermissionReset {
    /// Without a bundle ID `tccutil reset` clears the service for every app, so this is the only
    /// place that builds the arguments, and it returns exactly three or nothing.
    static func invocation(_ service: TCCService, bundleID: String) -> CommandInvocation? {
        guard isValidBundleID(bundleID) else { return nil }
        return CommandInvocation(tool: "/usr/bin/tccutil", arguments: ["reset", service.rawValue, bundleID])
    }

    static func isValidBundleID(_ id: String) -> Bool {
        let bytes = id.utf8
        guard !bytes.isEmpty, bytes.count <= 255, bytes.first != UInt8(ascii: "-"),
              !id.split(separator: ".", omittingEmptySubsequences: false).contains("") else { return false }
        return bytes.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_"): true
            default: false
            }
        }
    }

    static func failure(_ result: CommandResult) -> String? {
        switch result {
        case .exited(0, _): return nil
        case .exited(let status, let output):
            let said = output.errorText.trimmingCharacters(in: .whitespacesAndNewlines)
            return "macOS ended the reset with code \(status)." + (said.isEmpty ? "" : " It said: " + String(said.prefix(300)))
        case .couldNotLaunch: return "The reset tool could not be started."
        case .timedOut: return "The reset tool did not answer in time."
        case .cancelled, .passwordCancelled: return "The reset was stopped."
        }
    }

    /// What the databases say after a command that succeeded.
    static func outcome(of entry: PermissionEntry, after snapshot: PermissionSnapshot) -> ResetOutcome {
        if snapshot.entries.contains(where: { $0.service == entry.service && $0.client == entry.client }) { return .stillListed }
        return snapshot[entry.scope].problem == nil ? .reset : .couldNotCheck
    }
}

struct PermissionApp {
    let name: String
    var icon: NSImage?

    @MainActor static func find(_ identifier: String, _ kind: TCCClientKind) -> PermissionApp? {
        let url: URL?
        switch kind {
        case .bundleID: url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)
        case .path: url = FileManager.default.fileExists(atPath: identifier) ? URL(fileURLWithPath: identifier) : nil
        case .other: url = nil
        }
        guard let url else { return nil }
        var name = FileManager.default.displayName(atPath: url.path)
        if name.hasSuffix(".app") { name.removeLast(4) }
        return PermissionApp(name: name, icon: NSWorkspace.shared.icon(forFile: url.path))
    }
}

struct PermissionRow: Identifiable {
    let entry: PermissionEntry
    let name: String
    let targetName: String?
    let icon: NSImage?
    var id: String { entry.id }
}

@MainActor final class PermissionsModel: ObservableObject {
    @Published var snapshot: PermissionSnapshot?
    @Published var rows = [PermissionRow]()
    @Published var reading = false
    @Published var query = ""
    /// The entry whose reset is being asked about, run or reported.
    @Published var pending: PermissionRow?
    @Published var resetting = false
    @Published var outcome: ResetOutcome?

    let databases: TCCDatabases
    let ownBundleID: String?
    private let lookup: @MainActor (String, TCCClientKind) -> PermissionApp?
    private let run: @Sendable (CommandInvocation) async -> CommandResult
    let openSettings: @MainActor (URL) -> Void

    init(databases: TCCDatabases = .standard,
         ownBundleID: String? = Bundle.main.bundleIdentifier,
         lookup: @escaping @MainActor (String, TCCClientKind) -> PermissionApp? = PermissionApp.find,
         run: @escaping @Sendable (CommandInvocation) async -> CommandResult = { await SystemCommand.run($0, timeout: .seconds(30)) },
         openSettings: @escaping @MainActor (URL) -> Void = { _ = NSWorkspace.shared.open($0) }) {
        self.databases = databases
        self.ownBundleID = ownBundleID
        self.lookup = lookup
        self.run = run
        self.openSettings = openSettings
    }

    func load() async {
        guard !reading else { return }
        reading = true
        defer { reading = false }
        show(await fetch())
    }

    private func fetch() async -> PermissionSnapshot {
        let databases = databases
        return await Task.detached(priority: .userInitiated) { TCCStore.snapshot(databases) }.value
    }

    private func show(_ found: PermissionSnapshot) {
        var known = [String: PermissionApp?]()
        func app(_ identifier: String, _ kind: TCCClientKind) -> PermissionApp? {
            if let cached = known[identifier] { return cached }
            let value = lookup(identifier, kind)
            known[identifier] = value
            return value
        }
        snapshot = found
        rows = found.entries.map { entry in
            let owner = app(entry.client, entry.kind)
            let target = entry.target.map { app($0, $0.hasPrefix("/") ? .path : .bundleID)?.name ?? $0 }
            return PermissionRow(entry: entry, name: owner?.name ?? entry.client, targetName: target, icon: owner?.icon)
        }.sorted {
            // Entries without a known app go last.
            let unnamed = ($0.name == $0.entry.client, $1.name == $1.entry.client)
            if unnamed.0 != unnamed.1 { return unnamed.1 }
            let order = $0.name.localizedStandardCompare($1.name)
            if order != .orderedSame { return order == .orderedAscending }
            return ($0.targetName ?? "", $0.id) < ($1.targetName ?? "", $1.id)
        }
    }

    var visible: [PermissionRow] {
        let wanted = query.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return rows }
        return rows.filter { row in
            [row.name, row.entry.client, row.targetName ?? "", row.entry.service.title, row.entry.state.word]
                .contains { $0.localizedStandardContains(wanted) }
        }
    }

    func canReset(_ entry: PermissionEntry) -> Bool {
        entry.kind == .bundleID && PermissionReset.invocation(entry.service, bundleID: entry.client) != nil
    }

    func isOwn(_ entry: PermissionEntry) -> Bool {
        guard let ownBundleID else { return false }
        return entry.client.caseInsensitiveCompare(ownBundleID) == .orderedSame
    }

    /// The apps that lose their Automation entry together with this one.
    func targets(of row: PermissionRow) -> [String] {
        var seen = Set<String>()
        return rows.filter { $0.entry.service == .automation && $0.entry.client == row.entry.client }
            .compactMap(\.targetName).filter { seen.insert($0).inserted }
    }

    func ask(_ row: PermissionRow) {
        guard !resetting, pending == nil, canReset(row.entry) else { return }
        outcome = nil
        pending = row
    }

    func dismiss() {
        guard !resetting else { return }
        pending = nil
        outcome = nil
    }

    func confirm() async {
        guard !resetting, outcome == nil, let row = pending, row.entry.kind == .bundleID,
              let invocation = PermissionReset.invocation(row.entry.service, bundleID: row.entry.client) else { return }
        resetting = true
        defer { resetting = false }
        let failure = PermissionReset.failure(await run(invocation))
        let found = await fetch()
        show(found)
        outcome = failure.map(ResetOutcome.failed) ?? PermissionReset.outcome(of: row.entry, after: found)
    }
}

/// Content without its own scroll view, to sit inside a page that already scrolls.
struct PermissionsSection: View {
    @ObservedObject var model: PermissionsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if let snapshot = model.snapshot {
                if snapshot.needsFullDiskAccess { accessCard(snapshot) }
                problems(snapshot)
                if snapshot.readableCount > 0 { list }
            } else {
                HStack { ProgressView().controlSize(.small); Text("Reading permissions…") }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await model.load() }
        .sheet(isPresented: Binding(get: { model.pending != nil }, set: { if !$0 { model.dismiss() } })) {
            PermissionResetSheet(model: model).interactiveDismissDisabled(model.resetting)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Permissions", systemImage: "hand.raised").font(.title2.bold())
                    .accessibilityAddTraits(.isHeader).studioElement("permissions.title", "Permissions heading")
                Spacer()
                if model.reading { ProgressView().controlSize(.small) }
                Button("Refresh") { Task { await model.load() } }.disabled(model.reading)
                    .studioElement("permissions.refresh", "Refresh permissions")
            }
            Text("Which apps macOS has on record for sensitive access. Folder Atlas reads these lists and never edits them.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func accessCard(_ snapshot: PermissionSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Full Disk Access is needed", systemImage: "lock").font(.title3.bold()).foregroundStyle(.orange)
            Text(snapshot.readableCount == 0
                 ? "macOS only shows these lists to apps with Full Disk Access. Turn it on for Folder Atlas in System Settings, then quit and open the app again."
                 : "Part of the lists stays hidden without it. Turn on Full Disk Access for Folder Atlas in System Settings, then quit and open the app again.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Full Disk Access Settings") { model.openSettings(TCCService.fullDiskAccess.settingsURL) }
                .studioElement("permissions.access", "Open Full Disk Access settings")
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private func problems(_ snapshot: PermissionSnapshot) -> some View {
        let broken = [TCCScope.system, .user].compactMap { scope in snapshot[scope].problem.map { (scope, $0) } }
        if snapshot.system.problem == nil, snapshot.user.problem == .missing {
            // Newer macOS versions keep this list where no app can read it, so there is nothing to repair.
            Label("macOS keeps the list for your account private, for example camera and microphone. You find it in System Settings under Privacy & Security.",
                  systemImage: "info.circle").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if !broken.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label(snapshot.readableCount == 0 ? "Not readable" : "Incomplete: one list is not readable",
                      systemImage: "exclamationmark.triangle").font(.headline).foregroundStyle(.orange)
                ForEach(broken, id: \.0) { scope, problem in
                    Text("The \(scope.databaseLabel): \(problem.reason)").fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private var list: some View {
        let visible = model.visible
        TextField("Filter by app, permission or state", text: $model.query)
            .textFieldStyle(.roundedBorder).frame(maxWidth: 320)
            .accessibilityLabel("Filter permissions")
        if visible.isEmpty {
            Text(!model.rows.isEmpty ? "No entries match the filter."
                 : model.snapshot?.readableCount == 2 ? "macOS lists no app for these permissions."
                 : "The readable list has no entries for these permissions.")
                .foregroundStyle(.secondary)
        }
        ForEach(TCCService.allCases, id: \.self) { service in
            let group = visible.filter { $0.entry.service == service }
            if !group.isEmpty { card(service, group) }
        }
    }

    private func card(_ service: TCCService, _ group: [PermissionRow]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Label(service.title, systemImage: service.symbol).font(.title3.bold()).foregroundStyle(.mint)
                    Spacer()
                    Text("\(group.count) \(group.count == 1 ? "entry" : "entries")").font(.callout).foregroundStyle(.secondary)
                }
                Text(service.meaning).font(.callout).foregroundStyle(.secondary)
            }.padding(.bottom, 6)
                .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            // Not lazy: inside an outer scroll view lazy rows leave gaps, and the lists are short.
            VStack(spacing: 0) {
                ForEach(group) { row in
                    Divider()
                    line(row)
                }
            }
        }.padding(16)
            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
    }

    private func line(_ row: PermissionRow) -> some View {
        let entry = row.entry
        let subject = entry.service.title + " for " + row.name
        return HStack(spacing: 12) {
            HStack(spacing: 12) {
                Group {
                    if let icon = row.icon { Image(nsImage: icon).resizable() }
                    else { Image(systemName: "app.dashed").resizable().scaledToFit().padding(3).foregroundStyle(.secondary) }
                }.frame(width: 28, height: 28).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    if entry.service == .automation {
                        Text("Controls " + (row.targetName ?? "an app that is not named"))
                            .font(.callout).lineLimit(1).truncationMode(.middle)
                    }
                    Text((row.name == entry.client ? "App not found" : entry.client) + " · " + entry.scope.label)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }.help(entry.client)
                Spacer(minLength: 8)
                Label(entry.state.word, systemImage: entry.state.symbol)
                    .foregroundStyle(entry.state == .allowed ? Color.primary : Color.secondary)
                    .frame(width: 96, alignment: .leading)
            }.accessibilityElement(children: .combine)
            Group {
                if model.canReset(entry) {
                    Button("Reset…") { model.ask(row) }.disabled(model.resetting || model.reading)
                        .accessibilityLabel("Reset " + subject)
                } else {
                    Button("Settings…") { model.openSettings(entry.service.settingsURL) }
                        .help("This entry has no valid bundle identifier, so change it in System Settings")
                        .accessibilityLabel("Open System Settings for " + subject)
                }
            }.frame(width: 88, alignment: .trailing)
        }.padding(.vertical, 9)
    }
}

struct PermissionsPane: View {
    @StateObject private var model: PermissionsModel

    @MainActor init(model: PermissionsModel? = nil) {
        _model = StateObject(wrappedValue: model ?? PermissionsModel())
    }

    var body: some View {
        ScrollView { PermissionsSection(model: model).padding(24) }
    }
}

struct PermissionResetSheet: View {
    @ObservedObject var model: PermissionsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let row = model.pending {
                if let outcome = model.outcome { result(outcome, row) }
                else { question(row) }
            }
        }.frame(width: 440, alignment: .leading).padding(24)
    }

    @ViewBuilder private func question(_ row: PermissionRow) -> some View {
        let service = row.entry.service
        Text("Reset \(service.title) for \(row.name)?").font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
        Text(row.entry.client).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        Text("macOS forgets the \(service.title) decision for this app. \(service.nextStep) No files are deleted.")
            .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        if service == .automation, !model.targets(of: row).isEmpty {
            Text("This covers every app it controls: \(model.targets(of: row).joined(separator: ", ")).")
                .fixedSize(horizontal: false, vertical: true)
        }
        if model.isOwn(row.entry) {
            Label(service == .fullDiskAccess
                  ? "This is Folder Atlas itself. It loses Full Disk Access and can no longer read these lists until you turn it on again."
                  : "This is Folder Atlas itself. It loses this access.",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            if model.resetting { ProgressView().controlSize(.small); Text("Resetting and checking…") }
            Spacer()
            Button("Cancel") { model.dismiss() }.keyboardShortcut(.cancelAction).disabled(model.resetting)
            Button("Reset \(service.title)", role: .destructive) { Task { await model.confirm() } }.disabled(model.resetting)
                .accessibilityLabel("Reset \(service.title) for \(row.name)")
        }.padding(.top, 4)
    }

    @ViewBuilder private func result(_ outcome: ResetOutcome, _ row: PermissionRow) -> some View {
        let good = outcome == .reset
        Label(outcome.title, systemImage: good ? "checkmark.circle.fill" : "exclamationmark.triangle")
            .font(.title2.bold()).foregroundStyle(good ? Color.mint : Color.orange)
        Text("\(row.entry.service.title) for \(row.name)").font(.headline).fixedSize(horizontal: false, vertical: true)
        Text(explanation(outcome, row.entry.service)).lineSpacing(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        HStack {
            if !good {
                Button("Open System Settings") { model.openSettings(row.entry.service.settingsURL) }
            }
            Spacer()
            Button("Done") { model.dismiss() }.keyboardShortcut(.defaultAction)
        }.padding(.top, 4)
    }

    private func explanation(_ outcome: ResetOutcome, _ service: TCCService) -> String {
        switch outcome {
        case .reset: "The list no longer has this entry. " + service.nextStep
        case .stillListed: "The command ran, but macOS still lists this entry. You can change it in System Settings."
        case .couldNotCheck: "The command ran, but the list could not be read again, so the result is not confirmed."
        case .failed(let message): message
        }
    }
}
