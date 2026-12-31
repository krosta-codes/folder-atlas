import AppKit
import CryptoKit
import Darwin
import SQLite3

// Removes cookies or history of chosen sites from Chromium browsers and Firefox. Safari is not touched.
// Only host names and counts leave this file: never cookie names or values, full addresses or titles.

// MARK: - Public model

enum BrowserKind: String, CaseIterable, Codable, Sendable {
    case chrome, dia, edge, brave, arc, vivaldi, chromium, firefox

    var name: String {
        switch self {
        case .chrome: "Google Chrome"
        case .dia: "Dia"
        case .edge: "Microsoft Edge"
        case .brave: "Brave"
        case .arc: "Arc"
        case .vivaldi: "Vivaldi"
        case .chromium: "Chromium"
        case .firefox: "Firefox"
        }
    }

    var folder: String {
        switch self {
        case .chrome: "Google/Chrome"
        case .dia: "Dia"
        case .edge: "Microsoft Edge"
        case .brave: "BraveSoftware/Brave-Browser"
        case .arc: "Arc"
        case .vivaldi: "Vivaldi"
        case .chromium: "Chromium"
        case .firefox: "Firefox"
        }
    }

    var bundleIDs: [String] {
        switch self {
        case .chrome: ["com.google.Chrome"]
        case .dia: ["company.thebrowser.dia"]
        case .edge: ["com.microsoft.edgemac"]
        case .brave: ["com.brave.Browser"]
        case .arc: ["company.thebrowser.Browser"]
        case .vivaldi: ["com.vivaldi.Vivaldi"]
        case .chromium: ["org.chromium.Chromium"]
        case .firefox: ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"]
        }
    }

    /// Helper processes carry the browser's identifier with a suffix.
    func isRunning(_ identifiers: Set<String>) -> Bool {
        identifiers.contains { running in bundleIDs.contains { running == $0 || running.hasPrefix($0 + ".") } }
    }
}

enum BrowserDataKind: String, CaseIterable, Codable, Sendable {
    case cookies, history
    var title: String { self == .cookies ? "Cookies" : "History" }
}

struct BrowserCounts: Equatable, Sendable {
    var cookies = 0
    /// Addresses remembered and single visits to them.
    var pages = 0
    var visits = 0

    static func + (a: BrowserCounts, b: BrowserCounts) -> BrowserCounts {
        BrowserCounts(cookies: a.cookies + b.cookies, pages: a.pages + b.pages, visits: a.visits + b.visits)
    }
}

struct BrowserFileIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
}

struct BrowserDatabase: Equatable, Sendable {
    let url: URL
    let kind: BrowserDataKind
    let identity: BrowserFileIdentity
    var hosts: [String: BrowserCounts] = [:]
    /// Why the counts are not available. An empty list would look like a clean browser.
    var problem: String?
}

struct BrowserSite: Identifiable, Equatable, Sendable {
    let name: String
    /// Exactly the hosts a removal takes, nothing matched by pattern.
    let hosts: [String]
    /// Nil means not available.
    let cookies: Int?
    let pages: Int?
    let visits: Int?
    var id: String { name }
}

struct BrowserProfile: Identifiable, Equatable, Sendable {
    let browser: BrowserKind
    let folderName: String
    let folder: URL
    var databases: [BrowserDatabase]
    var sites: [BrowserSite] = []
    var id: String { folder.path }

    var problems: [String] { databases.compactMap { database in database.problem.map { "\(database.kind.title): \($0)" } } }
}

struct BrowserSelection: Hashable, Sendable {
    let profileID: String
    let site: String
    let kind: BrowserDataKind
}

struct BrowserPreviewItem: Identifiable, Equatable, Sendable {
    let browser: BrowserKind
    let profileName: String
    let profileID: String
    let database: URL
    let kind: BrowserDataKind
    let identity: BrowserFileIdentity
    let sites: [String]
    let hosts: Set<String>
    let counts: BrowserCounts
    var id: String { database.path }
}

struct BrowserPreview: Equatable, Sendable {
    let items: [BrowserPreviewItem]
    var totals: BrowserCounts { items.reduce(BrowserCounts()) { $0 + $1.counts } }
}

enum BrowserOutcome: Equatable, Sendable {
    case removed(BrowserCounts)
    case restoredBackup
    /// Nothing was written.
    case refused(String)
    /// Written, then the backup was put back and checked.
    case restored(String)
    case restoreFailed(String, backup: String)
}

struct BrowserResult: Identifiable, Equatable, Sendable {
    let browser: BrowserKind
    let profileName: String
    let kind: BrowserDataKind
    let database: URL
    let outcome: BrowserOutcome
    var notes: [String] = []
    var schemaVersion: Int?
    var id: String { database.path }

    var succeeded: Bool {
        switch outcome {
        case .removed, .restoredBackup: true
        default: false
        }
    }

    var text: String {
        let said: String
        switch outcome {
        case .removed(let counts):
            func some(_ count: Int, _ word: String, _ plural: String) -> String { "\(count) \(count == 1 ? word : plural)" }
            said = kind == .cookies ? "Removed \(some(counts.cookies, "cookie", "cookies"))."
                : "Removed \(some(counts.visits, "visit", "visits")) to \(some(counts.pages, "address", "addresses"))."
        case .restoredBackup: said = "The backup was put back."
        case .refused(let why): said = why + " Nothing was changed."
        case .restored(let why): said = why + " The backup was put back, so nothing changed."
        case .restoreFailed(let why, let backup):
            said = why + " Putting the backup back failed. The backup is in \(backup)"
        }
        return ([said] + notes).joined(separator: " ")
    }
}

struct BrowserBackup: Identifiable, Equatable, Sendable {
    let folder: URL
    let original: URL
    let date: Date
    let kind: BrowserDataKind
    let browser: BrowserKind
    let profileName: String
    let sites: Int
    var id: String { folder.lastPathComponent }
}

/// Words for the page: what a removal keeps, and what to say before it.
enum BrowserNotes {
    static let kept = [
        "The downloads list, with the addresses the files came from.",
        "Bookmarks, saved passwords and autofill entries.",
        "Cached files, local storage and other site data, site icons, top sites, address bar shortcuts and open or recent tabs.",
        "Cookies that other sites stored while you were on a removed site.",
        "Names of Chrome history groups that also hold visits to other sites.",
    ]
    static let history = "Synced history is not removed from your account or your other devices, and it can come back. "
        + "To remove it everywhere, delete it in the browser itself."
    static let cookies = "Removing cookies signs you out of these sites."
    static let backup = "A backup with the removed data is kept on this Mac for 7 days and removed the next time you open this page after that."
}

// MARK: - Sites

enum BrowserSites {
    /// Hosts where every name below belongs to someone else.
    private static let shared = [
        "github.io", "gitlab.io", "vercel.app", "netlify.app", "pages.dev", "workers.dev", "r2.dev", "blogspot.com",
        "web.app", "firebaseapp.com", "herokuapp.com", "appspot.com", "onrender.com", "fly.dev", "github.dev",
        "githubusercontent.com", "sharepoint.com", "myshopify.com", "wordpress.com", "tumblr.com", "glitch.me",
        "repl.co", "ngrok.io", "ngrok-free.app", "duckdns.org", "trycloudflare.com", "amplifyapp.com", "supabase.co",
        "webflow.io", "wixsite.com", "squarespace.com", "translate.goog", "zendesk.com", "atlassian.net",
        "notion.site", "framer.website", "framer.app", "up.railway.app", "deno.dev", "surge.sh",
        "uk.com", "us.com", "eu.com", "de.com", "co.com", "eu.org",
    ]
    /// Too many layers to guess: every host is its own site.
    private static let alone = ["amazonaws.com", "cloudfront.net", "windows.net", "azurewebsites.net", "sslip.io", "nip.io"]
    private static let secondLevel: Set<String> = [
        "com", "net", "org", "gov", "edu", "mil", "int", "co", "ac", "or", "ne", "go", "gob", "gouv", "gv", "govt",
        "sch", "nhs", "police", "ltd", "plc", "asn", "id", "asso", "tm", "priv",
    ]
    /// Countries without second levels of their own.
    private static let flat: Set<String> = ["de", "ch", "nl", "li"]
    /// Countries whose only second levels are the short ones above.
    private static let mostlyFlat: Set<String> = ["at", "be", "dk", "se", "fi", "fr", "es", "pt", "cz", "ie", "lu", "eu", "me", "ca"]

    static func site(of host: String) -> String {
        var name = host.lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count > 1, !labels.contains(""), !name.contains(":"),
              !labels.allSatisfy({ Int($0) != nil }) else { return name.isEmpty ? host : name }
        func last(_ count: Int) -> String { labels.suffix(count).joined(separator: ".") }
        func by(_ count: Int) -> String { labels.count >= count ? last(count) : name }
        let single = labels.count > 2 && labels[0] == "www" ? labels.dropFirst().joined(separator: ".") : name
        if alone.contains(where: { name == $0 || name.hasSuffix("." + $0) }) { return single }
        for suffix in shared where name == suffix || name.hasSuffix("." + suffix) {
            return by(suffix.split(separator: ".").count + 1)
        }
        let top = labels[labels.count - 1], second = labels[labels.count - 2]
        if top.hasPrefix("xn--") { return single }
        guard top.count == 2 else { return last(2) }
        if flat.contains(top) { return last(2) }
        if secondLevel.contains(second) { return by(3) }
        if mostlyFlat.contains(top), second.count > 2 { return last(2) }
        // Unknown country layout: splitting is harmless, merging strangers is not.
        return single
    }

    /// The host of a web address, without user, port or anything after it.
    static func host(ofAddress address: String) -> String? {
        var text = Substring(address)
        for wrapper in ["blob:", "filesystem:"] where text.hasPrefix(wrapper) { text = text.dropFirst(wrapper.count) }
        guard let mark = text.range(of: "://"),
              ["http", "https", "ftp", "ws", "wss"].contains(text[..<mark.lowerBound].lowercased()) else { return nil }
        var authority = text[mark.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" && $0 != "\\" }
        if let at = authority.lastIndex(of: "@") { authority = authority[authority.index(after: at)...] }
        if authority.hasPrefix("["), let end = authority.firstIndex(of: "]") {
            authority = authority[...end]
        } else if let colon = authority.firstIndex(of: ":") {
            authority = authority[..<colon]
        }
        return authority.isEmpty ? nil : authority.lowercased()
    }

    static func cookieHost(_ key: String) -> String {
        String(key.hasPrefix(".") ? key.dropFirst() : Substring(key)).lowercased()
    }
}

// MARK: - Environment

struct BrowserEnvironment: Sendable {
    var supportRoot: URL
    var backupRoot: URL
    var workRoot: URL
    var running: @Sendable () -> Set<String>
    var now: @Sendable () -> Date = { Date() }
    /// Test seams: just before the write, an extra check after it, and the copy used to restore.
    var beforeWrite: @Sendable (URL) -> Void = { _ in }
    var checkAfterWrite: @Sendable (URL) -> Bool = { _ in true }
    var restoreCopy: @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }

#if HEALTH_TEST
    /// Test builds never reach a real profile.
    static let live = BrowserEnvironment(
        supportRoot: URL(fileURLWithPath: "/nonexistent/support"),
        backupRoot: URL(fileURLWithPath: "/nonexistent/backups"),
        workRoot: URL(fileURLWithPath: "/nonexistent/work"),
        running: { Set(BrowserKind.allCases.flatMap(\.bundleIDs)) })
#else
    static let live: BrowserEnvironment = {
        let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return BrowserEnvironment(
            supportRoot: support,
            backupRoot: support.appendingPathComponent("Folder Atlas/Browser Backups"),
            workRoot: FileManager.default.temporaryDirectory.appendingPathComponent("FolderAtlasBrowserRead"),
            running: { runningIdentifiers() })
    }()

    /// Apps plus the bundles that any process runs from, so helpers count too.
    private static func runningIdentifiers() -> Set<String> {
        var found = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        var processes = [pid_t](repeating: 0, count: 8192)
        let count = proc_listallpids(&processes, Int32(processes.count * MemoryLayout<pid_t>.size))
        var seen = Set<String>()
        var buffer = [CChar](repeating: 0, count: 4096)
        for process in processes.prefix(max(0, Int(count))) where proc_pidpath(process, &buffer, UInt32(buffer.count)) > 0 {
            let path = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            // Crash reporters can outlive the browser and never open its databases.
            guard !path.hasSuffix("crashpad_handler"), let end = path.range(of: ".app/") else { continue }
            let app = String(path[..<end.lowerBound]) + ".app"
            if seen.insert(app).inserted, let identifier = Bundle(path: app)?.bundleIdentifier { found.insert(identifier) }
        }
        return found
    }
#endif
}

// MARK: - Engine

/// All calls block and belong off the main thread.
struct BrowserData: Sendable {
    static let shared = BrowserData(environment: .live)
    static let backupLife: TimeInterval = 7 * 24 * 60 * 60

    /// One operation at a time: closing any handle on a file drops this process's SQLite lock on it.
    private static let gate = NSLock()
    private static let marker = "folder-atlas-browser-backup"
    private static let manifestName = "manifest.json"
    private static let backupNames: Set<String> = ["database", "database-wal", "database-shm", manifestName]
    private static let changedText = "The file changed since the list was read. Refresh the list."

    let environment: BrowserEnvironment

    private var manager: FileManager { .default }

    // MARK: Listing

    func profiles() -> [BrowserProfile] {
        Self.gate.lock()
        defer { Self.gate.unlock() }
        try? manager.removeItem(at: environment.workRoot)
        defer { try? manager.removeItem(at: environment.workRoot) }
        return discover().map { found in
            var profile = found
            profile.databases = found.databases.map { read($0, browser: found.browser) }
            profile.sites = sites(profile.databases)
            return profile
        }
    }

    private func discover() -> [BrowserProfile] {
        var result: [BrowserProfile] = []
        for browser in BrowserKind.allCases {
            let bases = browser == .firefox ? [browser.folder + "/Profiles"] : [browser.folder, browser.folder + "/User Data"]
            for base in bases {
                let names = (try? manager.contentsOfDirectory(atPath: environment.supportRoot.appendingPathComponent(base).path)) ?? []
                for name in names.sorted() where browser == .firefox || Self.isProfileName(name) {
                    let relative = base + "/" + name
                    let files: [(String, BrowserDataKind)] = browser == .firefox
                        ? [("places.sqlite", .history), ("cookies.sqlite", .cookies)]
                        : [("History", .history), ("Cookies", .cookies), ("Network/Cookies", .cookies)]
                    let databases = files.compactMap { file, kind -> BrowserDatabase? in
                        let path = relative + "/" + file
                        guard let identity = plainFile(path) else { return nil }
                        return BrowserDatabase(url: environment.supportRoot.appendingPathComponent(path), kind: kind, identity: identity)
                    }
                    if !databases.isEmpty {
                        result.append(BrowserProfile(browser: browser, folderName: name,
                                                     folder: environment.supportRoot.appendingPathComponent(relative),
                                                     databases: databases))
                    }
                }
            }
        }
        return result
    }

    private static func isProfileName(_ name: String) -> Bool {
        name == "Default" || (name.hasPrefix("Profile ") && Int(name.dropFirst(8)) != nil)
    }

    /// A regular file below the support folder with no symlink on the way.
    private func plainFile(_ relative: String) -> BrowserFileIdentity? {
        var url = environment.supportRoot
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        for (index, part) in parts.enumerated() {
            guard !part.isEmpty, part != ".", part != ".." else { return nil }
            url.appendPathComponent(String(part))
            var info = stat()
            guard lstat(url.path, &info) == 0,
                  info.st_mode & S_IFMT == (index == parts.count - 1 ? S_IFREG : S_IFDIR) else { return nil }
            if index == parts.count - 1 { return BrowserFileIdentity(device: UInt64(info.st_dev), inode: info.st_ino) }
        }
        return nil
    }

    private func relativePath(_ url: URL) -> String? {
        let root = environment.supportRoot.path + "/"
        return url.path.hasPrefix(root) ? String(url.path.dropFirst(root.count)) : nil
    }

    private func sites(_ databases: [BrowserDatabase]) -> [BrowserSite] {
        var hosts: [String: Set<String>] = [:]
        for database in databases {
            for host in database.hosts.keys { hosts[BrowserSites.site(of: host), default: []].insert(host) }
        }
        return hosts.map { name, members in
            func total(_ kind: BrowserDataKind, _ value: (BrowserCounts) -> Int) -> Int? {
                let matching = databases.filter { $0.kind == kind }
                if matching.contains(where: { $0.problem != nil }) { return nil }
                return matching.reduce(0) { sum, database in
                    members.reduce(sum) { $0 + value(database.hosts[$1] ?? BrowserCounts()) }
                }
            }
            return BrowserSite(name: name, hosts: members.sorted(), cookies: total(.cookies, \.cookies),
                               pages: total(.history, \.pages), visits: total(.history, \.visits))
        }.sorted { $0.name < $1.name }
    }

    /// Reads a private copy. A running browser holds an exclusive lock, and "immutable" would skip its
    /// write-ahead log.
    private func read(_ database: BrowserDatabase, browser: BrowserKind) -> BrowserDatabase {
        var database = database
        let work = environment.workRoot.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: work) }
        let copy = work.appendingPathComponent("database")
        guard privateFolder(environment.workRoot), privateFolder(work) else {
            database.problem = "No private folder for reading could be made."
            return database
        }
        let suffixes = ["", "-wal", "-journal"]
        func stamp() -> [String] {
            suffixes.map { suffix in
                var info = stat()
                guard lstat(database.url.path + suffix, &info) == 0 else { return "" }
                return "\(info.st_ino) \(info.st_size) \(info.st_mtimespec.tv_sec) \(info.st_mtimespec.tv_nsec)"
            }
        }
        var steady = false
        for _ in 0..<3 where !steady {
            let before = stamp()
            var copied = true
            for suffix in suffixes {
                try? manager.removeItem(atPath: copy.path + suffix)
                var info = stat()
                guard lstat(database.url.path + suffix, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                if (try? manager.copyItem(atPath: database.url.path + suffix, toPath: copy.path + suffix)) == nil { copied = false }
                chmod(copy.path + suffix, 0o600)
            }
            steady = copied && stamp() == before
        }
        guard steady else {
            database.problem = "Not available while it keeps changing. Close the browser and refresh."
            return database
        }
        guard let connection = Connection(copy.path) else {
            database.problem = "Not readable."
            return database
        }
        defer { connection.close() }
        if let problem = Schema.problem(connection, browser: browser, kind: database.kind) {
            database.problem = problem
        } else if let hosts = Self.hostCounts(connection, browser: browser, kind: database.kind) {
            database.hosts = hosts
        } else {
            database.problem = "Not readable."
        }
        return database
    }

    private static func hostCounts(_ database: Connection, browser: BrowserKind, kind: BrowserDataKind) -> [String: BrowserCounts]? {
        database.register("fa_url_host") { BrowserSites.host(ofAddress: $0) }
        database.register("fa_cookie_host") { BrowserSites.cookieHost($0) }
        var result: [String: BrowserCounts] = [:]
        func collect(_ sql: String, _ add: (inout BrowserCounts, Int) -> Void) -> Bool {
            database.rows(sql) { row in
                guard let host = row.text(0), !host.isEmpty else { return }
                add(&result[host, default: BrowserCounts()], Int(row.int(1)))
            }
        }
        let good: Bool
        switch (browser, kind) {
        case (.firefox, .cookies):
            good = collect("SELECT fa_cookie_host(host), count(*) FROM moz_cookies GROUP BY 1") { $0.cookies += $1 }
        case (_, .cookies):
            good = collect("SELECT fa_cookie_host(host_key), count(*) FROM cookies GROUP BY 1") { $0.cookies += $1 }
        case (.firefox, .history):
            // A bookmark that was never visited is not history.
            good = collect("""
                SELECT fa_url_host(url), count(*) FROM moz_places
                WHERE foreign_count = 0 OR id IN (SELECT place_id FROM moz_historyvisits) GROUP BY 1
                """) { $0.pages += $1 }
                && collect("""
                SELECT fa_url_host(p.url), count(*) FROM moz_historyvisits v JOIN moz_places p ON p.id = v.place_id GROUP BY 1
                """) { $0.visits += $1 }
        case (_, .history):
            good = collect("SELECT fa_url_host(url), count(*) FROM urls GROUP BY 1") { $0.pages += $1 }
                && collect("SELECT fa_url_host(u.url), count(*) FROM visits v JOIN urls u ON u.id = v.url GROUP BY 1") { $0.visits += $1 }
        }
        return good ? result : nil
    }

    // MARK: Preview

    /// Exact counts for a selection. An empty selection gives an empty preview.
    func preview(_ selection: Set<BrowserSelection>, in profiles: [BrowserProfile]) -> BrowserPreview {
        var items: [BrowserPreviewItem] = []
        for profile in profiles {
            for database in profile.databases where database.problem == nil {
                let chosen = profile.sites.filter {
                    selection.contains(BrowserSelection(profileID: profile.id, site: $0.name, kind: database.kind))
                }
                let hosts = Set(chosen.flatMap(\.hosts))
                let counts = hosts.reduce(BrowserCounts()) { $0 + (database.hosts[$1] ?? BrowserCounts()) }
                guard counts != BrowserCounts() else { continue }
                items.append(BrowserPreviewItem(browser: profile.browser, profileName: profile.folderName, profileID: profile.id,
                                                database: database.url, kind: database.kind, identity: database.identity,
                                                sites: chosen.map(\.name), hosts: hosts, counts: counts))
            }
        }
        return BrowserPreview(items: items)
    }

    // MARK: Removing

    func remove(_ preview: BrowserPreview) -> [BrowserResult] {
        Self.gate.lock()
        defer { Self.gate.unlock() }
        return preview.items.map(remove)
    }

    /// Why the browser must be closed first, or nil.
    private func inUse(_ browser: BrowserKind, database: URL) -> String? {
        if browser.isRunning(environment.running()) { return "\(browser.name) is running. Quit it first." }
        var folder = database.deletingLastPathComponent()
        if folder.lastPathComponent == "Network" { folder.deleteLastPathComponent() }
        let held: Bool
        if browser == .firefox {
            held = [".parentlock", "parent.lock"].contains { Self.isLocked(folder.appendingPathComponent($0)) }
                || Self.liveLink(folder.appendingPathComponent("lock"), separator: "+")
        } else {
            held = Self.liveLink(folder.deletingLastPathComponent().appendingPathComponent("SingletonLock"), separator: "-")
        }
        return held ? "\(browser.name) still holds this profile. Quit it first." : nil
    }

    /// Both browsers leave a symlink whose target ends in the process number.
    private static func liveLink(_ url: URL, separator: Character) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        guard info.st_mode & S_IFMT == S_IFLNK,
              let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path),
              let number = target.split(separator: separator).last.flatMap({ pid_t($0) }), number > 0 else {
            // Firefox keeps a plain file of this name on some setups; Chromium's lock is always a link.
            return separator == "-"
        }
        return kill(number, 0) == 0 || errno == EPERM
    }

    private static func isLocked(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return errno != ENOENT }
        defer { Darwin.close(descriptor) }
        var lock = Darwin.flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        return fcntl(descriptor, F_GETLK, &lock) != 0 || lock.l_type != Int16(F_UNLCK)
    }

    private func remove(_ item: BrowserPreviewItem) -> BrowserResult {
        var version: Int?
        func result(_ outcome: BrowserOutcome, _ notes: [String] = []) -> BrowserResult {
            BrowserResult(browser: item.browser, profileName: item.profileName, kind: item.kind, database: item.database,
                          outcome: outcome, notes: notes, schemaVersion: version)
        }
        func blocked() -> String? {
            if let why = inUse(item.browser, database: item.database) { return why }
            guard let relative = relativePath(item.database), plainFile(relative) == item.identity else { return Self.changedText }
            return nil
        }
        if let why = blocked() { return result(.refused(why)) }

        guard let database = Connection(item.database.path) else { return result(.refused("The file could not be opened.")) }
        var held: [Int32] = []
        defer {
            database.close()
            held.forEach { _ = Darwin.close($0) }
        }
        guard database.lockExclusively() else { return result(.refused("The file is in use.")) }
        if let problem = Schema.problem(database, browser: item.browser, kind: item.kind) { return result(.refused(problem)) }
        version = Schema.version(database, browser: item.browser)
        guard let before = Self.hostCounts(database, browser: item.browser, kind: item.kind) else {
            return result(.refused("The file could not be read."))
        }
        let chosen = item.hosts.reduce(BrowserCounts()) { $0 + (before[$1] ?? BrowserCounts()) }
        guard chosen != BrowserCounts() else { return result(.refused("The selected sites have no entries here any more.")) }
        let foreignKeys = database.foreignKeyViolations()

        guard let backup = makeBackup(of: item.database, kind: item.kind, sites: item.sites.count, held: &held) else {
            return result(.refused("The safety copy could not be made or did not pass its check."))
        }
        environment.beforeWrite(item.database)
        func abandon(_ why: String) -> BrowserResult {
            database.execute("ROLLBACK")
            try? manager.removeItem(at: backup)
            return result(.refused(why))
        }
        if let why = blocked() { return abandon(why) }
        guard Removal.run(database, browser: item.browser, kind: item.kind, hosts: item.hosts) else {
            return abandon("The removal did not run.")
        }
        guard database.execute("COMMIT") else { return abandon("The removal could not be saved.") }

        var notes: [String] = []
        // Rewrites the file, so copies left in free pages by this or earlier removals are gone.
        if !database.execute("VACUUM") { notes.append("The free space in the file could not be cleared, so traces may remain.") }
        database.checkpoint()
        let after = Self.hostCounts(database, browser: item.browser, kind: item.kind)
        let expected = before.filter { !item.hosts.contains($0.key) }
        if after == expected, database.isIntact(), database.foreignKeyViolations() == foreignKeys,
           environment.checkAfterWrite(item.database) {
            if item.kind == .history { notes.append(BrowserNotes.history) }
            return result(.removed(chosen), notes)
        }
        database.close()
        let why = "The file did not pass its checks after the removal."
        if inUse(item.browser, database: item.database) == nil, putBack(backup, to: item.database) {
            return result(.restored(why))
        }
        return result(.restoreFailed(why, backup: backup.path))
    }

    // MARK: Backups

    private struct Manifest: Codable {
        var marker: String
        var original: String
        var date: Double
        var kind: BrowserDataKind
        var sites: Int
        var complete = false
        var mode: UInt16 = 0o600
        var digests: [String: String] = [:]
    }

    private func privateFolder(_ url: URL) -> Bool {
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        guard (try? manager.createDirectory(at: url, withIntermediateDirectories: true, attributes: attributes)) != nil else { return false }
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && chmod(url.path, 0o700) == 0
    }

    private func write(_ manifest: Manifest, in folder: URL) -> Bool {
        let url = folder.appendingPathComponent(Self.manifestName)
        guard let data = try? JSONEncoder().encode(manifest), (try? data.write(to: url, options: .atomic)) != nil else { return false }
        return chmod(url.path, 0o600) == 0
    }

    private func manifest(in folder: URL) -> Manifest? {
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let data = SmallFile.read(folder.appendingPathComponent(Self.manifestName)),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data), manifest.marker == Self.marker else { return nil }
        return manifest
    }

    /// The caller holds the database lock. The source handles go into `held` and are closed only after the
    /// connection, because closing one earlier would release that lock.
    private func makeBackup(of database: URL, kind: BrowserDataKind, sites: Int, held: inout [Int32]) -> URL? {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd_HHmmss"
        let date = environment.now()
        let folder = environment.backupRoot.appendingPathComponent(format.string(from: date) + "-" + UUID().uuidString.prefix(8))
        var info = stat()
        guard privateFolder(environment.backupRoot), privateFolder(folder), lstat(database.path, &info) == 0 else { return nil }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var root = environment.backupRoot
        try? root.setResourceValues(values)

        var manifest = Manifest(marker: Self.marker, original: database.path, date: date.timeIntervalSince1970,
                                kind: kind, sites: sites, mode: info.st_mode & 0o777)
        var good = write(manifest, in: folder)
        for suffix in ["", "-wal", "-shm"] where good {
            let source = open(database.path + suffix, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if source < 0 {
                good = errno == ENOENT && !suffix.isEmpty
                continue
            }
            held.append(source)
            let target = folder.appendingPathComponent("database" + suffix)
            if let digest = Self.copy(source, to: target), Self.digest(target) == digest {
                manifest.digests["database" + suffix] = digest
            } else {
                good = false
            }
        }
        manifest.complete = true
        guard good, verify(folder), write(manifest, in: folder) else {
            try? manager.removeItem(at: folder)
            return nil
        }
        return folder
    }

    private static func copy(_ source: Int32, to target: URL) -> String? {
        let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard output >= 0 else { return nil }
        defer { Darwin.close(output) }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var offset: off_t = 0
        while true {
            let count = pread(source, &buffer, buffer.count, offset)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            guard Darwin.write(output, &buffer, count) == count else { return nil }
            hash.update(data: buffer[0..<count])
            offset += off_t(count)
        }
        guard fsync(output) == 0 else { return nil }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func digest(_ url: URL) -> String? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        var hash = SHA256()
        do {
            while let data = try file.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        } catch { return nil }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Opens a throwaway copy, so the backup itself is never written.
    private func verify(_ folder: URL) -> Bool {
        let work = environment.workRoot.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: work) }
        guard privateFolder(environment.workRoot), privateFolder(work) else { return false }
        for name in ["database", "database-wal"] {
            let source = folder.appendingPathComponent(name)
            if name != "database" && !manager.fileExists(atPath: source.path) { continue }
            guard (try? manager.copyItem(at: source, to: work.appendingPathComponent(name))) != nil else { return false }
        }
        guard let database = Connection(work.appendingPathComponent("database").path) else { return false }
        defer { database.close() }
        return database.isIntact()
    }

    private func intactBackup(_ folder: URL, _ manifest: Manifest) -> Bool {
        manifest.complete && manifest.digests["database"] != nil
            && manifest.digests.allSatisfy { Self.digest(folder.appendingPathComponent($0.key)) == $0.value }
    }

    /// Replaces the database with the backup and compares what is then on disk.
    private func putBack(_ folder: URL, to target: URL) -> Bool {
        guard let manifest = manifest(in: folder), intactBackup(folder, manifest), verify(folder) else { return false }
        let parts = ["", "-wal"].filter { manifest.digests["database" + $0] != nil }
        let prefix = target.deletingLastPathComponent().appendingPathComponent(".atlas-restore-" + UUID().uuidString).path
        defer { parts.forEach { try? manager.removeItem(atPath: prefix + $0) } }
        do {
            // Both copies exist before anything is replaced.
            for part in parts {
                try environment.restoreCopy(folder.appendingPathComponent("database" + part), URL(fileURLWithPath: prefix + part))
                chmod(prefix + part, mode_t(manifest.mode))
            }
        } catch { return false }
        // A journal or log left beside the old file would be applied to the restored one.
        for suffix in ["-journal", "-wal", "-shm"] where unlink(target.path + suffix) != 0 && errno != ENOENT { return false }
        for part in parts where rename(prefix + part, target.path + part) != 0 { return false }
        return parts.allSatisfy { Self.digest(URL(fileURLWithPath: target.path + $0)) == manifest.digests["database" + $0] }
    }

    /// Browser, profile and kind, only for paths that are a known database below the support folder.
    private func location(_ url: URL) -> (browser: BrowserKind, profile: String, kind: BrowserDataKind)? {
        guard let relative = relativePath(url) else { return nil }
        for browser in BrowserKind.allCases where relative.hasPrefix(browser.folder + "/") {
            var parts = relative.dropFirst(browser.folder.count + 1).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if browser == .firefox {
                guard parts.count == 3, parts[0] == "Profiles", ![".", "..", ""].contains(parts[1]) else { return nil }
                if parts[2] == "places.sqlite" { return (browser, parts[1], .history) }
                return parts[2] == "cookies.sqlite" ? (browser, parts[1], .cookies) : nil
            }
            if parts.first == "User Data" { parts.removeFirst() }
            guard parts.count >= 2, Self.isProfileName(parts[0]) else { return nil }
            switch parts.dropFirst().joined(separator: "/") {
            case "History": return (browser, parts[0], .history)
            case "Cookies", "Network/Cookies": return (browser, parts[0], .cookies)
            default: return nil
            }
        }
        return nil
    }

    private func backupFolders() -> [URL] {
        let names = (try? manager.contentsOfDirectory(atPath: environment.backupRoot.path)) ?? []
        return names.map { environment.backupRoot.appendingPathComponent($0) }
    }

    /// Complete backups, newest first.
    func backups() -> [BrowserBackup] {
        backupFolders().compactMap { folder -> BrowserBackup? in
            guard let manifest = manifest(in: folder), manifest.complete,
                  let place = location(URL(fileURLWithPath: manifest.original)), place.kind == manifest.kind else { return nil }
            return BrowserBackup(folder: folder, original: URL(fileURLWithPath: manifest.original),
                                 date: Date(timeIntervalSince1970: manifest.date), kind: manifest.kind,
                                 browser: place.browser, profileName: place.profile, sites: manifest.sites)
        }.sorted { $0.date > $1.date }
    }

    /// Deletes only old folders that carry this app's manifest and nothing else. Returns how many.
    @discardableResult func removeExpired(now: Date) -> Int {
        Self.gate.lock()
        defer { Self.gate.unlock() }
        var removed = 0
        for folder in backupFolders() {
            guard let manifest = manifest(in: folder), now.timeIntervalSince1970 - manifest.date > Self.backupLife,
                  let names = try? manager.contentsOfDirectory(atPath: folder.path),
                  names.allSatisfy({ name in
                      var info = stat()
                      return Self.backupNames.contains(name) && lstat(folder.appendingPathComponent(name).path, &info) == 0
                          && info.st_mode & S_IFMT == S_IFREG
                  }) else { continue }
            // The manifest goes last, so an interrupted run is still recognised.
            for name in names.filter({ $0 != Self.manifestName }) + [Self.manifestName] { unlink(folder.appendingPathComponent(name).path) }
            if rmdir(folder.path) == 0 { removed += 1 }
        }
        return removed
    }

    /// Only while the browser is closed, only to the file the backup came from. The current state is
    /// backed up first.
    func restore(_ backup: BrowserBackup) -> BrowserResult {
        Self.gate.lock()
        defer { Self.gate.unlock() }
        func result(_ outcome: BrowserOutcome) -> BrowserResult {
            BrowserResult(browser: backup.browser, profileName: backup.profileName, kind: backup.kind,
                          database: backup.original, outcome: outcome)
        }
        guard backup.folder.deletingLastPathComponent().path == environment.backupRoot.path,
              let manifest = manifest(in: backup.folder), intactBackup(backup.folder, manifest) else {
            return result(.refused("The backup is missing or damaged."))
        }
        let target = URL(fileURLWithPath: manifest.original)
        guard let place = location(target), place.browser == backup.browser, let relative = relativePath(target),
              let identity = plainFile(relative) else {
            return result(.refused("The original file is no longer where the backup was taken."))
        }
        if let why = inUse(place.browser, database: target) { return result(.refused(why)) }

        let database = Connection(target.path)
        var held: [Int32] = []
        defer {
            database?.close()
            held.forEach { _ = Darwin.close($0) }
        }
        // A damaged file cannot be locked and is exactly what a restore is for.
        if let database, !database.lockExclusively(), database.isBusy { return result(.refused("The file is in use.")) }
        guard let current = makeBackup(of: target, kind: manifest.kind, sites: 0, held: &held) ?? rawBackup(of: target, kind: manifest.kind) else {
            return result(.refused("The current state could not be backed up first."))
        }
        database?.close()
        if let why = inUse(place.browser, database: target) ?? (plainFile(relative) == identity ? nil : Self.changedText) {
            return result(.refused(why))
        }
        if putBack(backup.folder, to: target) { return result(.restoredBackup) }
        return result(.restoreFailed("The backup could not be put back.", backup: backup.folder.path + " (state before: " + current.path + ")"))
    }

    /// For a file that no longer passes the check: kept as it is, not offered for restoring.
    private func rawBackup(of database: URL, kind: BrowserDataKind) -> URL? {
        let folder = environment.backupRoot.appendingPathComponent("damaged-" + UUID().uuidString.prefix(8))
        let manifest = Manifest(marker: Self.marker, original: database.path,
                                date: environment.now().timeIntervalSince1970, kind: kind, sites: 0)
        guard privateFolder(folder), write(manifest, in: folder) else { return nil }
        for suffix in ["", "-wal", "-shm"] where manager.fileExists(atPath: database.path + suffix) {
            let target = folder.appendingPathComponent("database" + suffix)
            guard (try? manager.copyItem(atPath: database.path + suffix, toPath: target.path)) != nil,
                  chmod(target.path, 0o600) == 0 else { return nil }
        }
        return folder
    }
}

private enum SmallFile {
    /// A small regular file, never through a symlink.
    static func read(_ url: URL) -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 65_536 else { return nil }
        return try? file.read(upToCount: 65_536)
    }
}

// MARK: - Schema

private enum Schema {
    /// Tables this code understands, with the columns it needs from each. Required ones are listed apart.
    static func tables(_ browser: BrowserKind, _ kind: BrowserDataKind) -> (required: [String: [String]], optional: [String: [String]]) {
        switch (browser, kind) {
        case (.firefox, .cookies):
            (["moz_cookies": ["host"]], [:])
        case (_, .cookies):
            (["cookies": ["host_key"], "meta": []], [:])
        case (.firefox, .history):
            (["moz_places": ["id", "url", "visit_count", "last_visit_date", "foreign_count", "origin_id", "typed"],
              "moz_historyvisits": ["id", "place_id", "from_visit", "visit_date"],
              "moz_origins": ["id", "host"], "moz_bookmarks": ["fk"]],
             ["moz_keywords": ["place_id"], "moz_inputhistory": ["place_id"], "moz_annos": ["place_id"],
              "moz_places_extra": ["place_id"], "moz_historyvisits_extra": ["visit_id"],
              "moz_places_metadata": ["place_id", "referrer_place_id", "search_query_id"],
              "moz_places_metadata_search_queries": ["id"], "moz_newtab_shortcuts_interaction": ["place_id"],
              // Nothing in these points at a page.
              "moz_anno_attributes": [], "moz_items_annos": [], "moz_bookmarks_deleted": [], "moz_meta": [],
              "moz_previews_tombstones": [], "moz_newtab_story_click": [], "moz_newtab_story_impression": []])
        case (_, .history):
            (["meta": [], "urls": ["id", "url"], "visits": ["id", "url", "visit_time", "from_visit"]],
             ["visit_source": ["id"], "keyword_search_terms": ["url_id"], "segments": ["id", "url_id"],
              "segment_usage": ["segment_id"], "content_annotations": ["visit_id"], "context_annotations": ["visit_id"],
              "clusters": ["cluster_id"], "clusters_and_visits": ["cluster_id", "visit_id"],
              "cluster_keywords": ["cluster_id"], "cluster_visit_duplicates": ["visit_id", "duplicate_visit_id"],
              "visited_links": ["id", "link_url_id", "top_level_url", "frame_url"],
              "journeys": ["journey_id"], "journey_history_entries": ["journey_id", "visit_timestamp_micros"],
              "journey_continuation_queries": ["journey_id"], "journey_collections": ["journey_id"],
              "journey_collection_items": ["journey_id", "visit_timestamp_micros"],
              // Kept: the downloads list and sync bookkeeping.
              "downloads": [], "downloads_url_chains": [], "downloads_slices": [], "downloads_reroute_info": [],
              "history_sync_metadata": [], "journey_sync_metadata": [], "typed_url_sync_metadata": []])
        }
    }

    static func problem(_ database: Connection, browser: BrowserKind, kind: BrowserDataKind) -> String? {
        var tables: [String] = []
        var triggers = false, virtual = false
        let listed = database.rows("SELECT type, name, sql FROM sqlite_master") { row in
            let type = row.text(0) ?? "", name = row.text(1) ?? ""
            if type == "trigger" { triggers = true }
            if type == "table" {
                tables.append(name)
                if (row.text(2) ?? "").uppercased().hasPrefix("CREATE VIRTUAL") { virtual = true }
            }
        }
        guard listed else { return "The file is not a readable database." }
        let unknown = "This version of the browser stores data that Folder Atlas does not know, so it leaves the file alone."
        if triggers || virtual { return unknown }
        let known = self.tables(browser, kind)
        for (table, needed) in known.required {
            guard tables.contains(table), Set(needed).isSubset(of: database.columns(table)) else { return unknown }
        }
        for table in tables where known.required[table] == nil && !table.hasPrefix("sqlite_") {
            if let needed = known.optional[table] {
                guard Set(needed).isSubset(of: database.columns(table)) else { return unknown }
            } else if database.columns(table).contains(where: { column in
                ["url", "visit", "host", "origin", "site", "place"].contains { column.contains($0) }
            }) {
                return unknown
            }
        }
        return nil
    }

    static func version(_ database: Connection, browser: BrowserKind) -> Int? {
        var version: Int?
        let sql = browser == .firefox ? "PRAGMA user_version" : "SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'version'"
        _ = database.rows(sql) { version = Int($0.int(0)) }
        return version
    }
}

// MARK: - Removal

/// Runs inside the caller's exclusive transaction. Temporary tables hold row numbers only.
private enum Removal {
    static func run(_ database: Connection, browser: BrowserKind, kind: BrowserDataKind, hosts: Set<String>) -> Bool {
        database.register("fa_cookie") { hosts.contains(BrowserSites.cookieHost($0)) ? "1" : nil }
        database.register("fa_address") { BrowserSites.host(ofAddress: $0).map(hosts.contains) == true ? "1" : nil }
        // Firefox origins are "host" or "host:port".
        database.register("fa_origin") { BrowserSites.host(ofAddress: "http://" + $0).map(hosts.contains) == true ? "1" : nil }
        var tables = Set<String>()
        guard database.rows("SELECT name FROM sqlite_master WHERE type = 'table'", { tables.insert($0.text(0) ?? "") }) else { return false }
        var good = true
        func run(_ sql: String, needs: String? = nil) {
            if good, needs.map(tables.contains) != false { good = database.execute(sql) }
        }
        switch (browser, kind) {
        case (.firefox, .cookies): run("DELETE FROM moz_cookies WHERE fa_cookie(host) IS NOT NULL")
        case (_, .cookies): run("DELETE FROM cookies WHERE fa_cookie(host_key) IS NOT NULL")
        case (.firefox, .history): firefoxHistory(database, tables: tables, run: run)
        case (_, .history): chromiumHistory(database, tables: tables, run: run)
        }
        return good && !database.failed
    }

    /// A kept visit that came from a removed one points to the nearest kept visit before it, or to none.
    private static func relink(_ database: Connection, visits: String, run: (String, String?) -> Void) {
        for _ in 0..<100 {
            run("""
                UPDATE \(visits) SET from_visit = IFNULL((SELECT d.from_visit FROM temp.gone_visits d WHERE d.id = \(visits).from_visit), 0)
                WHERE from_visit IN (SELECT id FROM temp.gone_visits) AND id NOT IN (SELECT id FROM temp.gone_visits)
                """, nil)
            if database.changes == 0 { return }
        }
        // Only a loop of removed visits gets here.
        run("UPDATE \(visits) SET from_visit = 0 WHERE from_visit IN (SELECT id FROM temp.gone_visits) AND id NOT IN (SELECT id FROM temp.gone_visits)", nil)
    }

    private static func chromiumHistory(_ database: Connection, tables: Set<String>, run: (String, String?) -> Void) {
        let visitColumns = database.columns("visits")
        let gone = "(SELECT id FROM temp.gone_visits)", urls = "(SELECT id FROM temp.gone_urls)"
        run("CREATE TEMP TABLE gone_urls AS SELECT id FROM urls WHERE fa_address(url) IS NOT NULL", nil)
        run("CREATE TEMP TABLE gone_visits(id INTEGER PRIMARY KEY, from_visit INTEGER, at INTEGER)", nil)
        run("INSERT INTO temp.gone_visits SELECT id, from_visit, visit_time FROM visits WHERE url IN \(urls)", nil)

        if tables.contains("visited_links") {
            run("""
                CREATE TEMP TABLE gone_links AS SELECT id FROM visited_links WHERE link_url_id IN \(urls)
                OR fa_address(top_level_url) IS NOT NULL OR fa_address(frame_url) IS NOT NULL
                """, nil)
            if visitColumns.contains("visited_link_id") {
                run("UPDATE visits SET visited_link_id = 0 WHERE visited_link_id IN (SELECT id FROM temp.gone_links) AND id NOT IN \(gone)", nil)
            }
            run("DELETE FROM visited_links WHERE id IN (SELECT id FROM temp.gone_links)", nil)
        }

        relink(database, visits: "visits", run: run)
        if visitColumns.contains("opener_visit") {
            run("UPDATE visits SET opener_visit = 0 WHERE opener_visit IN \(gone) AND id NOT IN \(gone)", nil)
        }
        if visitColumns.contains("external_referrer_url") {
            run("UPDATE visits SET external_referrer_url = NULL WHERE fa_address(external_referrer_url) IS NOT NULL AND id NOT IN \(gone)", nil)
        }

        run("DELETE FROM content_annotations WHERE visit_id IN \(gone)", "content_annotations")
        run("DELETE FROM context_annotations WHERE visit_id IN \(gone)", "context_annotations")
        run("DELETE FROM cluster_visit_duplicates WHERE visit_id IN \(gone) OR duplicate_visit_id IN \(gone)", "cluster_visit_duplicates")
        if tables.contains("clusters_and_visits") {
            run("CREATE TEMP TABLE gone_clusters AS SELECT DISTINCT cluster_id AS id FROM clusters_and_visits WHERE visit_id IN \(gone)", nil)
            run("DELETE FROM clusters_and_visits WHERE visit_id IN \(gone)", nil)
            run("DELETE FROM temp.gone_clusters WHERE id IN (SELECT cluster_id FROM clusters_and_visits)", nil)
            run("DELETE FROM cluster_keywords WHERE cluster_id IN (SELECT id FROM temp.gone_clusters)", "cluster_keywords")
            run("DELETE FROM clusters WHERE cluster_id IN (SELECT id FROM temp.gone_clusters)", "clusters")
        }

        // A journey is generated text about its visits, so one removed visit takes the whole journey.
        if tables.contains("journeys") {
            run("CREATE TEMP TABLE gone_journeys(id TEXT PRIMARY KEY)", nil)
            for table in ["journey_history_entries", "journey_collection_items"] {
                run("INSERT OR IGNORE INTO temp.gone_journeys SELECT journey_id FROM \(table) WHERE visit_timestamp_micros IN (SELECT at FROM temp.gone_visits)", table)
            }
            for table in ["journey_history_entries", "journey_collection_items", "journey_collections",
                          "journey_continuation_queries", "journeys"] {
                run("DELETE FROM \(table) WHERE journey_id IN (SELECT id FROM temp.gone_journeys)", table)
            }
        }

        run("DELETE FROM keyword_search_terms WHERE url_id IN \(urls)", "keyword_search_terms")
        if tables.contains("segments") {
            run("CREATE TEMP TABLE gone_segments AS SELECT id FROM segments WHERE url_id IN \(urls)", nil)
            run("DELETE FROM segment_usage WHERE segment_id IN (SELECT id FROM temp.gone_segments)", "segment_usage")
            run("DELETE FROM segments WHERE id IN (SELECT id FROM temp.gone_segments)", nil)
            if visitColumns.contains("segment_id") {
                run("UPDATE visits SET segment_id = 0 WHERE segment_id IN (SELECT id FROM temp.gone_segments) AND id NOT IN \(gone)", nil)
            }
        }
        run("DELETE FROM visit_source WHERE id IN \(gone)", "visit_source")
        run("DELETE FROM visits WHERE id IN \(gone)", nil)
        run("DELETE FROM urls WHERE id IN \(urls)", nil)
    }

    private static func firefoxHistory(_ database: Connection, tables: Set<String>, run: (String, String?) -> Void) {
        let places = "(SELECT id FROM temp.gone_places)", gone = "(SELECT id FROM temp.gone_visits)"
        let removed = "(SELECT id FROM temp.gone_places WHERE kept = 0)"
        run("CREATE TEMP TABLE gone_places(id INTEGER PRIMARY KEY, kept INTEGER NOT NULL DEFAULT 0)", nil)
        run("INSERT INTO temp.gone_places(id) SELECT id FROM moz_places WHERE fa_address(url) IS NOT NULL", nil)
        // Bookmarked and keyword pages stay, without their history.
        run("""
            UPDATE temp.gone_places SET kept = 1 WHERE id IN (SELECT id FROM moz_places WHERE foreign_count > 0)
            OR id IN (SELECT fk FROM moz_bookmarks WHERE fk IS NOT NULL)
            """, nil)
        run("UPDATE temp.gone_places SET kept = 1 WHERE id IN (SELECT place_id FROM moz_keywords)", "moz_keywords")
        run("CREATE TEMP TABLE gone_visits(id INTEGER PRIMARY KEY, from_visit INTEGER)", nil)
        run("INSERT INTO temp.gone_visits SELECT id, from_visit FROM moz_historyvisits WHERE place_id IN \(places)", nil)

        relink(database, visits: "moz_historyvisits", run: run)
        if database.columns("moz_historyvisits").contains("triggeringplaceid") {
            run("UPDATE moz_historyvisits SET triggeringPlaceId = NULL WHERE triggeringPlaceId IN \(removed)", nil)
        }
        run("DELETE FROM moz_historyvisits_extra WHERE visit_id IN \(gone)", "moz_historyvisits_extra")
        run("DELETE FROM moz_historyvisits WHERE id IN \(gone)", nil)
        run("DELETE FROM moz_inputhistory WHERE place_id IN \(places)", "moz_inputhistory")
        run("DELETE FROM moz_newtab_shortcuts_interaction WHERE place_id IN \(places)", "moz_newtab_shortcuts_interaction")
        if tables.contains("moz_places_metadata") {
            run("CREATE TEMP TABLE gone_queries AS SELECT search_query_id AS id FROM moz_places_metadata WHERE place_id IN \(places)", nil)
            run("DELETE FROM moz_places_metadata WHERE place_id IN \(places)", nil)
            run("UPDATE moz_places_metadata SET referrer_place_id = NULL WHERE referrer_place_id IN \(places)", nil)
            run("""
                DELETE FROM moz_places_metadata_search_queries WHERE id IN (SELECT id FROM temp.gone_queries)
                AND id NOT IN (SELECT search_query_id FROM moz_places_metadata WHERE search_query_id IS NOT NULL)
                """, "moz_places_metadata_search_queries")
        }
        run("DELETE FROM moz_annos WHERE place_id IN \(removed)", "moz_annos")
        run("DELETE FROM moz_places_extra WHERE place_id IN \(removed)", "moz_places_extra")
        run("DELETE FROM moz_places WHERE id IN \(removed)", nil)

        // Firefox recalculates frecency for marked rows.
        let recalculate = database.columns("moz_places").contains("recalc_frecency") ? ", recalc_frecency = 1" : ""
        run("UPDATE moz_places SET visit_count = 0, last_visit_date = NULL, typed = 0\(recalculate) WHERE id IN \(places)", nil)
        run("""
            DELETE FROM moz_origins WHERE fa_origin(host) IS NOT NULL
            AND id NOT IN (SELECT origin_id FROM moz_places WHERE origin_id IS NOT NULL)
            """, nil)
    }
}

// MARK: - SQLite

private final class Connection {
    private final class Function {
        let body: (String) -> String?
        init(_ body: @escaping (String) -> String?) { self.body = body }
    }

    struct Row {
        let statement: OpaquePointer
        func text(_ column: Int32) -> String? { sqlite3_column_text(statement, column).map { String(cString: $0) } }
        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
    }

    private var handle: OpaquePointer?
    private(set) var failed = false
    private(set) var isBusy = false

    init?(_ path: String) {
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        sqlite3_busy_timeout(handle, 250)
    }

    func close() {
        sqlite3_close(handle)
        handle = nil
    }

    /// Error texts of SQLite can quote data, so only codes are looked at.
    @discardableResult func execute(_ sql: String) -> Bool {
        let status = sqlite3_exec(handle, sql, nil, nil, nil)
        if status == SQLITE_BUSY || status == SQLITE_LOCKED { isBusy = true }
        return status == SQLITE_OK
    }

    func lockExclusively() -> Bool {
        execute("PRAGMA locking_mode = EXCLUSIVE") && execute("PRAGMA secure_delete = ON")
            && execute("BEGIN EXCLUSIVE")
    }

    var changes: Int { Int(sqlite3_changes(handle)) }

    func checkpoint() { sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) }

    func rows(_ sql: String, _ each: (Row) -> Void) -> Bool {
        var statement: OpaquePointer?
        var status = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        while status == SQLITE_OK || status == SQLITE_ROW {
            guard let statement else { break }
            status = sqlite3_step(statement)
            if status == SQLITE_ROW { each(Row(statement: statement)) }
        }
        if status != SQLITE_DONE { failed = true }
        return status == SQLITE_DONE
    }

    /// Lowercased column names.
    func columns(_ table: String) -> Set<String> {
        var names = Set<String>()
        _ = rows("PRAGMA table_info(\"\(table.replacingOccurrences(of: "\"", with: "\"\""))\")") {
            names.insert(($0.text(1) ?? "").lowercased())
        }
        return names
    }

    func isIntact() -> Bool {
        var lines: [String] = []
        return rows("PRAGMA integrity_check") { lines.append($0.text(0) ?? "") } && lines == ["ok"]
    }

    /// Minus one when the check itself cannot run.
    func foreignKeyViolations() -> Int {
        var count = 0
        let before = failed
        let ran = rows("PRAGMA foreign_key_check") { _ in count += 1 }
        failed = before
        return ran ? count : -1
    }

    /// A one-argument text function; nil from the body is SQL NULL.
    func register(_ name: String, _ body: @escaping (String) -> String?) {
        let box = Unmanaged.passRetained(Function(body)).toOpaque()
        sqlite3_create_function_v2(handle, name, 1, SQLITE_UTF8, box, { context, _, values in
            let function = Unmanaged<Function>.fromOpaque(sqlite3_user_data(context)).takeUnretainedValue()
            guard let raw = sqlite3_value_text(values?[0]), let result = function.body(String(cString: raw)) else {
                sqlite3_result_null(context)
                return
            }
            sqlite3_result_text(context, result, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }, nil, nil, { Unmanaged<Function>.fromOpaque($0!).release() })
    }
}
