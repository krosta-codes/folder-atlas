import AppKit
import SwiftUI

// The page section that removes cookies and history of chosen sites. BrowserData does the work.

struct BrowserCleaningEngine: Sendable {
    var profiles: @Sendable () -> [BrowserProfile]
    var preview: @Sendable (Set<BrowserSelection>, [BrowserProfile]) -> BrowserPreview
    var remove: @Sendable (BrowserPreview) -> [BrowserResult]
    var backups: @Sendable () -> [BrowserBackup]
    var restore: @Sendable (BrowserBackup) -> BrowserResult
    var removeExpired: @Sendable (Date) -> Int
}

@MainActor final class BrowserCleaningModel: ObservableObject {
    enum Activity { case opening, reading, removing, restoring }
    enum Sort: String, CaseIterable { case name = "Name", entries = "Most entries" }

#if HEALTH_TEST
    /// Test builds never reach a real profile or start Safari.
    static let shared = BrowserCleaningModel(
        engine: BrowserCleaningEngine(
            profiles: { [] }, preview: { _, _ in BrowserPreview(items: []) }, remove: { _ in [] }, backups: { [] },
            restore: { BrowserResult(browser: $0.browser, profileName: $0.profileName, kind: $0.kind,
                                     database: $0.original, outcome: .refused("Not available.")) },
            removeExpired: { _ in 0 }),
        openSafari: { false })
#else
    static let shared = BrowserCleaningModel(
        engine: BrowserCleaningEngine(
            profiles: { BrowserData.shared.profiles() },
            preview: { BrowserData.shared.preview($0, in: $1) },
            remove: { BrowserData.shared.remove($0) },
            backups: { BrowserData.shared.backups() },
            restore: { BrowserData.shared.restore($0) },
            removeExpired: { BrowserData.shared.removeExpired(now: $0) }),
        openSafari: {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") else { return false }
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return true
        })
#endif

    @Published private(set) var activity: Activity?
    /// Nil until the person asks to see the sites.
    @Published private(set) var profiles: [BrowserProfile]?
    @Published private(set) var profileID = ""
    @Published var filter = "" { didSet { if filter != oldValue { arrange() } } }
    @Published var sort = Sort.name { didSet { if sort != oldValue { arrange() } } }
    @Published private(set) var visible: [BrowserSite] = []
    @Published private(set) var selection: Set<BrowserSelection> = []
    @Published private(set) var preview: BrowserPreview?
    @Published private(set) var pending: BrowserPreview?
    @Published private(set) var backups: [BrowserBackup] = []
    @Published private(set) var pendingRestore: BrowserBackup?
    @Published private(set) var results: [BrowserResult] = []
    @Published var expanded: Set<String> = []
    @Published var showsBackups = false
    @Published private(set) var safariFailed = false

    /// True while files are written or deleted, so the app must not be replaced.
    var running: Bool { activity == .opening || activity == .removing || activity == .restoring }

    private let engine: BrowserCleaningEngine
    private let openSafari: () -> Bool
    private var visibleNames: Set<String> = []
    private var previewTask: Task<Void, Never>?

    init(engine: BrowserCleaningEngine, openSafari: @escaping () -> Bool) {
        self.engine = engine
        self.openSafari = openSafari
    }

    var profile: BrowserProfile? { profiles?.first { $0.id == profileID } }
    var selectedSites: Set<String> { Set(selection.map(\.site)) }
    var hiddenSelected: Int { selectedSites.subtracting(visibleNames).count }

    private nonisolated static func away<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated) { work() }.value
    }

    /// Clears out expired backups and lists the rest. No browser file is read.
    func appear() async {
        guard activity == nil else { return }
        activity = .opening
        defer { activity = nil }
        let engine = engine
        _ = await Self.away { engine.removeExpired(Date()) }
        backups = await Self.away { engine.backups() }
    }

    func show() async {
        guard activity == nil else { return }
        activity = .reading
        defer { activity = nil }
        results = []
        pendingRestore = nil
        clearSelection()
        await settle()
        await load()
    }

    private func load() async {
        let engine = engine
        let found = await Self.away { engine.profiles() }
        backups = await Self.away { engine.backups() }
        profiles = found
        if !found.contains(where: { $0.id == profileID }) { profileID = found.first?.id ?? "" }
        expanded = []
        arrange()
    }

    func choose(_ id: String) {
        guard activity == nil, id != profileID, profiles?.contains(where: { $0.id == id }) == true else { return }
        profileID = id
        expanded = []
        clearSelection()
        arrange()
    }

    private func arrange() {
        let query = filter.trimmingCharacters(in: .whitespaces)
        var sites = profile?.sites ?? []
        if !query.isEmpty {
            sites = sites.filter { site in
                site.name.localizedCaseInsensitiveContains(query)
                    || site.hosts.contains { $0.localizedCaseInsensitiveContains(query) }
            }
        }
        if sort == .entries {
            sites.sort {
                let a = ($0.cookies ?? 0) + ($0.visits ?? 0), b = ($1.cookies ?? 0) + ($1.visits ?? 0)
                return a == b ? $0.name < $1.name : a > b
            }
        } else {
            sites.sort { $0.name < $1.name }
        }
        visible = sites
        visibleNames = Set(sites.map(\.name))
    }

    func isSelected(_ site: String, _ kind: BrowserDataKind) -> Bool {
        selection.contains(BrowserSelection(profileID: profileID, site: site, kind: kind))
    }

    func select(_ site: String, _ kind: BrowserDataKind, _ on: Bool) {
        guard activity == nil else { return }
        let entry = BrowserSelection(profileID: profileID, site: site, kind: kind)
        guard on != selection.contains(entry) else { return }
        if on { selection.insert(entry) } else { selection.remove(entry) }
        updatePreview()
    }

    private func clearSelection() {
        selection = []
        preview = nil
        pending = nil
    }

    /// One preview at a time. A selection that changed meanwhile is counted again.
    private func updatePreview() {
        preview = nil
        pending = nil
        guard previewTask == nil else { return }
        previewTask = Task {
            let engine = engine
            while !selection.isEmpty {
                let chosen = selection, list = profiles ?? []
                let found = await Self.away { engine.preview(chosen, list) }
                if chosen == selection && list == profiles ?? [] {
                    preview = found
                    break
                }
            }
            previewTask = nil
        }
    }

    /// Waits until the counts for the selection are there.
    func settle() async { await previewTask?.value }

    func ask() {
        guard activity == nil, let preview, !preview.items.isEmpty else { return }
        pendingRestore = nil
        results = []
        pending = preview
    }

    func cancel() {
        pending = nil
        pendingRestore = nil
    }

    func confirmRemoval() async {
        guard activity == nil, let chosen = pending else { return }
        pending = nil
        activity = .removing
        defer { activity = nil }
        let engine = engine
        let done = await Self.away { engine.remove(chosen) }
        clearSelection()
        await load()
        results = done
        announce()
    }

    func askRestore(_ backup: BrowserBackup) {
        guard activity == nil else { return }
        pending = nil
        results = []
        pendingRestore = backup
    }

    func confirmRestore() async {
        guard activity == nil, let backup = pendingRestore else { return }
        pendingRestore = nil
        activity = .restoring
        defer { activity = nil }
        let engine = engine
        let done = await Self.away { engine.restore(backup) }
        clearSelection()
        // Sites the person never asked to see stay unread.
        if profiles != nil { await load() } else { backups = await Self.away { engine.backups() } }
        results = [done]
        announce()
    }

    func safari() { safariFailed = !openSafari() }

    private func announce() {
        let app: NSApplication? = NSApp
        guard let app else { return }
        let said = results.map { "\(Self.look($0).word). \($0.browser.name), \($0.kind.title): \($0.text)" }.joined(separator: " ")
        NSAccessibility.post(element: app, notification: .announcementRequested,
                             userInfo: [.announcement: said, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    // MARK: Words

    static func look(_ result: BrowserResult) -> (symbol: String, word: String, problem: Bool) {
        switch result.outcome {
        case .removed, .restoredBackup: ("checkmark.circle.fill", "Done", false)
        case .refused, .restored: ("info.circle.fill", "Nothing changed", false)
        case .restoreFailed: ("exclamationmark.triangle.fill", "Problem", true)
        }
    }

    static func some(_ count: Int, _ word: String, _ plural: String? = nil) -> String {
        "\(count.formatted()) \(count == 1 ? word : plural ?? word + "s")"
    }

    static func amount(_ counts: BrowserCounts) -> String {
        var parts: [String] = []
        if counts.cookies > 0 { parts.append(some(counts.cookies, "cookie")) }
        if counts.visits > 0 { parts.append(some(counts.visits, "visit")) }
        else if counts.pages > 0 { parts.append(some(counts.pages, "address", "addresses")) }
        return parts.joined(separator: " and ")
    }

    /// Nil when the site has nothing of this kind, so there is nothing to tick.
    static func label(_ site: BrowserSite, _ kind: BrowserDataKind) -> String? {
        switch kind {
        case .cookies:
            guard let cookies = site.cookies, cookies > 0 else { return nil }
            return "Cookies (\(cookies.formatted()))"
        case .history:
            guard let visits = site.visits, let pages = site.pages, visits > 0 || pages > 0 else { return nil }
            return "History (\(amount(BrowserCounts(pages: pages, visits: visits))))"
        }
    }

    var summary: String {
        let chosen = selectedSites.count
        guard chosen > 0 else { return "No sites selected" }
        let hidden = hiddenSelected
        return Self.some(chosen, "site") + " selected" + (hidden > 0 ? ", \(hidden.formatted()) hidden by the filter" : "")
    }

    var action: String {
        guard let preview, !preview.items.isEmpty else { return "Remove…" }
        return "Remove \(Self.amount(preview.totals))…"
    }
}

// MARK: - View

/// Does not scroll by itself; the page around it does.
struct BrowserCleaningSection: View {
    @ObservedObject var model: BrowserCleaningModel

    private static let surface = Color(red: 0.055, green: 0.076, blue: 0.14)

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if !model.backups.isEmpty { backupList }
            if !model.results.isEmpty { outcomes }
            sites
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Not `.task`: leaving the page must not cancel the clean up of expired backups.
        .onAppear { Task { await model.appear() } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Cookies and history by site").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            note("Remove them for the sites you pick. Quit the browser before you remove anything.")
            Button(model.profiles == nil ? "Show sites" : "Read sites again") { Task { await model.show() } }
                .buttonStyle(.borderedProminent).controlSize(.large).tint(model.profiles == nil ? .teal : .gray)
                .disabled(model.activity != nil)
                .accessibilityLabel(model.profiles == nil ? "Show sites with cookies and history" : "Read sites again")
            if model.profiles == nil { note("Nothing from your browsers is read until you press it.") }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { safariSentence; safariButton }
                VStack(alignment: .leading, spacing: 8) { safariSentence; safariButton }
            }
            if model.safariFailed { Text("Safari could not be opened.").foregroundStyle(.orange) }
        }
    }

    private var safariSentence: some View {
        Text("Safari’s data can only be managed in Safari.").foregroundStyle(.secondary)
    }

    private var safariButton: some View { Button("Open Safari") { model.safari() } }

    private func note(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 480, alignment: .leading)
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }

    // MARK: Sites

    @ViewBuilder private var sites: some View {
        if model.activity == .removing {
            progress("Removing…")
        } else if model.activity == .reading {
            progress("Reading sites…")
        } else if let profiles = model.profiles {
            if profiles.isEmpty {
                panel {
                    Text("No browser found").font(.headline).accessibilityAddTraits(.isHeader)
                    note("There is no cookie or history file from Chrome, Dia, Edge, Brave, Arc, Vivaldi, Chromium or Firefox.")
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    profileChoice(profiles)
                    if let chosen = model.pending { confirmation(chosen) } else if let profile = model.profile { list(profile) }
                }
            }
        }
    }

    @ViewBuilder private func profileChoice(_ profiles: [BrowserProfile]) -> some View {
        if profiles.count > 1 {
            Picker("Browser profile", selection: Binding(get: { model.profileID }, set: { model.choose($0) })) {
                ForEach(profiles) { Text("\($0.browser.name), \($0.folderName)").tag($0.id) }
            }
            .frame(maxWidth: 380, alignment: .leading).disabled(model.activity != nil || model.pending != nil)
        } else if let only = profiles.first {
            Text("\(only.browser.name), \(only.folderName)").font(.headline).accessibilityAddTraits(.isHeader)
        }
    }

    @ViewBuilder private func list(_ profile: BrowserProfile) -> some View {
        ForEach(profile.problems, id: \.self) { problem in
            Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if profile.sites.isEmpty {
            if profile.problems.isEmpty { note("No cookies or history in this profile.") }
        } else {
            LazyVStack(alignment: .leading, spacing: 8, pinnedViews: .sectionHeaders) {
                Section {
                    if model.visible.isEmpty { note("No site matches.") }
                    ForEach(model.visible) { row($0, in: profile) }
                } header: { controls }
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { search.frame(minWidth: 200, maxWidth: 300); Spacer(); order }
                VStack(alignment: .leading, spacing: 8) { search; order }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { summary; Spacer(); removeButton }
                VStack(alignment: .leading, spacing: 8) { summary; removeButton }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        // Opaque, because rows scroll under it.
        .background(Self.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.14)))
    }

    private var search: some View {
        TextField("Search sites", text: $model.filter).textFieldStyle(.roundedBorder).accessibilityLabel("Search sites")
    }

    private var order: some View {
        Picker("Sort by", selection: $model.sort) {
            ForEach(BrowserCleaningModel.Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).fixedSize()
    }

    private var summary: some View {
        Text(model.summary).fixedSize(horizontal: false, vertical: true)
    }

    private var removeButton: some View {
        Button(model.action) { model.ask() }.buttonStyle(.borderedProminent).tint(.teal)
            .disabled(model.activity != nil || model.preview?.items.isEmpty != false)
    }

    private func row(_ site: BrowserSite, in profile: BrowserProfile) -> some View {
        let open = model.expanded.contains(site.name)
        return VStack(alignment: .leading, spacing: 7) {
            Text(site.name).fontWeight(.semibold).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                .help(site.name)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) { choices(site) }
                VStack(alignment: .leading, spacing: 6) { choices(site) }
            }
            if site.hosts.count > 1 {
                Button {
                    if open { model.expanded.remove(site.name) } else { model.expanded.insert(site.name) }
                } label: {
                    Label("\(site.hosts.count.formatted()) hosts", systemImage: open ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(AtlasPress()).font(.callout).foregroundStyle(.secondary)
                .accessibilityLabel("\(open ? "Hide" : "Show") the \(site.hosts.count) hosts of \(site.name)")
                if open {
                    Text(site.hosts.joined(separator: "\n")).font(.callout).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func choices(_ site: BrowserSite) -> some View {
        ForEach(BrowserDataKind.allCases, id: \.self) { kind in
            if let label = BrowserCleaningModel.label(site, kind) {
                Toggle(label, isOn: Binding(get: { model.isSelected(site.name, kind) },
                                            set: { model.select(site.name, kind, $0) }))
                    .toggleStyle(.checkbox).tint(.teal).fixedSize()
                    .accessibilityLabel("\(label) of \(site.name)")
            } else if kind == .cookies ? site.cookies == nil : site.visits == nil {
                Text("\(kind.title): Not available").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Questions

    private func confirmation(_ preview: BrowserPreview) -> some View {
        let names = Set(preview.items.flatMap(\.sites)).sorted()
        let browser = preview.items.first?.browser.name ?? "the browser"
        let place = preview.items.first.map { "\($0.browser.name), profile \($0.profileName)" } ?? browser
        let amount = BrowserCleaningModel.amount(preview.totals)
        return panel {
            Text("Remove from \(place)?").font(.headline).accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)
            Text("\(amount) of \(BrowserCleaningModel.some(names.count, "site")). \(browser) has to be closed.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(names.prefix(8), id: \.self) { Text($0).lineLimit(1).truncationMode(.middle) }
                if names.count > 8 { Text("and \((names.count - 8).formatted()) more").foregroundStyle(.secondary) }
            }.padding(.leading, 10)
            if preview.totals.cookies > 0 { note(BrowserNotes.cookies) }
            if preview.totals.pages > 0 || preview.totals.visits > 0 { note(BrowserNotes.history) }
            note(BrowserNotes.backup)
            DisclosureGroup("What stays") {
                VStack(alignment: .leading, spacing: 6) { ForEach(BrowserNotes.kept, id: \.self) { note($0) } }
                    .padding(.top, 6)
            }.frame(maxWidth: 480, alignment: .leading)
            buttons("Remove \(amount)") { await model.confirmRemoval() }
        }
        .accessibilityLabel("Confirm removal from \(place)")
    }

    private func buttons(_ title: String, _ run: @escaping @MainActor () async -> Void) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { pair(title, run) }
            VStack(alignment: .leading, spacing: 8) { pair(title, run) }
        }
    }

    @ViewBuilder private func pair(_ title: String, _ run: @escaping @MainActor () async -> Void) -> some View {
        Button("Cancel", role: .cancel) { model.cancel() }
        Button(title) { Task { await run() } }.buttonStyle(.borderedProminent).tint(.teal).disabled(model.activity != nil)
    }

    private func panel(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .atlasPanel()
            .accessibilityElement(children: .contain)
    }

    // MARK: Results

    private var outcomes: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(model.results) { result in
                let look = BrowserCleaningModel.look(result)
                panel {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Group {
                            if result.succeeded && !look.problem { Image(systemName: look.symbol).atlasCelebrate() }
                            else { Image(systemName: look.symbol) }
                        }.accessibilityHidden(true)
                            .foregroundStyle(look.problem ? Color.orange : result.succeeded ? .mint : .secondary)
                        Text("\(look.word): \(result.kind.title), \(result.browser.name), \(result.profileName)")
                            .font(.headline).accessibilityAddTraits(.isHeader)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(result.text).textSelection(.enabled).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 480, alignment: .leading)
                }
            }
        }
    }

    // MARK: Backups

    private var backupList: some View {
        panel {
            HStack {
                Text("Backups").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if model.pendingRestore == nil {
                    Button(model.showsBackups ? "Hide" : "Show \(BrowserCleaningModel.some(model.backups.count, "backup"))") {
                        model.showsBackups.toggle()
                    }.accessibilityLabel(model.showsBackups ? "Hide backups" : "Show \(model.backups.count) backups")
                }
            }
            note("Made before each change and kept for 7 days.")
            if model.activity == .restoring { progress("Restoring…") }
            // An open question stays visible.
            if model.showsBackups || model.pendingRestore != nil { ForEach(model.backups) { backup($0) } }
        }
    }

    private func backup(_ backup: BrowserBackup) -> some View {
        let date = backup.date.formatted(date: .abbreviated, time: .shortened)
        // A backup without sites was made by a restore.
        let what = backup.sites == 0 ? "State saved before a restore" : BrowserCleaningModel.some(backup.sites, "site")
        let place = "\(backup.browser.name), \(backup.profileName)"
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(backup.kind.title), \(place)").fontWeight(.semibold)
                    Text("\(date). \(what)").font(.callout).foregroundStyle(.secondary)
                }.fixedSize(horizontal: false, vertical: true).accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                if model.pendingRestore != backup {
                    Button("Restore…") { model.askRestore(backup) }.disabled(model.activity != nil)
                        .accessibilityLabel("Restore \(backup.kind.title) of \(place) from \(date)")
                }
            }
            if model.pendingRestore == backup {
                Text("Restore the whole \(backup.kind.title.lowercased()) file of \(place)?").fontWeight(.semibold)
                    .fixedSize(horizontal: false, vertical: true)
                note("The whole file goes back to how it was on \(date). "
                     + (backup.kind == .history ? "Later browsing in it is lost. " : "Later browsing, including newer sign-ins, is lost in it. ")
                     + "The current state is backed up first. \(backup.browser.name) has to be closed.")
                buttons("Restore \(backup.kind.title.lowercased()) of \(backup.browser.name)") { await model.confirmRestore() }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }
}
