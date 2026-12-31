import AppKit
import SwiftUI

// MARK: - Local snapshots

struct SnapshotList: Equatable, Sendable {
    /// Creation times of the Time Machine snapshots, oldest first.
    var timeMachine: [Date] = []
    /// Snapshots of another kind, such as those from a macOS update. They are not restore points.
    var other = 0

    /// Reads `tmutil listlocalsnapshots /`. Nil when the output is not a listing this code understands.
    static func parse(_ text: String) -> SnapshotList? {
        var lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // "for disk /:" on older systems, "for volume group containing disk /:" on newer ones.
        guard let header = lines.first, header.hasPrefix("Snapshots for "), header.hasSuffix(":") else { return nil }
        lines.removeFirst()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        var list = SnapshotList()
        let prefix = "com.apple.TimeMachine."
        for line in lines {
            if line.hasPrefix(prefix) {
                var stamp = line.dropFirst(prefix.count)
                if stamp.hasSuffix(".local") { stamp = stamp.dropLast(6) }
                guard stamp.count == 17, let date = formatter.date(from: String(stamp)) else { return nil }
                list.timeMachine.append(date)
            } else {
                guard line.contains("."), !line.contains(where: \.isWhitespace) else { return nil }
                list.other += 1
            }
        }
        list.timeMachine.sort()
        return list
    }

    static let listing = CommandInvocation(tool: "/usr/bin/tmutil", arguments: ["listlocalsnapshots", "/"])
}

// MARK: - Mail index

struct MailBackup: Equatable, Identifiable, Sendable {
    let folder: URL
    let version: Int
    let date: Date
    let bytes: Int64
    var id: URL { folder }
}

enum MailProblem: Error, Equatable {
    case mailRunning
    case unreadable
    case noMailData
    case noIndex
    case symbolicLink(String)
    case unexpectedItem(String)
    case olderFormat(backup: Int, current: Int)
    case notABackup
    case backupFolderFailed
    /// A move failed. `putBack` is true when every file is where it was before.
    case moveFailed(putBack: Bool)

    var message: String {
        switch self {
        case .mailRunning: "Mail is open. Quit Mail, then try again. Nothing changed."
        case .unreadable: "Folder Atlas cannot read the Mail folder. Give it Full Disk Access in System Settings."
        case .noMailData: "No Mail data found for this account."
        case .noIndex: "No mail index found. If it was just moved, open Mail to build a new one."
        case .symbolicLink(let name): "\(name) is a symbolic link, so Folder Atlas leaves it alone. Nothing changed."
        case .unexpectedItem(let name): "\(name) is not what was expected there. Nothing changed."
        case .olderFormat(let backup, let current): "This backup is from Mail format V\(backup), Mail now uses V\(current). Nothing changed."
        case .notABackup: "This backup is incomplete or no longer there. Nothing changed."
        case .backupFolderFailed: "The backup folder could not be created. Nothing changed."
        case .moveFailed(true): "A file could not be moved. The files already moved were put back."
        case .moveFailed(false): "A file could not be moved, and not every file could be put back. Keep Mail closed. "
            + "Nothing was deleted: the files are in the Mail folder or in \(MailIndex.backupFolderName) inside it."
        }
    }
}

/// Moves Mail's Envelope Index aside and back. It works on file names only and never opens a file.
struct MailIndex {
    static let names = ["Envelope Index", "Envelope Index-shm", "Envelope Index-wal"]
    /// Inside the Mail folder, so it stays on the same volume and under the same privacy protection,
    /// and outside every V folder, so Mail does not take it for its own data.
    static let backupFolderName = "FolderAtlas Index Backups"

    var mailFolder: URL
    var isMailRunning: () -> Bool
    var now: () -> Date = Date.init
    /// A rename on one volume that never replaces an existing item.
    var move: (URL, URL) throws -> Void = { from, to in
        guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static var standard: MailIndex {
        MailIndex(mailFolder: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mail", isDirectory: true),
                  isMailRunning: { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty })
    }

    var backupRoot: URL { mailFolder.appendingPathComponent(Self.backupFolderName, isDirectory: true) }

    /// The Mail format number whose index is present.
    func status() throws -> Int {
        let current = try locate()
        guard try indexFiles(in: current.data).contains(Self.names[0]) else { throw MailProblem.noIndex }
        return current.version
    }

    func backups() throws -> [MailBackup] {
        _ = try entries(mailFolder)
        guard try kind(backupRoot) != .missing else { return [] }
        try requireFolder(backupRoot)
        return try entries(backupRoot).compactMap { backup(named: $0) }.sorted {
            $0.date != $1.date ? $0.date > $1.date : $0.folder.lastPathComponent > $1.folder.lastPathComponent
        }
    }

    func rebuild() throws {
        guard !isMailRunning() else { throw MailProblem.mailRunning }
        let current = try locate()
        let files = try indexFiles(in: current.data)
        guard files.contains(Self.names[0]) else { throw MailProblem.noIndex }
        let folder = try makeBackupFolder(current.version)
        // Mail may have been opened since the first check.
        guard !isMailRunning() else {
            rmdir(folder.path)
            throw MailProblem.mailRunning
        }
        do { try transfer(files, from: current.data, to: folder) }
        catch {
            rmdir(folder.path)
            throw error
        }
    }

    /// The index in use now goes into its own backup first. Returns true when there was one.
    @discardableResult func restore(_ backup: MailBackup) throws -> Bool {
        guard !isMailRunning() else { throw MailProblem.mailRunning }
        let current = try locate()
        try requireFolder(backupRoot)
        guard backup.folder.deletingLastPathComponent().standardizedFileURL.path == backupRoot.standardizedFileURL.path,
              let found = self.backup(named: backup.folder.lastPathComponent) else { throw MailProblem.notABackup }
        guard found.version == current.version else {
            throw MailProblem.olderFormat(backup: found.version, current: current.version)
        }
        let incoming = try indexFiles(in: found.folder)
        let outgoing = try indexFiles(in: current.data)
        let aside = outgoing.isEmpty ? nil : try makeBackupFolder(current.version)
        guard !isMailRunning() else {
            if let aside { rmdir(aside.path) }
            throw MailProblem.mailRunning
        }
        if let aside {
            do { try transfer(outgoing, from: current.data, to: aside) }
            catch {
                rmdir(aside.path)
                throw error
            }
        }
        do { try transfer(incoming, from: found.folder, to: current.data) }
        catch {
            var putBack = error as? MailProblem == .moveFailed(putBack: true)
            if let aside {
                do { try transfer(outgoing, from: aside, to: current.data) }
                catch { putBack = false }
                rmdir(aside.path)
            }
            throw MailProblem.moveFailed(putBack: putBack)
        }
        rmdir(found.folder.path) // Only succeeds when nothing is left in it.
        return aside != nil
    }

    // MARK: Files

    private enum Kind { case missing, link, folder, file, other }

    private func kind(_ url: URL) throws -> Kind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return .missing }
            throw MailProblem.unreadable
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return .link
        case S_IFDIR: return .folder
        case S_IFREG: return .file
        default: return .other
        }
    }

    private func requireFolder(_ url: URL) throws {
        switch try kind(url) {
        case .folder: return
        case .link: throw MailProblem.symbolicLink(url.lastPathComponent)
        case .missing: throw MailProblem.noMailData
        case .file, .other: throw MailProblem.unexpectedItem(url.lastPathComponent)
        }
    }

    private func entries(_ url: URL) throws -> [String] {
        try requireFolder(url)
        do { return try FileManager.default.contentsOfDirectory(atPath: url.path) }
        catch { throw MailProblem.unreadable }
    }

    private func locate() throws -> (data: URL, version: Int) {
        let versions = try entries(mailFolder).compactMap { name -> (String, Int)? in
            guard name.hasPrefix("V"), name.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(name.dropFirst()) else { return nil }
            return (name, number)
        }.sorted { $0.1 > $1.1 }
        for (name, number) in versions {
            let version = mailFolder.appendingPathComponent(name, isDirectory: true)
            try requireFolder(version)
            let data = version.appendingPathComponent("MailData", isDirectory: true)
            if try kind(data) == .missing { continue }
            _ = try entries(data)
            return (data, number)
        }
        throw MailProblem.noMailData
    }

    private func indexFiles(in folder: URL) throws -> [String] {
        try Self.names.filter { name in
            switch try kind(folder.appendingPathComponent(name)) {
            case .missing: return false
            case .file: return true
            case .link: throw MailProblem.symbolicLink(name)
            case .folder, .other: throw MailProblem.unexpectedItem(name)
            }
        }
    }

    private static func stamp() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter
    }

    /// "V10 2026-01-31 14.05.09", with a counter when that name was taken.
    private func backup(named name: String) -> MailBackup? {
        let parts = name.split(separator: " ")
        guard parts.count == 3 || parts.count == 4, parts[0].hasPrefix("V"), let version = Int(parts[0].dropFirst()),
              let date = Self.stamp().date(from: parts[1] + " " + parts[2]) else { return nil }
        let folder = backupRoot.appendingPathComponent(name, isDirectory: true)
        guard (try? kind(folder)) == .folder,
              let files = try? indexFiles(in: folder), files.contains(Self.names[0]) else { return nil }
        let bytes = files.reduce(Int64.zero) { total, file in
            var info = stat()
            return lstat(folder.appendingPathComponent(file).path, &info) == 0 ? total + Int64(info.st_size) : total
        }
        return MailBackup(folder: folder, version: version, date: date, bytes: bytes)
    }

    private func makeBackupFolder(_ version: Int) throws -> URL {
        if mkdir(backupRoot.path, 0o700) != 0 && errno != EEXIST { throw MailProblem.backupFolderFailed }
        try requireFolder(backupRoot)
        let base = "V\(version) " + Self.stamp().string(from: now())
        for number in 1...99 {
            let folder = backupRoot.appendingPathComponent(number == 1 ? base : "\(base) \(number)", isDirectory: true)
            if mkdir(folder.path, 0o700) == 0 { return folder }
            if errno != EEXIST { break }
        }
        throw MailProblem.backupFolderFailed
    }

    /// All of the files or none of them.
    private func transfer(_ files: [String], from source: URL, to destination: URL) throws {
        var done: [String] = []
        for name in files {
            do {
                try move(source.appendingPathComponent(name), destination.appendingPathComponent(name))
                done.append(name)
            } catch {
                var putBack = true
                for moved in done.reversed() {
                    do { try move(destination.appendingPathComponent(moved), source.appendingPathComponent(moved)) }
                    catch { putBack = false }
                }
                throw MailProblem.moveFailed(putBack: putBack)
            }
        }
    }
}

// MARK: - Model

enum MaintenanceCard: Hashable { case dns, spotlight, snapshots, mail }

enum MaintenanceAction: Equatable {
    case dns, spotlight, snapshots, mailRebuild
    case mailRestore(MailBackup)

    var card: MaintenanceCard {
        switch self {
        case .dns: .dns
        case .spotlight: .spotlight
        case .snapshots: .snapshots
        case .mailRebuild, .mailRestore: .mail
        }
    }
}

struct MaintenanceResult: Equatable {
    enum Kind { case success, unchanged, failure }
    let kind: Kind
    let text: String
}

enum SnapshotState: Equatable {
    case reading, unavailable
    case listed(SnapshotList)
}

enum MailState: Equatable {
    case reading, ready
    case problem(MailProblem)
}

@MainActor final class MaintenanceModel: ObservableObject {
    /// Shared, so a running action is still shown, and still blocks the others, after leaving the page.
    static let shared = MaintenanceModel()

    typealias Runner = (CommandInvocation) async -> CommandResult
    typealias PrivilegedRunner = (PrivilegedCommand) async -> CommandResult

    @Published var pending: MaintenanceAction?
    @Published var running: MaintenanceAction?
    @Published var results: [MaintenanceCard: MaintenanceResult] = [:]
    @Published var snapshots = SnapshotState.reading
    @Published var mail = MailState.reading
    @Published var backups: [MailBackup] = []

    private let run: Runner
    private let privileged: PrivilegedRunner
    private let index: MailIndex
    private var reading = 0

    init(run: @escaping Runner = { await SystemCommand.run($0, timeout: .seconds(30)) },
         privileged: @escaping PrivilegedRunner = { await SystemCommand.run($0) },
         index: MailIndex = .standard) {
        self.run = run
        self.privileged = privileged
        self.index = index
    }

    func ask(_ action: MaintenanceAction) {
        guard running == nil else { return }
        results[action.card] = nil
        pending = action
    }

    func dismiss() { pending = nil }

    func refresh() async {
        guard running == nil else { return }
        readMail()
        await readSnapshots()
    }

    func confirm() async {
        guard running == nil, let action = pending else { return }
        pending = nil
        running = action
        results[action.card] = await perform(action)
        running = nil
    }

    private func perform(_ action: MaintenanceAction) async -> MaintenanceResult {
        switch action {
        case .dns:
            let result = await privileged(.flushDNS)
            return Self.problem(result) ?? MaintenanceResult(kind: .success, text: "DNS cache flushed.")
        case .spotlight:
            let result = await privileged(.rebuildSpotlightIndex)
            if let problem = Self.problem(result) { return problem }
            // mdutil can exit 0 and still say that it did not do it.
            if case .exited(_, let output) = result {
                let text = output.text + output.errorText
                if text.contains("Indexing disabled") {
                    return MaintenanceResult(kind: .unchanged, text: "Spotlight indexing is turned off for this disk, so no index is being built.")
                }
                if text.contains("Error:") {
                    return MaintenanceResult(kind: .failure, text: "Failed. Spotlight reported an error.")
                }
            }
            return MaintenanceResult(kind: .success, text: "Rebuild started. Search stays incomplete until it finishes.")
        case .snapshots:
            return await thin()
        case .mailRebuild:
            defer { readMail() }
            do {
                try index.rebuild()
                return MaintenanceResult(kind: .success, text: "Index moved to a backup. Open Mail and it builds a new one.")
            } catch { return Self.mailFailure(error) }
        case .mailRestore(let backup):
            defer { readMail() }
            do {
                let kept = try index.restore(backup)
                return MaintenanceResult(kind: .success, text: kept
                    ? "Backup restored. The index that was in use is now a backup of its own."
                    : "Backup restored.")
            } catch { return Self.mailFailure(error) }
        }
    }

    private func thin() async -> MaintenanceResult {
        await readSnapshots()
        guard case .listed(let before) = snapshots else {
            return MaintenanceResult(kind: .failure, text: "The snapshot list is not available. Nothing changed.")
        }
        let count = before.timeMachine.count
        guard count > 0 else { return MaintenanceResult(kind: .unchanged, text: "Nothing to thin.") }
        let result = await privileged(.thinSnapshots)
        if result == .passwordCancelled { return Self.problem(result)! }
        await readSnapshots()
        let after: Int? = if case .listed(let list) = snapshots { list.timeMachine.count } else { nil }
        let counts = "Before: \(count). After: \(after.map(String.init) ?? "Not available")."
        if let problem = Self.problem(result) { return MaintenanceResult(kind: .failure, text: problem.text + " " + counts) }
        guard let after else { return MaintenanceResult(kind: .unchanged, text: "The command finished. " + counts) }
        return after < count ? MaintenanceResult(kind: .success, text: "Snapshots thinned. " + counts)
            : MaintenanceResult(kind: .unchanged, text: "macOS kept the snapshots. " + counts)
    }

    private func readSnapshots() async {
        reading += 1
        let mine = reading
        var state = SnapshotState.unavailable
        if case .exited(0, let output) = await run(SnapshotList.listing), !output.truncated,
           let list = SnapshotList.parse(output.text) {
            state = .listed(list)
        }
        // A newer read wins.
        if mine == reading { snapshots = state }
    }

    private func readMail() {
        do {
            _ = try index.status()
            mail = .ready
        } catch { mail = .problem(error as? MailProblem ?? .unreadable) }
        do { backups = try index.backups() }
        catch {
            // An unreadable backup list is a problem to show, not an empty list.
            backups = []
            if mail == .ready { mail = .problem(error as? MailProblem ?? .unreadable) }
        }
    }

    /// Nil when the command succeeded.
    private static func problem(_ result: CommandResult) -> MaintenanceResult? {
        switch result {
        case .exited(0, _): return nil
        case .exited(let status, let output):
            let detail = output.errorText.split(whereSeparator: \.isNewline).first.map { ": " + $0.prefix(160) } ?? ""
            return MaintenanceResult(kind: .failure, text: "Failed (exit code \(status))\(detail)")
        case .passwordCancelled: return MaintenanceResult(kind: .unchanged, text: "Cancelled, nothing changed.")
        case .couldNotLaunch: return MaintenanceResult(kind: .failure, text: "Failed. The command could not be started.")
        case .timedOut, .cancelled: return MaintenanceResult(kind: .failure, text: "Stopped before it finished.")
        }
    }

    private static func mailFailure(_ error: Error) -> MaintenanceResult {
        MaintenanceResult(kind: .failure, text: (error as? MailProblem ?? .unreadable).message)
    }
}

// MARK: - View

struct MaintenanceSection: View {
    @ObservedObject private var model: MaintenanceModel

    init(model: MaintenanceModel? = nil) { self.model = model ?? .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            card(.dns, "DNS cache", "network",
                 "Makes your Mac look up website addresses again. The first visit to each site may be a little slower.") {
                actionButton("Flush DNS cache", .dns)
            }
            card(.spotlight, "Spotlight index", "magnifyingglass",
                 "Builds the search index of your startup disk again. Search is incomplete and your Mac works harder until it is done.") {
                actionButton("Rebuild Spotlight index", .spotlight)
            }
            card(.snapshots, "Local snapshots", "clock.arrow.circlepath",
                 "Restore points that Time Machine keeps on this disk. Thinning removes them to free space.") {
                snapshotContent
            }
            card(.mail, "Mail index", "envelope",
                 "Moves Mail's message index to a backup so that Mail builds a new one at its next start. This can take a long time.") {
                mailContent
            }
        }
        .task { await model.refresh() }
    }

    @ViewBuilder private var snapshotContent: some View {
        switch model.snapshots {
        case .reading: Text("Reading the list…").foregroundStyle(.secondary)
        case .unavailable: Text("Snapshot list: Not available").foregroundStyle(.secondary)
        case .listed(let list):
            let count = list.timeMachine.count
            if count == 0 {
                Text("Nothing to thin").fontWeight(.medium)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.snapshotCount(count)).fontWeight(.medium)
                    ForEach(Array(list.timeMachine.suffix(5).reversed().enumerated()), id: \.offset) { _, date in
                        Text(date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                    }
                    if count > 5 { Text("and \(count - 5) older").foregroundStyle(.secondary) }
                }.accessibilityElement(children: .combine)
            }
            if list.other > 0 {
                Text(list.other == 1 ? "1 other snapshot, for example from a macOS update, is not counted."
                     : "\(list.other) other snapshots, for example from macOS updates, are not counted.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if count > 0 { actionButton(count == 1 ? "Thin 1 snapshot" : "Thin \(count) snapshots", .snapshots) }
        }
    }

    @ViewBuilder private var mailContent: some View {
        switch model.mail {
        case .reading: Text("Checking…").foregroundStyle(.secondary)
        case .ready: actionButton("Rebuild Mail index", .mailRebuild)
        case .problem(let problem):
            Text(problem.message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if problem == .unreadable {
                Link("Open Full Disk Access",
                     destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
            }
        }
        if !model.backups.isEmpty {
            Divider()
            Text("Index backups").fontWeight(.medium).accessibilityAddTraits(.isHeader)
            ForEach(model.backups) { backup in
                let date = backup.date.formatted(date: .abbreviated, time: .standard)
                HStack {
                    Text(date)
                    Text(ByteCountFormatter.string(fromByteCount: backup.bytes, countStyle: .file)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Restore…") { model.ask(.mailRestore(backup)) }.disabled(model.running != nil)
                        .accessibilityLabel("Restore mail index backup from \(date)")
                }
            }
        }
    }

    private static func snapshotCount(_ count: Int) -> String {
        count == 1 ? "1 Time Machine snapshot" : "\(count) Time Machine snapshots"
    }

    private func actionButton(_ title: String, _ action: MaintenanceAction) -> some View {
        Button(title + "…") { model.ask(action) }
            .disabled(model.running != nil || model.pending?.card == action.card)
            .accessibilityLabel(title)
    }

    private func confirmation(_ action: MaintenanceAction) -> (question: String, detail: String, button: String) {
        switch action {
        case .dns:
            return ("Flush the DNS cache?", "macOS asks for an administrator password.", "Flush DNS cache")
        case .spotlight:
            return ("Rebuild the Spotlight index?",
                    "Search is incomplete and your Mac works harder until the index is done, which can take hours. "
                    + "macOS asks for an administrator password.", "Rebuild index")
        case .snapshots:
            var count = 0
            if case .listed(let list) = model.snapshots { count = list.timeMachine.count }
            return ("Remove local restore points?",
                    "You can no longer go back to these times from this disk. Backups on a Time Machine drive stay. "
                    + "macOS asks for an administrator password.",
                    count == 1 ? "Remove 1 restore point" : "Remove \(count) restore points")
        case .mailRebuild:
            return ("Move the Mail index to a backup?",
                    "Quit Mail first. Mail builds a new index at its next start, which can take a long time. "
                    + "The old index is kept.", "Move index to backup")
        case .mailRestore(let backup):
            return ("Restore the backup from \(backup.date.formatted(date: .abbreviated, time: .standard))?",
                    "Quit Mail first. The index in use now is kept as a new backup.", "Restore backup")
        }
    }

    private func card(_ id: MaintenanceCard, _ title: String, _ symbol: String, _ explanation: String,
                      @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol).font(.headline).accessibilityAddTraits(.isHeader)
            Text(explanation).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 480, alignment: .leading)
            content()
            if let action = model.pending, action.card == id {
                let text = confirmation(action)
                VStack(alignment: .leading, spacing: 8) {
                    Text(text.question).fontWeight(.semibold)
                    Text(text.detail).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 480, alignment: .leading)
                    HStack {
                        Button("Cancel", role: .cancel) { model.dismiss() }
                        Button(text.button) { Task { await model.confirm() } }.buttonStyle(.borderedProminent).tint(.teal)
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityElement(children: .contain).accessibilityLabel("Confirm: \(title)")
            }
            if let action = model.running, action.card == id {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(action == .dns || action == .spotlight || action == .snapshots
                         ? "Working. If macOS asks for a password, this waits for you."
                         : "Moving files…")
                        .fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
            }
            if let result = model.results[id] {
                Label {
                    Text(result.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Group {
                        if result.kind == .success { Image(systemName: "checkmark.circle.fill").atlasCelebrate() }
                        else { Image(systemName: result.kind == .failure ? "exclamationmark.triangle.fill" : "info.circle") }
                    }
                        .foregroundStyle(result.kind == .success ? Color.mint : result.kind == .failure ? .orange : .secondary)
                        .accessibilityLabel(result.kind == .success ? "Done" : result.kind == .failure ? "Problem" : "Note")
                }
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .atlasPanel()
    }
}
