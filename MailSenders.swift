import Darwin
import Foundation
import SQLite3

// Lists who sent the mail that Apple Mail keeps on this Mac.
// Only header blocks are read. Subjects and recipients are never decoded, bodies are never kept.

// MARK: - Public model

/// The kind of mailbox, judged by the folder names. Anything unknown is ordinary.
enum MailboxClass: String, CaseIterable, Sendable {
    case ordinary, archive, junk, trash, sent, drafts, outbox

    /// The person's own mail. Its authors are not listed as senders.
    var isOwn: Bool { self == .sent || self == .drafts || self == .outbox }
}

/// What the message header says about a DKIM signature. None of this is a verification.
struct MailDKIM: Equatable, Sendable {
    /// Some DKIM-Signature lists both unsubscribe headers in its h= tag.
    var signatureCoversUnsubscribe = false
    /// The topmost Authentication-Results header reports dkim=pass for the domain of such a signature.
    /// That header is trustworthy only if the receiving server wrote it, which cannot be told here.
    var serverReportedPass = false
}

struct MailtoTarget: Equatable, Sendable {
    var address: String
    var subject: String
    var body: String
}

enum MailUnsubscribe: Equatable, Sendable {
    /// RFC 8058: an https address and the One-Click header.
    case oneClick(URL)
    case web(URL)
    case mail(MailtoTarget)
    case none
}

struct MailUnsubscribeFacts: Equatable, Sendable {
    var offer: MailUnsubscribe
    var dkim: MailDKIM
}

/// One file in one mailbox. The same mail can exist several times, see `MailSender.messages`.
struct MailMessage: Equatable, Sendable {
    /// Folder name of the account.
    var account: String
    /// Mailbox folder names from the account downwards, without ".mbox".
    var mailbox: [String]
    /// The number in the file name.
    var number: Int
    var messageID: String?
    /// Size of the local file. Attachments that Mail stores separately are not included.
    var bytes: Int64
    var date: Date
    /// The Date header was missing or implausible, so `date` is the file date.
    var dateFromFile: Bool
    var box: MailboxClass
    var unsubscribe: MailUnsubscribeFacts?
}

struct MailSender: Identifiable, Equatable, Sendable {
    /// Lower-cased.
    var address: String
    /// Untrusted text, cleaned and shortened. Empty when the sender gives none.
    var name: String
    /// Distinct mails: copies with the same Message-ID count once.
    var messageCount: Int
    /// Each distinct mail counted once.
    var totalSize: Int64
    var newestDate: Date
    /// Distinct mails per mailbox class. One mail can count in several classes.
    var counts: [MailboxClass: Int]
    var onlyInJunk: Bool
    /// Never offered from a mail that is in junk or trash, so never for a junk-only sender.
    var unsubscribe: MailUnsubscribe
    /// Header facts of the mail that `unsubscribe` comes from.
    var unsubscribeDKIM: MailDKIM?
    /// Every location of every mail, newest first, including all copies.
    var messages: [MailMessage]

    var id: String { address }
}

enum MailAccess: Equatable, Sendable {
    case readable
    /// The Mail folder exists and macOS refuses to open it. Full Disk Access is missing.
    case noAccess
    /// There is no Apple Mail data on this account.
    case noMail
}

enum MailSkip: String, CaseIterable, Sendable {
    case notRegularFile, unreadable, notDownloaded, malformed, headerIncomplete, headerTooLong, noSender
    /// Sent mail, drafts, outbox, and copies of them elsewhere.
    case ownMail
    /// The file is still here, but Mail's own index has no such mail any more. Mail could not move it.
    case notListed
}

struct MailScan: Equatable, Sendable {
    var access = MailAccess.readable
    var senders: [MailSender] = []
    /// Files that ended up in `senders`. With `skipped` this adds up to every message file found.
    var filesRead = 0
    var skipped: [MailSkip: Int] = [:]
    /// Folders that could not be opened or are links. Their mail is missing.
    var foldersSkipped = 0
    /// Account folder name to the name Mail shows. An account without a known name is missing.
    var accounts: [String: String] = [:]

    static let coverageNote = "Only mail that Apple Mail has downloaded to this Mac is listed."
}

struct MailScanProgress: Equatable, Sendable {
    var done: Int
    var total: Int
}

// MARK: - Scan

enum MailSenders {
    static let headerLimit = 256 * 1024

#if HEALTH_TEST
    /// Test builds never reach real mail.
    static let liveRoot = URL(fileURLWithPath: "/nonexistent/Mail")
    static let liveAccounts = URL(fileURLWithPath: "/nonexistent/Accounts")
#else
    static let liveAccounts = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Accounts/Accounts4.sqlite")
    static let liveRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mail")
#endif

    /// Runs once, off the main thread, and stops when the calling task is cancelled.
    static func scan(root: URL = liveRoot, accounts: URL = liveAccounts,
                     progress: @escaping @Sendable (MailScanProgress) -> Void = { _ in }) async throws -> MailScan {
        let task = Task.detached(priority: .utility) { try await run(root: root, accounts: accounts, progress: progress) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private struct Folder: Sendable {
        var path: String
        var account: String
        var mailbox: [String]
        var box: MailboxClass
        var files: [String]
    }

    private struct Record: Sendable {
        var address: String
        var name: String
        var message: MailMessage
    }

    private struct Batch: Sendable {
        var records: [Record] = []
        var skipped: [MailSkip: Int] = [:]
        var ownAddresses: Set<String> = []
        var ownIDs: Set<String> = []
        var count = 0
    }

    private static func run(root: URL, accounts: URL, progress: @escaping @Sendable (MailScanProgress) -> Void) async throws -> MailScan {
        var result = MailScan()
        var folders: [Folder] = []
        let version = try walk(root: root, result: &result, folders: &folders)

        var pieces: [Folder] = []
        for folder in folders {
            for start in stride(from: 0, to: folder.files.count, by: 200) {
                var piece = folder
                piece.files = Array(folder.files[start..<min(start + 200, folder.files.count)])
                pieces.append(piece)
            }
        }
        let total = pieces.reduce(0) { $0 + $1.files.count }
        let width = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))

        var all = Batch()
        try await withThrowingTaskGroup(of: Batch.self) { group in
            var next = 0
            func add() {
                guard next < pieces.count else { return }
                let piece = pieces[next]
                next += 1
                group.addTask(priority: .utility) { try read(piece) }
            }
            for _ in 0..<width { add() }
            while let batch = try await group.next() {
                all.records += batch.records
                all.skipped.merge(batch.skipped, uniquingKeysWith: +)
                all.ownAddresses.formUnion(batch.ownAddresses)
                all.ownIDs.formUnion(batch.ownIDs)
                all.count += batch.count
                progress(MailScanProgress(done: all.count, total: total))
                try Task.checkCancellation()
                add()
            }
        }
        try Task.checkCancellation()

        // Read after the files, so mail that arrived meanwhile is in it.
        var listed = version.flatMap { MailListing.numbers(URL(fileURLWithPath: $0 + "/MailData/Envelope Index")) }
        // An index that knows hardly any of the files is one this version does not understand. Then every file counts.
        let known = all.records.count { listed?[$0.message.account]?.contains($0.message.number) == true }
        if known * 2 < all.records.count { listed = nil }
        result.accounts = MailListing.accountNames(accounts, for: Set(all.records.map(\.message.account)))

        result.skipped = all.skipped
        var grouped: [String: [Record]] = [:]
        for record in all.records {
            // All Mail style folders hold the person's own mail as well.
            if all.ownAddresses.contains(record.address) || record.message.messageID.map(all.ownIDs.contains) == true {
                result.skipped[.ownMail, default: 0] += 1
            } else if let listed, listed[record.message.account]?.contains(record.message.number) != true {
                result.skipped[.notListed, default: 0] += 1
            } else {
                grouped[record.address, default: []].append(record)
                result.filesRead += 1
            }
        }
        result.senders = grouped.map { summary(address: $0.key, records: $0.value) }
            .sorted { $0.messageCount != $1.messageCount ? $0.messageCount > $1.messageCount : $0.address < $1.address }
        return result
    }

    private static func summary(address: String, records: [Record]) -> MailSender {
        let records = records.sorted {
            if $0.message.date != $1.message.date { return $0.message.date > $1.message.date }
            return ($0.message.mailbox.joined(separator: "/"), $0.message.number)
                < ($1.message.mailbox.joined(separator: "/"), $1.message.number)
        }
        func key(_ message: MailMessage) -> String {
            message.messageID ?? "\(message.account)/\(message.mailbox.joined(separator: "/"))/\(message.number)"
        }
        var sizes: [String: Int64] = [:]
        var classes: [MailboxClass: Set<String>] = [:]
        var rejected: Set<String> = []
        for record in records {
            let message = record.message, id = key(message)
            sizes[id] = max(sizes[id] ?? 0, message.bytes)
            classes[message.box, default: []].insert(id)
            // One junk or trash copy disqualifies every copy of that mail.
            if message.box == .junk || message.box == .trash { rejected.insert(id) }
        }
        let accepted = records.filter { !rejected.contains(key($0.message)) }
        let source = accepted.first { $0.message.unsubscribe != nil }?.message.unsubscribe
        // Names from junk can be forged, so they are the last resort.
        let name = accepted.first { !$0.name.isEmpty }?.name ?? records.first { !$0.name.isEmpty }?.name ?? ""
        return MailSender(address: address, name: name, messageCount: sizes.count,
                          totalSize: sizes.values.reduce(0, +), newestDate: records[0].message.date,
                          counts: classes.mapValues(\.count),
                          onlyInJunk: records.allSatisfy { $0.message.box == .junk },
                          unsubscribe: source?.offer ?? .none, unsubscribeDKIM: source?.dkim,
                          messages: records.map(\.message))
    }

    // MARK: Folders

    /// Returns the path of the Mail version folder that was read.
    private static func walk(root: URL, result: inout MailScan, folders: inout [Folder]) throws -> String? {
        // Links above the Mail folder are the system's or the user's own, links below it are never followed.
        guard let resolved = realpath(root.path, nil) else {
            result.access = errno == EPERM || errno == EACCES ? .noAccess : .noMail
            return nil
        }
        let base = String(cString: resolved)
        free(resolved)
        let top = open(base, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard top >= 0 else {
            result.access = errno == ENOENT || errno == ENOTDIR ? .noMail : .noAccess
            return nil
        }
        defer { close(top) }
        guard let versions = entries(top) else { result.access = .noAccess; return nil }
        let version = versions.compactMap { entry -> (Int, String)? in
            guard entry.kind == S_IFDIR, entry.name.hasPrefix("V"), let number = Int(entry.name.dropFirst()) else { return nil }
            return (number, entry.name)
        }.max { $0.0 < $1.0 }
        guard let version else { result.access = .noMail; return nil }
        let current = openat(top, version.1, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { result.access = .noAccess; return nil }
        defer { close(current) }
        guard let accounts = entries(current) else { result.access = .noAccess; return nil }

        var skipped = 0
        func child(_ parent: Int32, _ name: String, _ body: (Int32) throws -> Void) rethrows {
            let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else {
                if errno != ENOENT { skipped += 1 }
                return
            }
            defer { close(descriptor) }
            try body(descriptor)
        }
        func list(_ descriptor: Int32) -> [(name: String, kind: mode_t)] {
            guard let found = entries(descriptor) else { skipped += 1; return [] }
            skipped += found.count { $0.kind == S_IFLNK && !$0.name.hasSuffix(".emlx") }
            return found
        }
        func data(_ descriptor: Int32, path: String, account: String, mailbox: [String], depth: Int) throws {
            try Task.checkCancellation()
            for entry in list(descriptor) where entry.kind == S_IFDIR {
                if entry.name == "Messages" {
                    child(descriptor, entry.name) { messages in
                        // Links and other things with a message name are kept, so they are counted as skipped.
                        let files = list(messages).map(\.name).filter { number(of: $0) != nil }
                        if !files.isEmpty {
                            folders.append(Folder(path: path + "/Messages", account: account, mailbox: mailbox,
                                                  box: classify(mailbox), files: files.sorted()))
                        }
                    }
                } else if depth < 12, entry.name.count == 1, entry.name.first?.isNumber == true {
                    try child(descriptor, entry.name) {
                        try data($0, path: path + "/" + entry.name, account: account, mailbox: mailbox, depth: depth + 1)
                    }
                }
            }
        }
        func box(_ descriptor: Int32, path: String, account: String, mailbox: [String]) throws {
            try Task.checkCancellation()
            for entry in list(descriptor) where entry.kind == S_IFDIR {
                let sub = path + "/" + entry.name
                try child(descriptor, entry.name) { inner in
                    if entry.name.hasSuffix(".mbox") {
                        if mailbox.count < 24 {
                            try box(inner, path: sub, account: account, mailbox: mailbox + [String(entry.name.dropLast(5))])
                        }
                    } else if !mailbox.isEmpty, list(inner).contains(where: { $0.name == "Data" && $0.kind != S_IFREG }) {
                        try child(inner, "Data") {
                            try data($0, path: sub + "/Data", account: account, mailbox: mailbox, depth: 0)
                        }
                    }
                }
            }
        }
        for entry in accounts where UUID(uuidString: entry.name) != nil {
            if entry.kind == S_IFLNK { skipped += 1 }
            guard entry.kind == S_IFDIR else { continue }
            try child(current, entry.name) {
                try box($0, path: "\(base)/\(version.1)/\(entry.name)", account: entry.name, mailbox: [])
            }
        }
        result.foldersSkipped = skipped
        return "\(base)/\(version.1)"
    }

    private static func entries(_ descriptor: Int32) -> [(name: String, kind: mode_t)]? {
        let copy = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { return nil }
        guard let directory = fdopendir(copy) else { close(copy); return nil }
        defer { closedir(directory) }
        var found: [(String, mode_t)] = []
        while let pointer = readdir(directory) {
            let name = withUnsafeBytes(of: pointer.pointee.d_name) {
                String(validating: $0.prefix(Int(pointer.pointee.d_namlen)), as: UTF8.self)
            }
            guard let name, name != ".", name != ".." else { continue }
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            found.append((name, info.st_mode & S_IFMT))
        }
        return found
    }

    /// "12.emlx" and "12.partial.emlx".
    private static func number(of file: String) -> Int? {
        guard file.hasSuffix(".emlx") else { return nil }
        var stem = file.dropLast(5)
        if stem.hasSuffix(".partial") { stem = stem.dropLast(8) }
        guard !stem.isEmpty, stem.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(stem)
    }

    static func classify(_ mailbox: [String]) -> MailboxClass {
        let names = Set(mailbox.map { $0.precomposedStringWithCanonicalMapping.lowercased() })
        return boxNames.first { !names.isDisjoint(with: $0.1) }?.0 ?? .ordinary
    }

    /// English, German and Gmail names, then the usual French, Spanish, Italian and Dutch ones. First match wins.
    private static let boxNames: [(MailboxClass, Set<String>)] = [
        (.junk, ["junk", "spam", "junk e-mail", "junk email", "junk-e-mail", "bulk mail", "werbung", "spamverdacht",
                 "unerwünscht", "unerwünschte werbung", "indésirables", "courrier indésirable", "correo no deseado",
                 "posta indesiderata", "ongewenste e-mail"]),
        (.trash, ["trash", "deleted messages", "deleted items", "deleted", "bin", "papierkorb", "gelöschte objekte",
                  "gelöschte elemente", "gelöschte nachrichten", "corbeille", "papelera", "cestino", "prullenmand",
                  "elementos eliminados"]),
        (.drafts, ["drafts", "draft", "entwürfe", "brouillons", "borradores", "bozze", "concepten"]),
        (.outbox, ["outbox", "postausgang", "send later", "boîte d’envoi", "boîte d'envoi"]),
        (.sent, ["sent", "sent messages", "sent items", "sent mail", "gesendet", "gesendete objekte",
                 "gesendete elemente", "gesendete nachrichten", "envoyés", "messages envoyés", "éléments envoyés",
                 "enviados", "elementos enviados", "posta inviata", "verzonden", "verzonden items"]),
        (.archive, ["archive", "archives", "all mail", "alle nachrichten", "archiv", "archivo", "archivio", "archief"]),
    ]

    // MARK: Files

    private static func read(_ folder: Folder) throws -> Batch {
        var batch = Batch()
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else {
            batch.skipped[.unreadable] = folder.files.count
            batch.count = folder.files.count
            return batch
        }
        defer { close(directory) }
        var reader = HeaderReader()
        defer { reader.release() }
        var seen: Set<Int> = []
        // Sorted order puts "N.emlx" before "N.partial.emlx", so the complete file wins.
        for file in folder.files {
            try Task.checkCancellation()
            batch.count += 1
            guard let number = number(of: file), seen.insert(number).inserted else {
                batch.skipped[.malformed, default: 0] += 1
                continue
            }
            var info = stat()
            guard fstatat(directory, file, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                batch.skipped[.unreadable, default: 0] += 1
                continue
            }
            guard info.st_mode & S_IFMT == S_IFREG else { batch.skipped[.notRegularFile, default: 0] += 1; continue }
            // Opening a file that is only a placeholder would start a download.
            guard info.st_flags & UInt32(SF_DATALESS) == 0 else { batch.skipped[.notDownloaded, default: 0] += 1; continue }
            let descriptor = openat(directory, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { batch.skipped[.unreadable, default: 0] += 1; continue }
            defer { close(descriptor) }
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                batch.skipped[.notRegularFile, default: 0] += 1
                continue
            }
            let header: [UInt8]
            switch reader.header(of: descriptor) {
            case .failure(let reason):
                batch.skipped[reason.skip, default: 0] += 1
                continue
            case .success(let bytes):
                header = bytes
            }
            let fields = MailHeader(header)
            let id = fields.messageID
            let sender = fields.from
            if folder.box.isOwn {
                // A redirected mail keeps the original author, who is not the person.
                if let sender, !fields.redirected { batch.ownAddresses.insert(sender.address) }
                if let id, !fields.redirected { batch.ownIDs.insert(id) }
                batch.skipped[.ownMail, default: 0] += 1
                continue
            }
            guard let sender else { batch.skipped[.noSender, default: 0] += 1; continue }
            let fileDate = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            // A date well after the file was written is forged or broken and would count as newest.
            let written = fields.date.flatMap { $0 <= fileDate.addingTimeInterval(2 * 86_400) ? $0 : nil }
            batch.records.append(Record(address: sender.address, name: sender.name, message: MailMessage(
                account: folder.account, mailbox: folder.mailbox, number: number, messageID: id,
                bytes: Int64(info.st_size), date: written ?? fileDate, dateFromFile: written == nil,
                box: folder.box, unsubscribe: fields.unsubscribe)))
        }
        return batch
    }

    /// The header block of one .emlx file. Exposed so the tests can see exactly what is kept.
    static func headerBlock(of url: URL) -> [UInt8]? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var reader = HeaderReader()
        defer { reader.release() }
        return try? reader.header(of: descriptor).get()
    }
}

// MARK: - Mail's own index and account names

/// Two read-only looks at databases of macOS. Anything unexpected gives nil or nothing, never an error.
enum MailListing {
    /// The numbers of all mails Mail lists, by account folder. Nil when the index cannot be read as expected.
    static func numbers(_ file: URL) -> [String: Set<Int>]? {
        var found: [String: Set<Int>] = [:]
        let whole = rows(file, "SELECT m.ROWID, b.url FROM messages m JOIN mailboxes b ON b.ROWID = m.mailbox", []) { row in
            // "imap://<account folder>/<mailbox>"
            guard let url = text(row, 1), let start = url.range(of: "://") else { return }
            let account = String(url[start.upperBound...].prefix { $0 != "/" })
            found[account, default: []].insert(Int(sqlite3_column_int64(row, 0)))
        }
        return whole && !found.isEmpty ? found : nil
    }

    /// The name Mail shows. Some accounts keep it in the entry they belong to. Equal names get the user name added.
    static func accountNames(_ file: URL, for folders: Set<String>) -> [String: String] {
        var names: [String: (name: String, user: String?)] = [:]
        for folder in folders {
            _ = rows(file, """
                SELECT a.ZACCOUNTDESCRIPTION, a.ZUSERNAME, p.ZACCOUNTDESCRIPTION, p.ZUSERNAME
                FROM ZACCOUNT a LEFT JOIN ZACCOUNT p ON a.ZPARENTACCOUNT = p.Z_PK WHERE a.ZIDENTIFIER = ?
                """, [folder]) { row in
                let user = text(row, 1) ?? text(row, 3)
                if let name = text(row, 0) ?? text(row, 2) ?? user { names[folder] = (name, user) }
            }
        }
        let twice = Dictionary(grouping: names.values, by: \.name).filter { $0.value.count > 1 }
        return names.mapValues { entry in
            guard twice[entry.name] != nil, let user = entry.user, user != entry.name else { return entry.name }
            return "\(entry.name) (\(user))"
        }
    }

    private static func text(_ row: OpaquePointer?, _ column: Int32) -> String? {
        guard let raw = sqlite3_column_text(row, column) else { return nil }
        let value = String(cString: raw).filter { !$0.isNewline }.trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : String(value.prefix(200))
    }

    /// True when every row was read.
    private static func rows(_ file: URL, _ sql: String, _ values: [String], _ body: (OpaquePointer?) -> Void) -> Bool {
        var handle: OpaquePointer?, statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
            sqlite3_close(handle)
        }
        guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }
        sqlite3_busy_timeout(handle, 1000)
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        for (index, value) in values.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: body(statement)
            case SQLITE_DONE: return true
            default: return false
            }
        }
    }
}

// MARK: - Reading up to the empty line

private struct HeaderFailure: Error { var skip: MailSkip }

/// Reads small pieces into one scratch buffer and wipes whatever came after the headers.
private struct HeaderReader {
    static let chunk = 4096
    /// The first line holds the byte count, so the buffer has a little room beyond the header limit.
    static let capacity = MailSenders.headerLimit + 64
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)

    func release() {
        memset(buffer, 0, Self.capacity)
        buffer.deallocate()
    }

    mutating func header(of descriptor: Int32) -> Result<[UInt8], HeaderFailure> {
        var filled = 0
        defer { memset(buffer, 0, filled) }
        var start = 0
        var messageEnd = Int.max
        var position = 0
        while true {
            let room = min(Self.chunk, min(Self.capacity, messageEnd) - filled)
            if room <= 0 {
                return .failure(HeaderFailure(skip: messageEnd <= filled ? .headerIncomplete : .headerTooLong))
            }
            let count = Darwin.read(descriptor, buffer + filled, room)
            if count < 0 { return .failure(HeaderFailure(skip: .unreadable)) }
            if count == 0 { return .failure(HeaderFailure(skip: start == 0 ? .malformed : .headerIncomplete)) }
            filled += count

            if start == 0 {
                var index = 0, length = 0
                while index < filled, index < 20, buffer[index] >= 48, buffer[index] <= 57 {
                    length = length &* 10 &+ Int(buffer[index] - 48)
                    index += 1
                }
                let digits = index
                while index < filled, index < 40, buffer[index] == 32 || buffer[index] == 9 || buffer[index] == 13 { index += 1 }
                if index == filled, filled < 40 { continue }
                guard digits > 0, digits < 16, index < filled, buffer[index] == 10 else {
                    return .failure(HeaderFailure(skip: .malformed))
                }
                start = index + 1
                position = start
                messageEnd = start + length
                // What was read beyond the message is the property list.
                if filled > messageEnd {
                    memset(buffer + messageEnd, 0, filled - messageEnd)
                    filled = messageEnd
                }
            }

            // An empty line: at the very start, or two line ends in a row.
            while position < filled {
                let atLineStart = position == start || buffer[position - 1] == 10
                if atLineStart {
                    if buffer[position] == 10 || (buffer[position] == 13 && position + 1 < filled && buffer[position + 1] == 10) {
                        let header = Array(UnsafeBufferPointer(start: buffer + start, count: position - start))
                        return header.count <= MailSenders.headerLimit ? .success(header)
                            : .failure(HeaderFailure(skip: .headerTooLong))
                    }
                    // The line feed may be in the next piece.
                    if buffer[position] == 13 && position + 1 == filled { break }
                }
                position += 1
            }
        }
    }
}

// MARK: - Header fields

/// Picks the few fields that are needed out of a header block. Everything else is never decoded.
struct MailHeader {
    private static let wanted: Set<String> = ["from", "date", "message-id", "list-unsubscribe", "list-unsubscribe-post",
                                              "dkim-signature", "authentication-results", "resent-from"]
    private var values: [String: [[UInt8]]] = [:]

    init(_ bytes: [UInt8]) {
        var current: String?
        var first = true
        for var line in bytes.split(separator: 10, omittingEmptySubsequences: false) {
            if line.last == 13 { line = line.dropLast() }
            defer { first = false }
            if line.isEmpty { break }
            if line.first == 32 || line.first == 9 {
                if let current { values[current]![values[current]!.count - 1] += line }
                continue
            }
            if first, line.starts(with: Array("From ".utf8)) { continue }
            // A line that is no header field means the block is broken, so nothing after it counts.
            guard let colon = line.firstIndex(of: 58) else { break }
            var name = line[line.startIndex..<colon]
            while name.last == 32 || name.last == 9 { name = name.dropLast() }
            guard !name.isEmpty, name.allSatisfy({ $0 > 32 && $0 < 127 }) else { break }
            let key = String(decoding: name, as: UTF8.self).lowercased()
            current = Self.wanted.contains(key) ? key : nil
            if current != nil { values[key, default: []].append(Array(line[line.index(after: colon)...])) }
        }
    }

    private func text(_ name: String) -> String? {
        values[name]?.first.map(Self.decode)
    }

    private static func decode(_ bytes: [UInt8]) -> String {
        String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .windowsCP1252)
            ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
    }

    var redirected: Bool { values["resent-from"] != nil }

    var messageID: String? {
        guard let value = text("message-id"), let open = value.firstIndex(of: "<"),
              let close = value[open...].firstIndex(of: ">") else { return nil }
        let id = value[value.index(after: open)..<close]
        guard !id.isEmpty, id.utf8.count <= 998, id.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value != 127 }) else { return nil }
        return String(id)
    }

    // MARK: From

    var from: (name: String, address: String)? { text("from").flatMap(Self.mailbox) }

    /// The first mailbox of an address list, with groups, quotes and comments.
    static func mailbox(_ value: String) -> (name: String, address: String)? {
        let scalars = Array(value.unicodeScalars.prefix(4000))
        var index = 0
        var phrase = "", bare = "", comment = ""
        var angle: String?

        func finish() -> (String, String)? {
            if let angle {
                guard let address = address(angle) else { return nil }
                return (cleanName(decodeWords(phrase.isEmpty ? comment : phrase)), address)
            }
            guard let token = bare.split(whereSeparator: \.isWhitespace).first(where: { $0.contains("@") }),
                  let address = address(String(token)) else { return nil }
            return (cleanName(decodeWords(comment)), address)
        }

        /// Everything up to the closing character, honouring backslashes.
        func until(_ end: Unicode.Scalar, nesting: Unicode.Scalar? = nil, keepEscapes: Bool = false) -> String {
            var out = String.UnicodeScalarView()
            var depth = 0
            var quoted = false
            index += 1
            while index < scalars.count {
                let c = scalars[index]
                if c == "\\", index + 1 < scalars.count {
                    if keepEscapes { out.append(c) }
                    index += 1
                    out.append(scalars[index])
                } else if c == end && depth == 0 && !quoted {
                    break
                } else {
                    if end == ">" && c == "\"" { quoted.toggle() }
                    if c == nesting { depth += 1 } else if c == end && nesting != nil { depth -= 1 }
                    out.append(c)
                }
                index += 1
            }
            return String(out)
        }

        /// The length of an encoded word starting here. Some senders leave commas or colons inside one.
        func encodedWord() -> Int? {
            guard index + 1 < scalars.count, scalars[index + 1] == "?" else { return nil }
            var marks = 0, end = index + 2
            while end + 1 < scalars.count {
                if scalars[end] == "?" {
                    if marks == 2 { return scalars[end + 1] == "=" ? end + 2 - index : nil }
                    marks += 1
                } else if scalars[end].properties.isWhitespace {
                    return nil
                }
                end += 1
            }
            return nil
        }

        while index < scalars.count {
            let c = scalars[index]
            if c == "=", let length = encodedWord() {
                let word = String(String.UnicodeScalarView(scalars[index..<(index + length)]))
                phrase += word
                bare += word
                index += length
                continue
            }
            switch c {
            case "\"":
                let start = index
                let inner = until("\"")
                phrase += inner
                bare += String(String.UnicodeScalarView(scalars[start..<min(index + 1, scalars.count)]))
            case "(":
                comment = until(")", nesting: "(")
            case "<":
                angle = until(">", keepEscapes: true)
            case ":" where angle == nil && !bare.contains("@"):
                phrase = ""
                bare = ""
            case ",", ";":
                if let found = finish() { return found }
                if c == ",", angle == nil, !bare.contains("@") {
                    // A name with a comma that the sender forgot to quote.
                    phrase += ","
                    bare += " "
                } else {
                    phrase = ""; bare = ""; comment = ""; angle = nil
                }
            default:
                phrase.unicodeScalars.append(c)
                bare.unicodeScalars.append(c)
            }
            index += 1
        }
        return finish()
    }

    /// A single plain address, lower-cased, or nil.
    static func address(_ value: String) -> String? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // Old source routes: <@a,@b:user@host>.
        if text.hasPrefix("@"), let colon = text.firstIndex(of: ":") { text = String(text[text.index(after: colon)...]) }
        guard text.utf8.count <= 254, let at = text.lastIndex(of: "@"), at != text.startIndex else { return nil }
        let local = text[..<at], domain = text[text.index(after: at)...]
        guard !domain.isEmpty,
              text.unicodeScalars.allSatisfy({ !isHidden($0) && !$0.properties.isWhitespace }),
              domain.allSatisfy({ $0.isLetter || $0.isNumber || ".-_".contains($0) }),
              !local.contains(where: { "<>(),;:\\[]".contains($0) }),
              !local.contains("@") || (local.hasPrefix("\"") && local.hasSuffix("\"")) else { return nil }
        return text.lowercased()
    }

    /// Controls, bidi marks and other invisible characters.
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: true
        // The joiner stays, emoji need it.
        case .format: scalar.value != 0x200D
        default: false
        }
    }

    static func cleanName(_ value: String) -> String {
        var out = String.UnicodeScalarView()
        var space = false
        var count = 0
        for scalar in value.unicodeScalars {
            let breaks = scalar.properties.isWhitespace || scalar.properties.generalCategory == .control
            if breaks { space = count > 0; continue }
            if isHidden(scalar) { continue }
            if space { out.append(" "); space = false; count += 1 }
            out.append(scalar)
            count += 1
            if count >= 200 { break }
        }
        return String(String(out).prefix(80)).trimmingCharacters(in: .whitespaces)
    }

    // MARK: Encoded words (RFC 2047)

    static func decodeWords(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        var result = ""
        var pending = Data()
        var charset = ""
        var rest = Substring(value)

        func flush() {
            guard !pending.isEmpty else { return }
            result += string(pending, charset: charset)
            pending = Data()
        }
        while let start = rest.range(of: "=?") {
            let between = rest[..<start.lowerBound]
            let body = rest[start.upperBound...]
            guard let first = body.firstIndex(of: "?") else { break }
            let afterCharset = body[body.index(after: first)...]
            guard let second = afterCharset.firstIndex(of: "?") else { break }
            let encoded = afterCharset[afterCharset.index(after: second)...]
            guard let end = encoded.range(of: "?=") else { break }
            // RFC 2231 allows a language after the charset.
            let name = body[..<first].split(separator: "*").first.map { $0.lowercased() } ?? ""
            guard let bytes = bytes(String(encoded[..<end.lowerBound]), encoding: afterCharset[..<second].lowercased()) else {
                flush()
                result += rest[..<start.upperBound]
                rest = body
                continue
            }
            // White space between two encoded words is not part of the text.
            if pending.isEmpty || !between.allSatisfy(\.isWhitespace) {
                flush()
                result += between
            } else if name != charset {
                flush()
            }
            charset = name
            pending.append(bytes)
            rest = encoded[end.upperBound...]
        }
        flush()
        return result + rest
    }

    private static func bytes(_ text: String, encoding: String) -> Data? {
        if encoding == "b" {
            let padded = text + String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
            return Data(base64Encoded: padded)
        }
        guard encoding == "q" else { return nil }
        var out = Data()
        var input = Array(text.utf8)[...]
        while let byte = input.popFirst() {
            if byte == 95 { out.append(32); continue }
            if byte == 61, input.count >= 2,
               let code = UInt8(String(decoding: input.prefix(2), as: UTF8.self), radix: 16) {
                out.append(code)
                input = input.dropFirst(2)
            } else {
                out.append(byte)
            }
        }
        return out
    }

    private static func string(_ data: Data, charset: String) -> String {
        let cf = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
        if cf != kCFStringEncodingInvalidId,
           let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))) {
            return text
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? ""
    }

    // MARK: Date

    var date: Date? { text("date").flatMap(Self.date) }

    static func date(_ value: String) -> Date? {
        var plain = ""
        var depth = 0
        for character in value.prefix(200) {
            if character == "(" { depth += 1 }
            else if character == ")" { depth -= 1 }
            else if depth == 0 { plain.append(character) }
        }
        var parts = plain.split { $0.isWhitespace || $0 == "," }.map(String.init)
        if let first = parts.first, first.first?.isLetter == true { parts.removeFirst() }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard parts.count >= 4, let day = Int(parts[0]), (1...31).contains(day),
              let month = months.firstIndex(of: String(parts[1].lowercased().prefix(3))),
              var year = Int(parts[2]) else { return nil }
        if parts[2].count < 4 { year += year < 50 ? 2000 : 1900 }
        let clock = parts[3].split(separator: ":").map { Int($0) }
        guard (1970...9999).contains(year), clock.count >= 2, let hour = clock[0], let minute = clock[1],
              (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        var time = tm()
        time.tm_year = Int32(year - 1900)
        time.tm_mon = Int32(month)
        time.tm_mday = Int32(day)
        time.tm_hour = Int32(hour)
        time.tm_min = Int32(minute)
        time.tm_sec = Int32(clock.count > 2 ? min(max(clock[2] ?? 0, 0), 60) : 0)
        var seconds = timegm(&time)
        let zone = parts.count > 4 ? parts[4].uppercased() : "GMT"
        if zone.count == 5, let offset = Int(zone.dropFirst()), zone.hasPrefix("+") || zone.hasPrefix("-") {
            seconds -= (zone.hasPrefix("-") ? -1 : 1) * (offset / 100 * 3600 + offset % 100 * 60)
        } else if let hours = ["EDT": -4, "EST": -5, "CDT": -5, "CST": -6, "MDT": -6, "MST": -7, "PDT": -7, "PST": -8][zone] {
            seconds -= hours * 3600
        }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    // MARK: Unsubscribe (RFC 2369 and RFC 8058)

    var unsubscribe: MailUnsubscribeFacts? {
        guard let list = text("list-unsubscribe") else { return nil }
        var web: URL?
        var mail: MailtoTarget?
        for entry in Self.bracketed(list) {
            if web == nil { web = Self.webTarget(entry) }
            if mail == nil { mail = Self.mailTarget(entry) }
        }
        let offer: MailUnsubscribe
        if let web {
            let post = text("list-unsubscribe-post")?.trimmingCharacters(in: .whitespaces)
            offer = post == "List-Unsubscribe=One-Click" ? .oneClick(web) : .web(web)
        } else if let mail {
            offer = .mail(mail)
        } else {
            return nil
        }
        return MailUnsubscribeFacts(offer: offer, dkim: dkim)
    }

    /// The addresses between angle brackets. Comments outside are skipped, white space inside is dropped.
    private static func bracketed(_ value: String) -> [String] {
        var found: [String] = []
        var current: String?
        var depth = 0
        for character in value {
            if current != nil {
                if character == ">" {
                    found.append(current!)
                    current = nil
                    if found.count == 8 { break }
                } else if !character.isWhitespace {
                    current!.append(character)
                }
            } else if character == "(" {
                depth += 1
            } else if character == ")" {
                depth = max(0, depth - 1)
            } else if character == "<" && depth == 0 {
                current = ""
            }
        }
        return found
    }

    /// Only https to a public host name. Plain http, addresses with a login and local targets are not offered.
    static func webTarget(_ text: String) -> URL? {
        guard text.utf8.count <= 4096, text.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }),
              !text.contains("\\"), let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, var host = parts.percentEncodedHost?.lowercased(),
              let url = URL(string: text), url.host?.lowercased() == host else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        // A public name ends in a word. Every written form of an IP address ends in a number.
        guard labels.count > 1, labels.allSatisfy({ !$0.isEmpty }),
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }),
              let last = labels.last, last.first?.isLetter == true,
              last != "local", last != "localhost" else { return nil }
        return url
    }

    /// One recipient, subject and body. Every other mailto field is ignored.
    static func mailTarget(_ text: String) -> MailtoTarget? {
        guard text.utf8.count <= 4096, text.lowercased().hasPrefix("mailto:") else { return nil }
        let rest = text.dropFirst(7)
        let mark = rest.firstIndex(of: "?")
        guard let recipient = String(rest[..<(mark ?? rest.endIndex)]).removingPercentEncoding,
              let address = address(recipient) else { return nil }
        var target = MailtoTarget(address: address, subject: "", body: "")
        for pair in mark.map({ rest[rest.index(after: $0)...].split(separator: "&") }) ?? [] {
            let sides = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard sides.count == 2, let value = String(sides[1]).removingPercentEncoding else { continue }
            switch sides[0].lowercased() {
            case "subject":
                target.subject = String(cleanName(value).prefix(200))
            case "body":
                let lines = value.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars
                    .filter { $0 == "\n" || !isHidden($0) }
                target.body = String(String(String.UnicodeScalarView(lines)).prefix(1000))
            default:
                break
            }
        }
        return target
    }

    /// The words of each result, split at semicolons. Some servers write values in quotes, which are taken off.
    /// A separator inside quotes does not count, and a value whose quote never ends is dropped.
    private static func results(_ value: String) -> [[String]] {
        var found: [[String]] = [[]]
        var word = "", quoted = false, escaped = false
        func finish() {
            if !word.isEmpty { found[found.count - 1].append(word) }
            word = ""
        }
        for character in value {
            if escaped {
                word.append(character)
                escaped = false
            } else if quoted, character == "\\" {
                escaped = true
            } else if character == "\"" {
                quoted.toggle()
            } else if !quoted, character == ";" {
                finish()
                found.append([])
            } else if !quoted, character.isWhitespace {
                finish()
            } else {
                word.append(character)
            }
        }
        if !quoted { finish() }
        return found
    }

    private var dkim: MailDKIM {
        func tags(_ text: String) -> [String: String] {
            var result: [String: String] = [:]
            for part in text.split(separator: ";") {
                let sides = part.split(separator: "=", maxSplits: 1)
                if sides.count == 2 {
                    result[sides[0].trimmingCharacters(in: .whitespaces)] = sides[1].filter { !$0.isWhitespace }.lowercased()
                }
            }
            return result
        }
        var covering: Set<String> = []
        for signature in (values["dkim-signature"] ?? []).prefix(8) {
            let fields = tags(Self.decode(signature))
            let headers = Set((fields["h"] ?? "").split(separator: ":"))
            if headers.contains("list-unsubscribe"), headers.contains("list-unsubscribe-post"), let domain = fields["d"] {
                covering.insert(domain)
            }
        }
        var facts = MailDKIM(signatureCoversUnsubscribe: !covering.isEmpty)
        for words in Self.results(text("authentication-results")?.lowercased() ?? "") where words.first == "dkim=pass" {
            for word in words {
                if word.hasPrefix("header.d="), covering.contains(String(word.dropFirst(9))) { facts.serverReportedPass = true }
                if word.hasPrefix("header.i="), let domain = word.split(separator: "@").last,
                   covering.contains(String(domain)) { facts.serverReportedPass = true }
            }
        }
        return facts
    }
}
