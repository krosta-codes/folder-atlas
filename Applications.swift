import InterfaceStudio
import SwiftUI
import AppKit
import Darwin
import Security

struct AtlasApplication: Identifiable, Sendable {
    let url: URL
    let bundle: String
    let version: String
    let feed: URL?
    let stamp: stat
    let plistStamp: stat
    let executableStamp: stat
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }

    static func info(_ url: URL) -> AtlasApplication? {
        var stamp = stat()
        guard url.pathExtension == "app",
              fstatat(AT_FDCWD, url.path, &stamp, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              stamp.st_mode & S_IFMT == S_IFDIR,
              stamp.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let plist = url.appendingPathComponent("Contents/Info.plist")
        let fd = open(plist.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var file = stat()
        guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
              file.st_size > 0, file.st_size <= 2_097_152,
              let data = try? handle.read(upToCount: 2_097_152),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              dict["CFBundlePackageType"] as? String == "APPL",
              let executable = dict["CFBundleExecutable"] as? String,
              !executable.isEmpty, !executable.contains("/"), !executable.utf8.contains(0),
              let identifier = dict["CFBundleIdentifier"] as? String,
              identifier.range(of: #"^[a-zA-Z0-9_-]+(\.[a-zA-Z0-9_-]+)+$"#, options: .regularExpression) != nil
        else { return nil }
        let binary = url.appendingPathComponent("Contents/MacOS").appendingPathComponent(executable)
        var code = stat()
        guard fstatat(AT_FDCWD, binary.path, &code, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              code.st_mode & S_IFMT == S_IFREG, code.st_mode & 0o111 != 0 else { return nil }
        let version = dict["CFBundleShortVersionString"] as? String ?? dict["CFBundleVersion"] as? String ?? "Unknown"
        let feed = (dict["SUFeedURL"] as? String).flatMap { trustedFeed($0, bundle: identifier) }
        return AtlasApplication(url: url, bundle: identifier, version: version, feed: feed, stamp: stamp, plistStamp: file, executableStamp: code)
    }

    static func trustedFeed(_ value: String, bundle: String) -> URL? {
        let feeds = [
            "com.googlecode.iterm2": ["https://iterm2.com/appcasts/final_new.xml", "https://iterm2.com/appcasts/final.xml"],
            "com.knollsoft.Rectangle": ["https://rectangleapp.com/downloads/updates.xml"],
            "com.colliderli.iina": ["https://www.iina.io/appcast.xml", "https://iina.io/appcast.xml"]
        ]
        if let fixed = feeds[bundle] { return fixed.contains(value) ? URL(string: value) : nil }
        // Match a publisher domain to the reversed identifier. No arbitrary schemes,
        // credentials, queries, ports, IP literals, path escapes or local suffixes.
        let labels = bundle.lowercased().split(separator: ".")
        guard labels.count >= 3, ["com", "org", "net", "io", "app", "dev", "software"].contains(String(labels[0])),
              value.utf8.count <= 512,
              value.range(of: #"\Ahttps://[a-z0-9.-]+/[A-Za-z0-9/_-]+(\.[A-Za-z0-9_-]+)*\.xml\z"#, options: .regularExpression) != nil,
              let host = URL(string: value)?.host, !host.contains(".."),
              host.components(separatedBy: ".").allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-") })
        else { return nil }
        let domain = "\(labels[1]).\(labels[0])"
        guard host == domain || host.hasSuffix("." + domain) else { return nil }
        return URL(string: value)
    }

    func signedByDeveloper() -> Bool {
        var code: SecStaticCode?
        var req: SecRequirement?
        let requirement = "anchor apple generic and identifier \"\(bundle)\""
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req else { return false }
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources)
        return SecStaticCodeCheckValidity(code, flags, req) == errSecSuccess
    }

    func eligible(roots: [URL], ownBundle: String?, running: Set<String>) -> Bool {
        let lower = bundle.lowercased()
        return roots.contains { $0.path == url.deletingLastPathComponent().path } &&
            !lower.hasPrefix("com.apple.") && bundle != ownBundle && !running.contains(bundle) &&
            url.path != Bundle.main.bundleURL.path && !Bundle.main.bundleURL.path.hasPrefix(url.path + "/") &&
            stamp.st_uid == geteuid() && stamp.st_mode & 0o022 == 0 &&
            stamp.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | UF_HIDDEN | SF_DATALESS) == 0 &&
            !url.lastPathComponent.hasPrefix(".")
    }

    func revalidated(roots: [URL], ownBundle: String?, running: Set<String>) -> Bool {
        guard eligible(roots: roots, ownBundle: ownBundle, running: running),
              let now = Self.info(url), now.bundle == bundle, now.version == version,
              now.eligible(roots: roots, ownBundle: ownBundle, running: running) else { return false }
        func same(_ a: stat, _ b: stat) -> Bool {
            a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
            a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
        }
        return same(now.stamp, stamp) && same(now.plistStamp, plistStamp) && same(now.executableStamp, executableStamp)
    }

    static func residues(_ locations: [URL], installed: Set<String>) -> [URL] {
        locations.flatMap { directory -> [URL] in
            var folder = stat()
            guard fstatat(AT_FDCWD, directory.path, &folder, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  folder.st_mode & S_IFMT == S_IFDIR else { return [] }
            return ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []).filter {
                let key = $0.lastPathComponent
                var s = stat()
                return key.range(of: #"^(com|org|io|net)\.[a-zA-Z0-9_-]+(\.[a-zA-Z0-9_-]+)+$"#, options: .regularExpression) != nil &&
                    !key.lowercased().hasPrefix("com.apple.") && !installed.contains(key) &&
                    fstatat(AT_FDCWD, $0.path, &s, AT_SYMLINK_NOFOLLOW_ANY) == 0 &&
                    s.st_mode & S_IFMT == S_IFDIR && s.st_uid == geteuid()
            }
        }.sorted { $0.path < $1.path }
    }
}

// Match only exact bundle paths. Never infer ownership from a display name.
struct AppResidue {
    let url: URL
    let snapshot: stat
    let parent: stat

    static func candidates(home: URL, bundle: String) -> [AppResidue] {
        guard bundle.range(of: #"\A[a-zA-Z0-9_-]+(\.[a-zA-Z0-9_-]+){2,}\z"#, options: .regularExpression) != nil,
              !bundle.lowercased().hasPrefix("com.apple.") else { return [] }
        return ["Caches", "Logs", "Preferences", "Saved Application State"].compactMap { folder in
            let root = home.appendingPathComponent("Library/" + folder, isDirectory: true)
            let suffix = folder == "Preferences" ? ".plist" : folder == "Saved Application State" ? ".savedState" : ""
            let path = root.appendingPathComponent(bundle + suffix, isDirectory: folder != "Preferences")
            var parent = stat(), item = stat()
            guard fstatat(AT_FDCWD, root.path, &parent, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  parent.st_uid == geteuid(), parent.st_mode & S_IFMT == S_IFDIR, parent.st_mode & 0o022 == 0,
                  fstatat(AT_FDCWD, path.path, &item, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  item.st_dev == parent.st_dev, item.st_uid == geteuid(), item.st_mode & 0o022 == 0,
                  item.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | UF_HIDDEN | SF_DATALESS) == 0,
                  folder == "Preferences" ? item.st_mode & S_IFMT == S_IFREG && item.st_nlink == 1 : item.st_mode & S_IFMT == S_IFDIR
            else { return nil }
            return AppResidue(url: path, snapshot: item, parent: parent)
        }
    }

    func unchanged(home: URL, bundle: String) -> Bool {
        Self.candidates(home: home, bundle: bundle).contains {
            $0.url == url && $0.parent.st_dev == parent.st_dev && $0.parent.st_ino == parent.st_ino &&
            $0.snapshot.st_dev == snapshot.st_dev && $0.snapshot.st_ino == snapshot.st_ino &&
            $0.snapshot.st_size == snapshot.st_size &&
            $0.snapshot.st_ctimespec.tv_sec == snapshot.st_ctimespec.tv_sec &&
            $0.snapshot.st_ctimespec.tv_nsec == snapshot.st_ctimespec.tv_nsec
        }
    }

    static func moveSelected(_ selected: [AppResidue], home: URL, bundle: String,
                             allowed: () -> Bool, move: (URL) throws -> Void) -> Int {
        var moved = 0
        for item in selected {
            guard allowed(), item.unchanged(home: home, bundle: bundle) else { continue }
            do { try move(item.url); moved += 1 } catch { continue }
        }
        return moved
    }
}

final class AtlasAppcast: NSObject, XMLParserDelegate {
    private var field = ""
    private var release = ""
    private var prerelease = false
    private var versions: [String] = []
    private var captured = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        field = name
        captured = ""
        if name == "item" { release = ""; prerelease = false }
        if name == "sparkle:channel" { prerelease = true }
        if name == "enclosure", let version = attributes["sparkle:shortVersionString"] { release = version }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if field == "sparkle:shortVersionString" { captured += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "sparkle:shortVersionString" { release = captured.trimmingCharacters(in: .whitespacesAndNewlines) }
        if name == "item", !prerelease { versions.append(release) }
        field = ""
    }

    static func latest(_ data: Data, current: String) -> String? {
        let feed = AtlasAppcast()
        guard let xml = String(data: data, encoding: .utf8), !xml.contains("<!DOCTYPE") else { return nil }
        let parser = XMLParser(data: data)
        parser.delegate = feed
        parser.shouldResolveExternalEntities = false
        func numbers(_ version: String) -> [Int]? {
            let parts = version.split(separator: ".", omittingEmptySubsequences: false)
            let values = parts.compactMap { Int($0) }
            guard !parts.isEmpty, parts.count == values.count, values.allSatisfy({ $0 >= 0 }) else { return nil }
            return values + Array(repeating: 0, count: max(0, 8 - values.count))
        }
        guard parser.parse(), let installed = numbers(current) else { return nil }
        var best = installed
        var result: String?
        for text in feed.versions {
            if let parts = numbers(text), best.lexicographicallyPrecedes(parts) { best = parts; result = text }
        }
        return result
    }
}

private final class AtlasRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private func lookupRelease(_ item: AtlasApplication) async -> String {
    guard let feed = item.feed, item.signedByDeveloper(), AtlasApplication.info(item.url)?.feed == feed else { return "Publisher verification failed" }
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.timeoutIntervalForRequest = 8
    config.timeoutIntervalForResource = 15
    let session = URLSession(configuration: config, delegate: AtlasRedirectGuard(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    do {
        let (bytes, response) = try await session.bytes(from: feed)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return "Feed unavailable" }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 2_097_152 else { return "Feed too large" }
            data.append(byte)
        }
        if let latest = AtlasAppcast.latest(data, current: item.version) { return "New version " + latest }
        return "No newer version verified"
    } catch { return "Feed unavailable" }
}

@MainActor final class AtlasAppsModel: ObservableObject {
    @Published var apps: [AtlasApplication] = []
    @Published var leftovers: [URL] = []
    @Published var status = ""
    @Published var filter = ""
    @Published var tab = 0
    @Published var loading = false
    @Published var checks: [URL: String] = [:]
    @Published var progress = ""
    @Published var age = LastUsedFilter.all
    @Published var showsOthers = false
    @Published private(set) var lastUsed: [URL: Date] = [:]
    private var loadedAt = Date()
    var batch: Task<Void, Never>?
    let home: URL
    let writableRoots: [URL]
    private let systemRoots: [URL]
    private let readLastUsed: @Sendable (URL, Date) -> Date?

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         writableRoots: [URL]? = nil,
         systemRoots: [URL] = [URL(fileURLWithPath: "/System/Applications")],
         readLastUsed: @escaping @Sendable (URL, Date) -> Date? = { LastUsed.read($0, now: $1) }) {
        self.home = home
        self.writableRoots = writableRoots ?? [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
        self.systemRoots = systemRoots
        self.readLastUsed = readLastUsed
    }

    /// The age filter belongs to the Installed section; it never narrows an update check.
    var listed: [AtlasApplication] {
        apps.filter { item in
            (tab == 0 || item.feed != nil) &&
            (filter.isEmpty || item.name.localizedCaseInsensitiveContains(filter)) &&
            (tab != 0 || age.includes(lastUsed[item.url], now: loadedAt))
        }
    }

    /// Apps that neither Homebrew manages nor a supported feed covers. macOS updates its own apps.
    func others(managed: Set<String>) -> [AtlasApplication] {
        apps.filter { item in
            item.feed == nil && !managed.contains(item.url.path) &&
            !systemRoots.contains { item.url.path.hasPrefix($0.path + "/") } &&
            item.bundle != Bundle.main.bundleIdentifier &&
            (filter.isEmpty || item.name.localizedCaseInsensitiveContains(filter))
        }
    }

    func reload() {
        guard !loading, batch == nil else { return }
        loading = true
        checks = [:]
        let roots = writableRoots + systemRoots
        let readLastUsed = readLastUsed
        let now = Date()
        let locations = ["Library/Caches", "Library/Logs"].map { home.appendingPathComponent($0) }
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                let found = roots.flatMap { root -> [AtlasApplication] in
                    var s = stat()
                    guard fstatat(AT_FDCWD, root.path, &s, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                          s.st_mode & S_IFMT == S_IFDIR else { return [] }
                    let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    return (entries ?? []).compactMap(AtlasApplication.info)
                }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                var dates: [URL: Date] = [:]
                for app in found { dates[app.url] = readLastUsed(app.url, now) }
                return (found, AtlasApplication.residues(locations, installed: Set(found.map(\.bundle))), dates)
            }.value
            apps = result.0
            leftovers = result.1
            lastUsed = result.2
            loadedAt = now
            loading = false
        }
    }

    func canMove(_ item: AtlasApplication) -> Bool {
        let processes = NSWorkspace.shared.runningApplications
        guard !processes.contains(where: {
            [$0.bundleURL, $0.executableURL].compactMap { $0?.path }.contains {
                $0 == item.url.path || $0.hasPrefix(item.url.path + "/")
            }
        }) else { return false }
        return item.revalidated(roots: writableRoots, ownBundle: Bundle.main.bundleIdentifier,
                                running: Set(processes.compactMap(\.bundleIdentifier)))
    }

    func confirm(_ item: AtlasApplication) {
        guard canMove(item) else { status = "Protected, running or changed. Quit the app and refresh."; return }
        let dialog = NSAlert()
        dialog.alertStyle = .warning
        dialog.messageText = "Move \(item.name) to Trash?"
        let matches = apps.filter { $0.bundle.lowercased() == item.bundle.lowercased() }
        let candidates = matches.count == 1 && item.signedByDeveloper()
            ? AppResidue.candidates(home: home, bundle: item.bundle) : []
        let options = candidates.map { entry in
            NSButton(checkboxWithTitle: "~/Library/" + entry.url.deletingLastPathComponent().lastPathComponent + "/" + entry.url.lastPathComponent,
                     target: nil, action: nil)
        }
        if !options.isEmpty {
            let stack = NSStackView(views: options)
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.frame.size = stack.fittingSize
            dialog.accessoryView = stack
        }
        dialog.informativeText = item.url.path + "\n\nApplication Support and documents stay in place. Use Put Back in Trash to restore moved items." +
            (options.isEmpty ? "" : "\n\nOptional items match this bundle ID. Other copies may share them. Selecting Preferences resets settings. Folders include all contents.")
        dialog.addButton(withTitle: "Cancel")
        dialog.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        guard dialog.runModal() == .alertSecondButtonReturn else { return }
        let selected = zip(candidates, options).compactMap { $1.state == .on ? $0 : nil }
        if !selected.isEmpty {
            let confirm = NSAlert()
            confirm.messageText = "Include \(selected.count) related items with \(item.name)?"
            confirm.informativeText = selected.map(\.url.path).joined(separator: "\n")
            confirm.addButton(withTitle: "Cancel")
            confirm.addButton(withTitle: "Move App and Selected Items").hasDestructiveAction = true
            guard confirm.runModal() == .alertSecondButtonReturn else { return }
        }
        guard canMove(item), selected.isEmpty || item.signedByDeveloper() else {
            status = "The app changed or is running. Refresh and retry."; return
        }
        do {
            var receipt: NSURL?
            try FileManager.default.trashItem(at: item.url, resultingItemURL: &receipt)
            guard receipt != nil else { status = "Check Trash to confirm the move. Related items untouched."; reload(); return }
            let moved = AppResidue.moveSelected(selected, home: home, bundle: item.bundle, allowed: {
                !NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == item.bundle } &&
                !FileManager.default.fileExists(atPath: item.url.path)
            }) { url in
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
            status = item.name + " moved to Trash." + (selected.isEmpty ? "" : " \(moved) of \(selected.count) related items moved. Changed or unavailable items were skipped.")
            reload()
        } catch { status = error.localizedDescription }
    }

    func check(_ items: [AtlasApplication]) {
        guard batch == nil, !items.isEmpty else { return }
        let prompt = NSAlert()
        prompt.messageText = "Check \(items.count) apps for updates?"
        let hosts = Set(items.compactMap { $0.feed?.host }).sorted()
        prompt.informativeText = "These hosts can see your IP address and the requested app feed. No updates will be installed.\n\n" + hosts.prefix(10).joined(separator: "\n") +
            (hosts.count > 10 ? "\nAnd \(hosts.count - 10) more hosts shown in the list." : "")
        prompt.addButton(withTitle: "Cancel")
        prompt.addButton(withTitle: "Check Versions")
        guard prompt.runModal() == .alertSecondButtonReturn else { return }
        progress = "Starting checks"
        batch = Task {
            defer { progress = ""; batch = nil }
            for (index, item) in items.enumerated() {
                if Task.isCancelled { break }
                progress = "\(index + 1) of \(items.count)"
                checks[item.url] = "Checking…"
                let result = await lookupRelease(item)
                checks[item.url] = Task.isCancelled ? nil : result
            }
        }
    }

}

struct ApplicationsPane: View {
    @StateObject private var model = AtlasAppsModel()
    @ObservedObject private var brew: BrewUpdatesModel

    init() { brew = .shared }
    init(model: AtlasAppsModel, brew: BrewUpdatesModel? = nil) {
        _model = StateObject(wrappedValue: model)
        self.brew = brew ?? .shared
    }

    private func reveal(_ url: URL) -> some View {
        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
            Image(systemName: "magnifyingglass")
        }.help("Reveal in Finder").accessibilityLabel("Reveal in Finder")
    }

    private func appRow(_ item: AtlasApplication) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path)).resizable().frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).fontWeight(.semibold)
                Text(item.version + "   ·   " + (model.tab == 1 ? item.feed?.host ?? "" : item.url.path))
                    .font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
            }.lineLimit(1)
            Spacer()
            if model.tab == 0 {
                Text(LastUsed.label(model.lastUsed[item.url]))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
            if model.tab == 1 {
                if let state = model.checks[item.url] { Text(state).font(.caption).foregroundStyle(.mint) }
                Button("Check") { model.check([item]) }.disabled(!model.progress.isEmpty)
            } else {
                reveal(item.url)
                if item.eligible(roots: model.writableRoots, ownBundle: Bundle.main.bundleIdentifier, running: []) {
                    Button("Uninstall…") { model.confirm(item) }.disabled(!model.progress.isEmpty || model.loading || brew.running)
                } else { Image(systemName: "lock.fill").frame(width: 76).help("Protected or managed app") }
            }
        }
        .padding(12).background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private var updates: some View {
        BrewUpdatesSection(model: brew, filter: model.filter)
        heading("Apps with their own update feed")
        HStack {
            Text("Checks the app's signature, then asks its publisher for the newest version. Install updates inside each app.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if model.progress.isEmpty {
                Button("Check Listed (\(model.listed.count))") { model.check(model.listed) }
                    .disabled(model.listed.isEmpty || model.loading)
            } else {
                Text(model.progress)
                Button("Stop") { model.batch?.cancel() }
            }
        }
        let entries = model.listed
        if entries.isEmpty && !model.loading { Text("No matching supported feeds").padding(.vertical, 6) }
        ForEach(entries) { item in appRow(item) }
        let others = model.others(managed: brew.managedAppPaths)
        heading("Other apps")
        Text("Folder Atlas cannot see whether these have an update. Each one updates itself or through the App Store.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if others.isEmpty {
            if !model.loading { Text("No matching apps").padding(.vertical, 6) }
        } else {
            HStack {
                Button(model.showsOthers ? "Hide" : "Show \(others.count) apps") { model.showsOthers.toggle() }
                    .studioElement("apps.others", "Show other apps")
                Button("Open App Store Updates") {
                    if let url = URL(string: "macappstore://showUpdatesPage") { NSWorkspace.shared.open(url) }
                }
            }
            if model.showsOthers { ForEach(others) { item in otherRow(item) } }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.title2.bold()).accessibilityAddTraits(.isHeader).padding(.top, 14)
    }

    private func otherRow(_ item: AtlasApplication) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path)).resizable().frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).fontWeight(.semibold)
                Text(item.version).font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1)
            Spacer()
            OtherAppUpdateButton(app: item.url)
        }
        .padding(12).background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Applications").font(.largeTitle.bold()).studioElement("apps.title", "Applications heading")
                Spacer()
                if model.loading { ProgressView().controlSize(.small) }
                Button("Refresh") { model.status = ""; model.reload() }.disabled(model.loading || !model.progress.isEmpty).studioElement("apps.refresh", "Refresh apps")
            }
            Picker("Section", selection: $model.tab) {
                Text("Installed (\(model.apps.count))").tag(0)
                Text("Updates").tag(1)
                Text("Possible leftovers").tag(2)
            }.pickerStyle(.segmented).labelsHidden().studioElement("apps.tabs", "Applications tabs")
            if model.tab == 0 {
                Text("Top-level apps in Applications, your Applications folder and System Applications. Only eligible user-owned apps can move to Trash.")
            } else if model.tab == 1 {
                Text("Homebrew apps can be updated here. Every other app is updated by its own updater or the App Store.")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Caches and logs without a matching app in this inventory. They may still be in use. Inspect in Finder.")
            }
            HStack(spacing: 10) {
                TextField("Filter names", text: $model.filter).textFieldStyle(.roundedBorder)
                if model.tab == 0 {
                    Picker("Last opened", selection: $model.age) {
                        ForEach(LastUsedFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.menu).fixedSize().studioElement("apps.age", "Last opened filter")
                }
            }
            if model.tab == 0 {
                Text("macOS does not record a date for every app.").font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    if model.tab == 2 {
                        let entries = model.leftovers.filter { model.filter.isEmpty || $0.lastPathComponent.localizedCaseInsensitiveContains(model.filter) }
                        if entries.isEmpty { Text("No matching folders").padding() }
                        ForEach(entries, id: \.self) { url in
                            HStack {
                                Image(systemName: "folder.fill").foregroundStyle(.mint)
                                Text(url.lastPathComponent).lineLimit(1)
                                Spacer()
                                Text(url.deletingLastPathComponent().lastPathComponent).foregroundStyle(.secondary)
                                reveal(url)
                            }.padding(12).background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
                        }
                    } else if model.tab == 1 {
                        updates
                    } else {
                        let entries = model.listed
                        if entries.isEmpty && !model.loading {
                            Text(model.age == .all ? "No matching apps" :
                                    "No apps match the current filters.").padding()
                        }
                        ForEach(entries) { item in appRow(item) }
                    }
                }
            }
            if !model.status.isEmpty { Text(model.status).foregroundStyle(.mint).lineLimit(2) }
        }.padding(22).frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.colorScheme, .dark).tint(.mint).onAppear { model.reload() }.onDisappear { model.batch?.cancel() }
    }
}
