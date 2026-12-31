import AppKit
import SwiftUI

// The Browser Care page. BrowserCare and BrowserCareLink talk to the browser. The app listens only while
// this page is on screen, and tab titles and addresses live no longer than that.

struct BrowserCarePageEngine: Sendable {
    var start: @Sendable () throws -> Void
    var stop: @Sendable () -> Void
    var states: @Sendable () -> AsyncStream<BrowserCareState>
    var list: @Sendable () async throws -> BrowserCareTabList
    var close: @Sendable ([BrowserCareTarget]) async throws -> BrowserCareAction
    var suspend: @Sendable ([BrowserCareTarget]) async throws -> BrowserCareAction
    var hostState: @Sendable (BrowserCareBrowser) -> BrowserCareHostState
    var install: @Sendable (BrowserCareBrowser) throws -> BrowserCareHostState
    var remove: @Sendable (BrowserCareBrowser) throws -> BrowserCareHostState
    var usage: @Sendable (BrowserCareBrowser) async -> BrowserCareUsage?
    var revealExtension: @MainActor @Sendable () -> Bool
    var extensionPresent: @Sendable () -> Bool
    /// Puts the extensions address or the extension folder's path on the clipboard.
    var copy: @MainActor @Sendable (BrowserCareCopy) -> Bool
}

extension BrowserCareBrowser {
    /// The one chosen before, else the Mac's default browser, else one that is here.
    static func first(saved: String?, standard: String?, here: [BrowserCareBrowser]) -> BrowserCareBrowser {
        saved.flatMap(BrowserCareBrowser.init(rawValue:)) ?? allCases.first { $0.appFile == standard } ?? here.first ?? .chrome
    }
}

enum BrowserCareCopy: Equatable, Sendable { case address, folderPath }

enum BrowserCareWords {
    /// Dia keeps extension buttons out of sight; its menu bar always lists them.
    static func click(_ browser: BrowserCareBrowser) -> String {
        browser == .dia ? "In Dia, choose Extensions > Folder Atlas Browser Care in the menu bar"
            : "Click the Folder Atlas button in Chrome"
    }

    static func clickStep(_ browser: BrowserCareBrowser) -> String {
        browser == .dia
            ? "With this page open, go to Dia and choose Extensions > Folder Atlas Browser Care in the menu bar at the top of the screen."
            : "With this page open, click the Folder Atlas button in Chrome's toolbar. If you do not see it, open the extensions menu there (puzzle piece) and pin Folder Atlas Browser Care."
    }

    static func place(_ browser: BrowserCareBrowser) -> String {
        browser == .dia ? "of Chrome if there is one, because Dia looks there first, else of Dia" : "of Chrome"
    }

    static let extensionsAddress = "chrome://extensions"
    static let facts = "Private windows never appear. Tab titles and addresses stay in memory only and are dropped when you leave. The browser gives no memory or CPU per tab, only its total."

    static func some(_ count: Int, _ word: String) -> String {
        "\(count.formatted()) \(count == 1 ? word : word + "s")"
    }

    /// Host and path, without scheme and without a "name@" part that could pass for the host.
    static func address(_ url: String) -> String {
        var text = Substring(BrowserCareText.plain(url))
        var scheme = ""
        if let mark = text.range(of: "://") {
            let name = text[..<mark.lowerBound].lowercased()
            if name != "http" && name != "https" { scheme = name + "://" }
            text = text[mark.upperBound...]
            let end = text.firstIndex { "/?#".contains($0) } ?? text.endIndex
            if let at = text[..<end].lastIndex(of: "@") { text = text[text.index(after: at)...] }
        }
        if text.hasSuffix("/"), text.firstIndex(of: "/") == text.index(before: text.endIndex) { text = text.dropLast() }
        return scheme + text
    }

    static func lastUsed(_ date: Date?, now: Date) -> String {
        guard let date else { return "Last used: unknown" }
        let calendar = Calendar.current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                           to: calendar.startOfDay(for: now)).day ?? 0
        if days <= 0 { return "Last used today" }
        return days == 1 ? "Last used yesterday" : "Last used \(days.formatted()) days ago"
    }
}

/// One tab with everything the list shows and sorts by.
struct BrowserCareEntry: Identifiable, Sendable {
    var tab: BrowserCareTab
    /// 1 for the first window the browser listed.
    var window: Int
    var title: String
    var address: String
    var lastUsed: String
    /// Only with a known date: unknown is never unused.
    var unused: Bool
    var duplicate = false
    /// The copy of a duplicate address that "Select duplicates" leaves alone.
    var kept = false

    var id: Int { tab.tab }
    /// Never ticked by a button.
    var protected: Bool { tab.active || tab.pinned || tab.audible }

    static let unusedAfter: TimeInterval = 7 * 86_400

    /// In window order: windows as first listed, tabs by their position.
    static func list(_ tabs: [BrowserCareTab], now: Date) -> [BrowserCareEntry] {
        var windows: [Int: Int] = [:]
        for tab in tabs where windows[tab.window] == nil { windows[tab.window] = windows.count + 1 }
        var entries = tabs.map { tab in
            let title = BrowserCareText.plain(tab.title).trimmingCharacters(in: .whitespaces)
            return BrowserCareEntry(tab: tab, window: windows[tab.window]!, title: title.isEmpty ? "Untitled" : title,
                                    address: BrowserCareWords.address(tab.url),
                                    lastUsed: BrowserCareWords.lastUsed(tab.lastAccessed, now: now),
                                    unused: tab.lastAccessed.map { now.timeIntervalSince($0) > unusedAfter } ?? false)
        }
        entries.sort { ($0.window, $0.tab.index, $0.id) < ($1.window, $1.tab.index, $1.id) }
        var copies: [String: [Int]] = [:]
        for (position, entry) in entries.enumerated() where !entry.tab.addressIsCut && !entry.tab.url.isEmpty {
            copies[entry.tab.url, default: []].append(position)
        }
        for positions in copies.values where positions.count > 1 {
            // Active, then pinned, then sounding, then most recently used, then first in order.
            var best = positions[0]
            for position in positions.dropFirst() where rank(entries[best]) < rank(entries[position]) { best = position }
            for position in positions { entries[position].duplicate = true }
            entries[best].kept = true
        }
        return entries
    }

    private static func rank(_ entry: BrowserCareEntry) -> (Int, Int, Int, Double) {
        (entry.tab.active ? 1 : 0, entry.tab.pinned ? 1 : 0, entry.tab.audible ? 1 : 0,
         entry.tab.lastAccessed?.timeIntervalSince1970 ?? 0)
    }
}

enum BrowserCareActionKind: Equatable, Sendable { case close, suspend }

/// What a confirmed close or suspend will send.
struct BrowserCareQuestion: Sendable {
    var kind: BrowserCareActionKind
    var targets: [BrowserCareTarget]
    var titles: [String]
    var windows: Int
    /// Windows with every listed tab selected.
    var wholeWindows: Int
    var active: Int
    var pinned: Int
    var audible: Int
    /// Tabs that are at least one of the three.
    var sensitive: Int
    var hidden: Int
    var truncated: Bool

    var heading: String {
        let verb = kind == .close ? "Close" : "Suspend"
        return "\(verb) \(BrowserCareWords.some(targets.count, "tab")) in \(BrowserCareWords.some(windows, "window"))?"
    }

    var button: String { "\(kind == .close ? "Close" : "Suspend") \(BrowserCareWords.some(targets.count, "tab"))" }

    var warning: String? {
        guard sensitive > 0 else { return nil }
        let parts = [(active, "active"), (pinned, "pinned"), (audible, "playing sound")]
            .filter { $0.0 > 0 }.map { "\($0.0.formatted()) \($0.1)" }
        return "\(sensitive.formatted()) of these tabs \(sensitive == 1 ? "is" : "are") active, pinned or playing sound (\(parts.joined(separator: ", ")))."
    }

    var consequences: [String] {
        var lines: [String] = []
        switch kind {
        case .close:
            lines.append("Text typed into a page and not sent can be lost.")
            lines.append("Cmd+Shift+T in the browser reopens closed tabs.")
            if wholeWindows > 0 {
                let count = BrowserCareWords.some(wholeWindows, "window")
                if truncated {
                    lines.append("Every listed tab of \(count) is selected. Unless it has tabs that are not listed, \(wholeWindows == 1 ? "that window closes" : "those windows close") too.")
                } else {
                    lines.append("Every tab of \(count) is selected, so \(wholeWindows == 1 ? "that window closes" : "those windows close") too.")
                }
            }
        case .suspend:
            lines.append("Suspending frees memory. The tab stays, and its page loads again when you open it.")
            lines.append("Text typed into a page and not sent can be lost.")
            lines.append("Active tabs are not suspended.")
        }
        if hidden > 0 { lines.append("\(BrowserCareWords.some(hidden, "selected tab")) \(hidden == 1 ? "is" : "are") hidden by the filter and included.") }
        return lines
    }
}

/// The sum of one run.
struct BrowserCareOutcomeSummary: Equatable, Sendable {
    var kind: BrowserCareActionKind
    var counts: [BrowserCareOutcome: Int] = [:]
    /// Set when the run ended with an error instead of results.
    var problem: String?

    func count(_ outcome: BrowserCareOutcome) -> Int { counts[outcome] ?? 0 }
    private var total: Int { counts.values.reduce(0, +) }
    var allDone: Bool { problem == nil && total > 0 && count(.done) == total }

    var title: String {
        if count(.notKnown) > 0 { return "Check in the browser" }
        if allDone { return "Done" }
        if count(.done) > 0 { return "Partly done" }
        return kind == .close ? "Nothing closed" : "Nothing suspended"
    }

    var lines: [String] {
        func line(_ outcome: BrowserCareOutcome, _ one: String, _ many: String) -> String? {
            let number = count(outcome)
            return number == 0 ? nil : "\(BrowserCareWords.some(number, "tab")) \(number == 1 ? one : many)"
        }
        let done = kind == .close ? "closed." : "suspended."
        let verb = kind == .close ? "close" : "suspend"
        return [
            line(.done, "was " + done, "were " + done),
            line(.missing, "was already gone.", "were already gone."),
            line(.changed, "now shows another address and was left alone.", "now show another address and were left alone."),
            line(.active, "is active, so it was not suspended.", "are active, so they were not suspended."),
            line(.failed, "failed: the browser could not \(verb) it.", "failed: the browser could not \(verb) them."),
            line(.notKnown, "got no answer. It may or may not be \(done)", "got no answer. They may or may not be \(done)"),
            line(.notSent, "was not sent, so nothing happened to it.", "were not sent, so nothing happened to them."),
            problem,
        ].compactMap { $0 }
    }
}

enum BrowserCareSetupQuestion: Equatable, Sendable { case connect, disconnect }

enum BrowserCareRowItem: Identifiable, Sendable {
    case window(number: Int, count: Int)
    case tab(BrowserCareEntry)

    var id: Int {
        switch self {
        case .window(let number, _): -number
        case .tab(let entry): entry.id
        }
    }
}

// MARK: - Model

@MainActor final class BrowserCarePageModel: ObservableObject {
    enum Activity: Sendable { case closing, suspending, writing }
    enum Filter: CaseIterable { case all, unused, duplicates, suspended }
    enum Sort: String, CaseIterable {
        case window = "Window order", unused = "Longest unused", title = "Title", site = "Site"
    }

#if HEALTH_TEST
    /// Test builds never reach a browser, a socket or another app.
    static let shared = BrowserCarePageModel(engine: BrowserCarePageEngine(
        start: { throw BrowserCareError.unavailable }, stop: {}, states: { AsyncStream { $0.finish() } },
        list: { throw BrowserCareError.notConnected }, close: { _ in throw BrowserCareError.notConnected },
        suspend: { _ in throw BrowserCareError.notConnected }, hostState: { _ in .browserMissing },
        install: { _ in throw BrowserCareHostError.unavailable }, remove: { _ in throw BrowserCareHostError.unavailable },
        usage: { _ in nil }, revealExtension: { false }, extensionPresent: { false }, copy: { _ in false }))
#else
    static let shared = BrowserCarePageModel(engine: BrowserCarePageEngine(
        start: { try BrowserCareEngine.shared.start() },
        stop: { BrowserCareEngine.shared.stop() },
        states: { BrowserCareEngine.shared.states() },
        list: { try await BrowserCareEngine.shared.list() },
        close: { try await BrowserCareEngine.shared.close($0) },
        suspend: { try await BrowserCareEngine.shared.suspend($0) },
        hostState: { BrowserCareHostManifest.real($0).state() },
        install: { try BrowserCareHostManifest.real($0).install() },
        remove: { try BrowserCareHostManifest.real($0).remove() },
        usage: { await BrowserCareUsage.measure($0) },
        revealExtension: {
            guard let folder = extensionFolder, FileManager.default.fileExists(atPath: folder.path) else { return false }
            NSWorkspace.shared.activateFileViewerSelecting([folder])
            return true
        },
        extensionPresent: {
            extensionFolder.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) } ?? false
        },
        copy: { what in
            guard let text = what == .address ? BrowserCareWords.extensionsAddress : extensionFolder?.path else { return false }
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(text, forType: .string)
        }), browser: BrowserCareBrowser.first(
            saved: UserDefaults.standard.string(forKey: "browserCareBrowser"),
            standard: URL(string: "https://example.com").flatMap(NSWorkspace.shared.urlForApplication(toOpen:))?.lastPathComponent,
            here: BrowserCareBrowser.allCases.filter { BrowserCareHostManifest.real($0).state() != .browserMissing }),
        remember: { UserDefaults.standard.set($0.rawValue, forKey: "browserCareBrowser") })

    nonisolated private static var extensionFolder: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("browser-care", isDirectory: true)
    }
#endif

    @Published private(set) var state = BrowserCareState.stopped
    @Published private(set) var browser: BrowserCareBrowser
    @Published private(set) var host = BrowserCareHostState.absent
    @Published private(set) var extensionHere = true
    @Published private(set) var startProblem: String?
    /// Nil until a list was read from the present connection.
    @Published private(set) var entries: [BrowserCareEntry]?
    @Published private(set) var visible: [BrowserCareEntry] = []
    @Published private(set) var rows: [BrowserCareRowItem] = []
    @Published private(set) var truncated = false
    @Published private(set) var reading = false
    @Published var search = "" { didSet { if search != oldValue { arrange() } } }
    @Published var filter = Filter.all { didSet { if filter != oldValue { arrange() } } }
    @Published var sort = Sort.window { didSet { if sort != oldValue { arrange() } } }
    /// Tab id to the address it had when ticked.
    @Published private(set) var selection: [Int: String] = [:] { didSet { spares.formIntersection(selection.keys) } }
    @Published private(set) var question: BrowserCareQuestion?
    @Published private(set) var setupQuestion: BrowserCareSetupQuestion?
    @Published private(set) var outcome: BrowserCareOutcomeSummary?
    @Published private(set) var activity: Activity?
    @Published private(set) var note: String?
    @Published private(set) var measuring = false
    /// Outer nil: not measured. Inner nil: not available.
    @Published private(set) var usage: BrowserCareUsage??

    /// True while tabs are closed or suspended or the connection file is changed, so the app must not be replaced.
    var running: Bool { activity != nil }
    var connected: Bool { if case .connected = state { true } else { false } }
    private(set) var listening = false

    private let engine: BrowserCarePageEngine
    private let now: () -> Date
    private let remember: (BrowserCareBrowser) -> Void
    private var appeared = false
    private var windowShown = true
    /// Counts connections and visits; an answer from an earlier one is dropped.
    private var generation = 0
    private var watch: Task<Void, Never>?
    private var visibleIDs: Set<Int> = []
    /// Ticked only by "Select duplicates", so the tick holds as long as another copy is kept.
    private var spares: Set<Int> = []
    private(set) var filterCounts: [Filter: Int] = [:]
    private(set) var windowCount = 0

    init(engine: BrowserCarePageEngine, browser: BrowserCareBrowser = .chrome,
         remember: @escaping (BrowserCareBrowser) -> Void = { _ in }, now: @escaping () -> Date = { Date() }) {
        self.engine = engine
        self.browser = browser
        self.remember = remember
        self.now = now
    }

    /// Only before a connection, so the page never names another browser than the one it lists.
    func choose(_ new: BrowserCareBrowser) {
        guard new != browser, activity == nil, !connected else { return }
        browser = new
        remember(new)
        note = nil
        outcome = nil
        setupQuestion = nil
        recheck()
    }

    // MARK: Visibility

    func appear() {
        appeared = true
        update()
    }

    func disappear() {
        appeared = false
        update()
    }

    /// False while the window is closed or miniaturized or the app is hidden.
    func setWindowShown(_ shown: Bool) {
        let was = windowShown
        windowShown = shown
        update()
        // The person may have been away changing the browser or the file.
        if shown, was, listening { recheck() }
    }

    private func update() {
        let wanted = appeared && windowShown
        guard wanted != listening else { return }
        if wanted { begin() } else { end() }
    }

    private func begin() {
        listening = true
        note = nil
        recheck()
        do {
            try engine.start()
            startProblem = nil
            let stream = engine.states()
            watch = Task { [weak self] in
                for await state in stream {
                    guard let self, !Task.isCancelled, self.listening else { return }
                    self.changed(state)
                }
            }
        } catch {
            startProblem = Self.startProblem(error)
        }
    }

    private func end() {
        listening = false
        watch?.cancel()
        watch = nil
        engine.stop()
        state = .stopped
        forget()
        note = nil
        search = ""
        filter = .all
    }

    func retry() {
        guard listening, startProblem != nil else { return }
        listening = false
        begin()
    }

    private static func startProblem(_ error: Error) -> String {
        switch error as? BrowserCareSocketError {
        case .inUse: "Another copy of Folder Atlas is already listening. Close Browser Care there, then try again."
        case .folder, .occupied, .pathTooLong: "The private folder for the connection is not safe to use, so Folder Atlas does not listen."
        default: "Folder Atlas could not start listening for the browser."
        }
    }

    func recheck() {
        let found = engine.hostState(browser), present = engine.extensionPresent()
        if found != host { host = found }
        if present != extensionHere { extensionHere = present }
    }

    private func changed(_ new: BrowserCareState) {
        let was = connected
        state = new
        if case .connected(let version) = new {
            forget()
            recheck()
            announce("Connected to \(browser.name), extension \(version).")
            Task { await refresh() }
        } else if was {
            forget()
            note = "The connection to \(browser.name) ended, and the tab list was dropped. \(BrowserCareWords.click(browser)) to connect again."
            announce(note!)
        }
    }

    /// Drops everything that came from a connection. The summary of a finished run stays.
    private func forget() {
        generation += 1
        dropList()
        usage = nil
        measuring = false
        reading = false
        setupQuestion = nil
    }

    private func dropList() {
        entries = nil
        truncated = false
        selection = [:]
        question = nil
        arrange()
    }

    // MARK: List

    func refresh() async {
        guard listening, connected, activity == nil, !reading else { return }
        reading = true
        note = nil
        let number = generation
        do {
            let list = try await engine.list()
            guard number == generation else { return }
            take(list)
        } catch {
            guard number == generation else { return }
            note = entries == nil ? "The tab list could not be read. Press Refresh to try again."
                : "The tab list could not be read again. This is the list from before."
            announce(note!)
        }
        reading = false
    }

    private func take(_ list: BrowserCareTabList) {
        let found = BrowserCareEntry.list(list.tabs, now: now())
        // A cut address does not say whether the tab still shows the same page.
        let addresses = Dictionary(found.filter { !$0.tab.addressIsCut }.map { ($0.id, $0.tab.url) },
                                   uniquingKeysWith: { a, _ in a })
        let lost = lostSpares(in: found)
        selection = selection.filter { addresses[$0.key] == $0.value && !lost.contains($0.key) }
        entries = found
        truncated = list.truncated
        question = nil
        arrange()
    }

    /// Spare copies that are no longer spare: the other copy is gone, or this one is now the kept one.
    private func lostSpares(in found: [BrowserCareEntry]) -> Set<Int> {
        spares.subtracting(found.filter { $0.duplicate && !$0.kept }.map(\.id))
    }

    private func arrange() {
        let all = entries ?? []
        filterCounts = [.all: all.count, .unused: all.count { $0.unused }, .duplicates: all.count { $0.duplicate },
                        .suspended: all.count { $0.tab.discarded }]
        windowCount = all.map(\.window).max() ?? 0
        let query = search.trimmingCharacters(in: .whitespaces)
        var list = all.filter { entry in
            switch filter {
            case .all: true
            case .unused: entry.unused
            case .duplicates: entry.duplicate
            case .suspended: entry.tab.discarded
            }
        }
        if !query.isEmpty {
            list = list.filter {
                $0.title.localizedCaseInsensitiveContains(query) || $0.tab.displayURL.localizedCaseInsensitiveContains(query)
            }
        }
        switch sort {
        case .window: break
        case .unused:
            // A tab without a date is not known to be old, so it comes last.
            list.sort {
                let a = $0.tab.lastAccessed ?? .distantFuture, b = $1.tab.lastAccessed ?? .distantFuture
                return a != b ? a < b : $0.id < $1.id
            }
        case .title:
            list.sort {
                let order = $0.title.localizedStandardCompare($1.title)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        case .site:
            list.sort {
                let order = $0.address.localizedStandardCompare($1.address)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }
        visible = list
        visibleIDs = Set(list.map(\.id))
        if sort == .window {
            var counts: [Int: Int] = [:]
            for entry in list { counts[entry.window, default: 0] += 1 }
            var items: [BrowserCareRowItem] = []
            var last = 0
            for entry in list {
                if entry.window != last {
                    last = entry.window
                    items.append(.window(number: last, count: counts[last]!))
                }
                items.append(.tab(entry))
            }
            rows = items
        } else {
            rows = list.map { .tab($0) }
        }
    }

    // MARK: Selection

    private var choosable: Bool { activity == nil && question == nil }

    func select(_ id: Int, _ on: Bool) {
        guard choosable, let entry = entries?.first(where: { $0.id == id }) else { return }
        spares.remove(id)
        selection[id] = on ? entry.tab.url : nil
    }

    /// Ticks the spare copies in the list below and unticks the copy that is kept.
    func selectDuplicates() {
        guard choosable else { return }
        var next = selection, added: Set<Int> = []
        for entry in visible where entry.duplicate {
            if entry.kept {
                next[entry.id] = nil
            } else if !entry.protected, next[entry.id] == nil {
                next[entry.id] = entry.tab.url
                added.insert(entry.id)
            }
        }
        selection = next
        spares.formUnion(added)
        announce(selectionSummary)
    }

    func selectUnused() {
        guard choosable else { return }
        var next = selection
        for entry in visible where entry.unused && !entry.protected {
            next[entry.id] = entry.tab.url
            spares.remove(entry.id)
        }
        selection = next
        announce(selectionSummary)
    }

    func clearSelection() {
        guard choosable else { return }
        selection = [:]
    }

    var hiddenSelected: Int { selection.keys.count { !visibleIDs.contains($0) } }

    var selectionSummary: String {
        guard !selection.isEmpty else { return "No tabs selected" }
        let hidden = hiddenSelected
        return BrowserCareWords.some(selection.count, "tab") + " selected"
            + (hidden > 0 ? ", \(hidden.formatted()) hidden by the filter" : "")
    }

    // MARK: Close and suspend

    func ask(_ kind: BrowserCareActionKind) {
        guard activity == nil, connected, !reading, let entries, !selection.isEmpty else { return }
        let chosen = entries.filter { selection[$0.id] != nil }
        guard !chosen.isEmpty else { return }
        var tabs: [Int: Int] = [:], picked: [Int: Int] = [:]
        for entry in entries { tabs[entry.window, default: 0] += 1 }
        for entry in chosen { picked[entry.window, default: 0] += 1 }
        outcome = nil
        note = nil
        question = BrowserCareQuestion(
            kind: kind, targets: chosen.map(\.tab.target), titles: chosen.map(\.title), windows: picked.count,
            wholeWindows: picked.count { tabs[$0.key] == $0.value },
            active: chosen.count { $0.tab.active }, pinned: chosen.count { $0.tab.pinned },
            audible: chosen.count { $0.tab.audible }, sensitive: chosen.count { $0.protected },
            hidden: hiddenSelected, truncated: truncated)
    }

    func cancel() {
        question = nil
        setupQuestion = nil
    }

    func confirm() async {
        guard activity == nil, connected, let asked = question else { return }
        question = nil
        activity = asked.kind == .close ? .closing : .suspending
        let number = generation
        var summary = BrowserCareOutcomeSummary(kind: asked.kind)
        var fresh: BrowserCareTabList?
        var ran = true
        do {
            if asked.kind == .close, !spares.isEmpty {
                // The list may be old, and a spare copy may be the last one by now.
                guard let list = try? await engine.list(), number == generation else { throw BrowserCareError.notConnected }
                if !lostSpares(in: BrowserCareEntry.list(list.tabs, now: now())).isEmpty {
                    activity = nil
                    take(list)
                    note = "\(browser.name) changed since the list was read, and at least one selected tab may be the last copy of its page. So nothing was closed. The list is up to date again."
                    announce(note!)
                    return
                }
            }
            let action = asked.kind == .close ? try await engine.close(asked.targets)
                : try await engine.suspend(asked.targets)
            for result in action.results { summary.counts[result.outcome, default: 0] += 1 }
            // A tab without a result is not known to be done.
            let missing = asked.targets.count - action.results.count
            if missing > 0 { summary.counts[.notKnown, default: 0] += missing }
            fresh = action.list
        } catch {
            ran = false
            switch error as? BrowserCareError {
            case .notConnected, .busy, .tooMany, .unavailable, .extensionFailed:
                summary.counts[.notSent] = asked.targets.count
                if case .extensionFailed = error as? BrowserCareError { summary.problem = "The extension refused the request." }
            default:
                summary.counts[.notKnown] = asked.targets.count
            }
        }
        outcome = summary
        selection = [:]
        activity = nil
        announce(([summary.title] + summary.lines).joined(separator: ". "))
        if number == generation {
            if let fresh {
                take(fresh)
            } else if ran {
                dropList()
            }
        } else if connected, entries == nil {
            // A new connection arrived during the run.
            await refresh()
        }
    }

    func dismissOutcome() { outcome = nil }

    // MARK: Connection file

    func askConnect() {
        recheck()
        guard activity == nil, host == .absent || host == .elsewhere else { return }
        note = nil
        setupQuestion = .connect
    }

    func askDisconnect() {
        recheck()
        guard activity == nil, host == .current || host == .elsewhere else { return }
        note = nil
        setupQuestion = .disconnect
    }

    func confirmSetup() async {
        guard activity == nil, let asked = setupQuestion else { return }
        setupQuestion = nil
        activity = .writing
        let engine = engine, browser = browser
        let failure: Error? = await Task.detached {
            do {
                _ = try asked == .connect ? engine.install(browser) : engine.remove(browser)
                return nil
            } catch { return error }
        }.value
        activity = nil
        recheck()
        if let failure {
            if case .refused = failure as? BrowserCareHostError {
                note = "The file was left alone, because it is not one Folder Atlas may change."
            } else {
                note = asked == .connect ? "The connection file could not be written." : "The connection file could not be removed."
            }
        } else if asked == .disconnect {
            // Removing the file does not end a running connection, so start listening afresh.
            if listening {
                end()
                update()
            }
            note = "The connection file was removed. Now remove Folder Atlas Browser Care in \(browser.name) yourself, at chrome://extensions."
        }
        if let note { announce(note) } else { announce("The connection file is in place.") }
    }

    // MARK: The browser's total and the extension folder

    func measure() async {
        guard connected, !measuring else { return }
        measuring = true
        let number = generation
        let found = await engine.usage(browser)
        guard number == generation else { return }
        usage = .some(found)
        measuring = false
        announce(usageText)
    }

    var usageText: String {
        guard let usage else { return measuring ? "\(browser.name)'s total: measuring…" : "\(browser.name)'s total: not measured" }
        guard let usage else { return "\(browser.name)'s total: Not available" }
        let cpu = usage.cpuPercent.map { "CPU \($0.formatted(.number.precision(.fractionLength(0))))% of one core" }
            ?? "CPU Not available"
        return "\(browser.name)'s total: \(Int64(clamping: usage.memory).formatted(.byteCount(style: .memory))) memory, \(cpu)"
    }

    func revealExtension() {
        note = engine.revealExtension() ? nil : "The extension folder could not be shown."
    }

    func copy(_ what: BrowserCareCopy) {
        if engine.copy(what) {
            note = what == .address ? "Address copied. Paste it into \(browser.name)'s address bar."
                : "Folder path copied."
        } else {
            note = "It could not be copied."
        }
        announce(note!)
    }

    private func announce(_ text: String) {
        let app: NSApplication? = NSApp
        guard let app else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

// MARK: - Window

/// Says whether the page's window can be seen at all. Another app's window in front does not count:
/// the person has to click in the browser while this page is open. Notifications only, no timer.
struct BrowserCareWindowWatch: NSViewRepresentable {
    var change: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> BrowserCareWindowView { BrowserCareWindowView(change: change) }
    func updateNSView(_ view: BrowserCareWindowView, context: Context) { view.change = change }
}

final class BrowserCareWindowView: NSView {
    var change: @MainActor (Bool) -> Void

    init(change: @escaping @MainActor (Bool) -> Void) {
        self.change = change
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self)
        guard let window else { return }
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
            center.addObserver(self, selector: #selector(gone), name: name, object: window)
        }
        for name in [NSWindow.didDeminiaturizeNotification, NSWindow.didBecomeKeyNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            center.addObserver(self, selector: #selector(look), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(gone), name: NSApplication.didHideNotification, object: nil)
        center.addObserver(self, selector: #selector(look), name: NSApplication.didUnhideNotification, object: nil)
        look()
    }

    @objc private func gone() { change(false) }

    /// A covered window still counts as visible to AppKit, so this stays true behind the browser.
    @objc private func look() {
        guard let window else { return }
        change(window.isVisible && !window.isMiniaturized && NSApp?.isHidden != true)
    }
}

// MARK: - View

struct BrowserCarePane: View {
    @ObservedObject var model: BrowserCarePageModel

    private static let surface = Color(red: 0.055, green: 0.076, blue: 0.14)

    private var name: String { model.browser.name }

    var body: some View {
        // Each state has its own scroll view, so a question always starts at the top.
        // One container around all of them, so changing the state is never the page appearing or leaving.
        ZStack(alignment: .topLeading) {
            if model.activity == .closing || model.activity == .suspending {
                page { title; working }
            } else if let question = model.question {
                page { title; confirmation(question) }
            } else if model.connected {
                page { connected }
            } else {
                page { title; setup }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(BrowserCareWindowWatch { model.setWindowShown($0) }.accessibilityHidden(true))
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    private func page(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16, content: content)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
        }.atlasPage()
    }

    private var title: some View {
        Label("Browser Care", systemImage: "macwindow.on.rectangle").font(.largeTitle.bold())
            .accessibilityAddTraits(.isHeader)
    }

    private func text(_ value: String) -> some View {
        Text(value).lineSpacing(3).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 480, alignment: .leading)
    }

    private func quiet(_ value: String) -> some View {
        text(value).foregroundStyle(.secondary)
    }

    private func panel(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .atlasPanel()
            .accessibilityElement(children: .contain)
    }

    private func heading(_ value: String) -> some View {
        Text(value).font(.title3.bold()).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }

    private func warning(_ value: String) -> some View {
        Label { text(value) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
    }

    @ViewBuilder private var noteLine: some View {
        if let note = model.note {
            Label { text(note) } icon: { Image(systemName: "info.circle") }
        }
    }

    // MARK: Setup

    @ViewBuilder private var setup: some View {
        text("See your open \(name) tabs here, and close or suspend the ones you no longer need. Setting it up takes three steps, once.")
        Picker("Browser", selection: Binding(get: { model.browser }, set: { model.choose($0) })) {
            ForEach(BrowserCareBrowser.allCases) { Text($0.name).tag($0) }
        }.pickerStyle(.segmented).fixedSize().disabled(model.activity != nil)
        if let problem = model.startProblem {
            panel {
                warning(problem)
                Button("Try again") { model.retry() }
            }
        }
        if model.state == .refused {
            warning("Something tried to connect that is not this app's own helper, so it was turned away.")
        }
        if model.state == .otherVersion {
            warning("The extension in \(name) is a different version. Remove it there and load the folder again (step 2).")
        }
        noteLine
        if let outcome = model.outcome { result(outcome) }
        step(1, "Connect \(name)", done: model.host == .current) { connectStep }
        step(2, "Add the extension to \(name)", done: false) { extensionStep }
        step(3, "Click the extension in \(name)", done: false) {
            text(BrowserCareWords.clickStep(model.browser))
            if model.listening && model.host == .current && model.startProblem == nil {
                quiet("This page is waiting for that click. Your tabs appear here once it is connected.")
            }
        }
        quiet(BrowserCareWords.facts).font(.callout)
    }

    private func step(_ number: Int, _ name: String, done: Bool, @ViewBuilder _ content: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Group {
                if done {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 28)).foregroundStyle(.teal)
                } else {
                    Text("\(number)").font(.headline).frame(width: 28, height: 28)
                        .overlay(Circle().strokeBorder(.teal, lineWidth: 1.5))
                }
            }
            .frame(width: 30)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                heading(name)
                    .accessibilityLabel("Step \(number): \(name)\(done ? ", done" : "")")
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .atlasPanel()
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var connectStep: some View {
        if let asked = model.setupQuestion {
            setupConfirmation(asked)
        } else {
            switch model.host {
            case .browserMissing:
                text("\(name)'s folder was not found on this Mac. Install \(name) and open it once.")
                checkAgain
            case .absent:
                text("Folder Atlas writes one small file that \(name) reads, so that the extension can reach this app.")
                Button("Connect \(name)…") { model.askConnect() }
                    .buttonStyle(.borderedProminent).controlSize(.large).tint(.teal)
            case .current:
                text("The connection file is in place.")
                Button("Disconnect \(name)…") { model.askDisconnect() }
            case .elsewhere:
                warning("The connection file points to another copy of Folder Atlas, or is out of date.")
                HStack(spacing: 10) {
                    Button("Repair…") { model.askConnect() }.buttonStyle(.borderedProminent).tint(.teal)
                    Button("Disconnect \(name)…") { model.askDisconnect() }
                }
            case .foreign:
                warning("A file with this name already exists where \(name) looks for it and was not made by Folder Atlas. It is never overwritten. Remove it yourself if you do not need it.")
                checkAgain
            case .unreadable:
                warning("The connection file or its folder cannot be read. It is never overwritten.")
                checkAgain
            }
        }
    }

    private var checkAgain: some View {
        Button("Check again") { model.recheck() }
    }

    private func setupConfirmation(_ asked: BrowserCareSetupQuestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            let connect = asked == .connect
            Text(connect ? "Write the connection file?" : "Remove the connection file?").font(.headline)
                .accessibilityAddTraits(.isHeader)
            text(connect
                 ? "The file is \(BrowserCareLink.hostName).json in the NativeMessagingHosts folder \(BrowserCareWords.place(model.browser)), in your Library. No \(name) setting is changed, and no other app's file."
                 : "\(name) can then no longer reach Folder Atlas. Chrome and Dia can share this file, so if you connected both, both lose the connection. The extension stays in \(name) until you remove it there yourself.")
            HStack(spacing: 10) {
                Button("Cancel", role: .cancel) { model.cancel() }.keyboardShortcut(.cancelAction)
                Button(connect ? "Write file" : "Remove file") { Task { await model.confirmSetup() } }
                    .buttonStyle(.borderedProminent).tint(.teal).disabled(model.activity != nil)
            }
        }
    }

    @ViewBuilder private var extensionStep: some View {
        line("A", "In \(name), open \(BrowserCareWords.extensionsAddress). Apps cannot open that address, so paste it into the address bar.")
        Button("Copy address") { model.copy(.address) }.padding(.leading, 22)
        line("B", "Turn on Developer mode, at the top right of that page.")
        line("C", "Show the extension folder here, then drag the folder browser-care from Finder onto that \(name) page.")
        if model.extensionHere {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { folderButtons }
                VStack(alignment: .leading, spacing: 8) { folderButtons }
            }.padding(.leading, 22)
            quiet("Or press Load unpacked there, then Cmd+Shift+G, and paste the folder path. Folder Atlas cannot see whether \(name) has the extension.")
                .font(.callout)
        } else {
            warning("This copy of Folder Atlas does not contain the extension folder.")
        }
    }

    @ViewBuilder private var folderButtons: some View {
        Button("Show extension folder") { model.revealExtension() }
        Button("Copy folder path") { model.copy(.folderPath) }
    }

    private func line(_ mark: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(mark).font(.callout.bold()).foregroundStyle(.secondary).frame(width: 14)
            text(value)
        }.accessibilityElement(children: .combine)
    }

    // MARK: Connected

    @ViewBuilder private var connected: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { title.fixedSize(); Spacer(); disconnect }
            VStack(alignment: .leading, spacing: 8) { title; disconnect }
        }
        Label { Text("Connected to \(name)") } icon: {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.teal).atlasCelebrate(.teal)
        }
        if model.setupQuestion != nil { panel { setupConfirmation(.disconnect) } }
        noteLine
        if let outcome = model.outcome { result(outcome) }
        if model.entries == nil {
            panel {
                if model.reading {
                    heading("Reading tabs…")
                } else {
                    heading("No tab list")
                    text("The earlier list was removed, so nothing old is shown.")
                    Button("Refresh") { Task { await model.refresh() } }.buttonStyle(.borderedProminent).tint(.teal)
                }
            }
        } else {
            overview
            chips
            LazyVStack(alignment: .leading, spacing: 6, pinnedViews: .sectionHeaders) {
                Section {
                    if model.visible.isEmpty {
                        quiet(model.entries?.isEmpty == true ? "\(name) reported no tabs." : "No tab matches the filter.")
                            .padding(.vertical, 8)
                    }
                    ForEach(model.rows) { item in
                        switch item {
                        case .window(let number, let count): windowHeading(number, count)
                        case .tab(let entry): row(entry)
                        }
                    }
                } header: { controls }
            }
        }
    }

    private var disconnect: some View {
        Button("Disconnect \(name)…") { model.askDisconnect() }.disabled(model.activity != nil).fixedSize()
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("\(BrowserCareWords.some(model.entries?.count ?? 0, "tab")) in \(BrowserCareWords.some(model.windowCount, "window"))")
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(model.reading ? "Reading…" : "Refresh") { Task { await model.refresh() } }
                    .disabled(model.reading || model.activity != nil)
                    .accessibilityLabel("Refresh the tab list")
            }
            HStack(spacing: 12) {
                Text(model.usageText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Measure") { Task { await model.measure() } }.disabled(model.measuring)
                    .accessibilityLabel("Measure \(name)'s memory and CPU")
            }
            if model.truncated {
                warning("\(name) has more tabs than could be sent. This list is not complete.")
            }
            Text(BrowserCareWords.facts).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var chips: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { chipButtons }
                VStack(alignment: .leading, spacing: 6) { chipButtons }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { selectButtons; selectHint }
                VStack(alignment: .leading, spacing: 6) { HStack(spacing: 10) { selectButtons }; selectHint }
            }
        }
    }

    @ViewBuilder private var chipButtons: some View {
        let names: [BrowserCarePageModel.Filter: String] = [
            .all: "All", .unused: "Unused over 7 days", .duplicates: "Duplicates", .suspended: "Suspended",
        ]
        ForEach(BrowserCarePageModel.Filter.allCases, id: \.self) { filter in
            let chosen = model.filter == filter
            Button { model.filter = filter } label: {
                Text("\(names[filter]!)  \((model.filterCounts[filter] ?? 0).formatted())")
                    .font(.callout.weight(chosen ? .semibold : .regular)).fixedSize()
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(chosen ? Color.teal.opacity(0.28) : .white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(chosen ? Color.teal : .clear))
                    .contentShape(Rectangle())
            }
            .buttonStyle(AtlasPress())
            .accessibilityLabel("Show \(names[filter]!), \(BrowserCareWords.some(model.filterCounts[filter] ?? 0, "tab"))")
            .accessibilityAddTraits(chosen ? .isSelected : [])
        }
    }

    @ViewBuilder private var selectButtons: some View {
        Button("Select duplicates") { model.selectDuplicates() }.fixedSize()
            .disabled(!model.visible.contains { $0.duplicate && !$0.kept && !$0.protected })
        Button("Select unused") { model.selectUnused() }.fixedSize()
            .disabled(!model.visible.contains { $0.unused && !$0.protected })
    }

    private var selectHint: some View {
        Text("Keeps one copy. Never ticks active, pinned or sounding tabs.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { searchField.frame(minWidth: 220); order }
                VStack(alignment: .leading, spacing: 8) { searchField; order }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { summary; Spacer(minLength: 8); actions }
                VStack(alignment: .leading, spacing: 8) { summary; HStack(spacing: 10) { actions } }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        // Opaque, because rows scroll under it.
        .background(Self.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.14)))
    }

    private var searchField: some View {
        TextField("Filter by title or address", text: $model.search).textFieldStyle(.roundedBorder)
            .accessibilityLabel("Filter tabs by title or address")
    }

    private var order: some View {
        Picker("Sort by", selection: $model.sort) {
            ForEach(BrowserCarePageModel.Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.menu).fixedSize()
    }

    private var summary: some View {
        Text(model.selectionSummary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var actions: some View {
        if !model.selection.isEmpty { Button("Clear") { model.clearSelection() }.fixedSize() }
        Button("Suspend…") { model.ask(.suspend) }.fixedSize()
            .disabled(model.selection.isEmpty || model.reading)
            .accessibilityLabel("Suspend the selected tabs")
        Button("Close…") { model.ask(.close) }.fixedSize()
            .buttonStyle(.borderedProminent).tint(.teal)
            .disabled(model.selection.isEmpty || model.reading)
            .accessibilityLabel("Close the selected tabs")
    }

    private func windowHeading(_ number: Int, _ count: Int) -> some View {
        Text("Window \(number)  ·  \(BrowserCareWords.some(count, "tab"))")
            .font(.headline).padding(.top, 12).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ entry: BrowserCareEntry) -> some View {
        let chosen = model.selection[entry.id] != nil
        var marks: [String] = []
        if entry.tab.active { marks.append("Active") }
        if entry.tab.pinned { marks.append("Pinned") }
        if entry.tab.audible { marks.append("Playing sound") }
        if entry.tab.discarded { marks.append("Suspended") }
        if entry.kept { marks.append("Copy to keep") } else if entry.duplicate { marks.append("Duplicate") }
        let used = model.sort == .window || model.windowCount < 2 ? entry.lastUsed : "Window \(entry.window) · \(entry.lastUsed)"
        return Toggle(isOn: Binding(get: { model.selection[entry.id] != nil }, set: { model.select(entry.id, $0) })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: entry.title).font(.body.weight(.medium)).lineLimit(1).truncationMode(.tail)
                Text(verbatim: entry.address).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { usedText(used); tags(marks) }
                    VStack(alignment: .leading, spacing: 4) { usedText(used); HStack(spacing: 6) { tags(marks) } }
                }
            }
            .padding(.leading, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .toggleStyle(.checkbox).tint(.teal)
        .help(Text(verbatim: "\(entry.title)\n\(entry.tab.displayURL)"))
        .accessibilityLabel(Text(verbatim: ([entry.title, entry.address, entry.lastUsed] + marks).joined(separator: ", ")))
        .padding(.horizontal, 12).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
        .background(chosen ? Color.teal.opacity(0.16) : .white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    private func usedText(_ value: String) -> some View {
        Text(value).font(.caption).foregroundStyle(.secondary).fixedSize()
    }

    private func tags(_ marks: [String]) -> some View {
        ForEach(marks, id: \.self) { mark in
            Text(mark).font(.caption.weight(.semibold)).fixedSize()
                .padding(.horizontal, 6).padding(.vertical, 1)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(0.28)))
        }
    }

    // MARK: Actions

    private func confirmation(_ question: BrowserCareQuestion) -> some View {
        panel {
            heading(question.heading)
            if let value = question.warning { warning(value).fontWeight(.semibold) }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(question.consequences, id: \.self) { text($0) }
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(question.titles.prefix(5).enumerated()), id: \.offset) {
                    Text(verbatim: $0.element).lineLimit(1).truncationMode(.tail)
                }
                if question.titles.count > 5 { quiet("and \((question.titles.count - 5).formatted()) more") }
            }
            .foregroundStyle(.secondary).padding(.leading, 12)
            HStack(spacing: 10) {
                Button("Cancel", role: .cancel) { model.cancel() }.keyboardShortcut(.cancelAction)
                Button(question.button) { Task { await model.confirm() } }
                    .buttonStyle(.borderedProminent).tint(.teal).disabled(model.activity != nil)
            }.padding(.top, 4)
        }
    }

    private var working: some View {
        panel {
            heading(model.activity == .closing ? "Closing tabs…" : "Suspending tabs…")
            quiet("Waiting for \(name). Stay on this page until it answers.")
        }
    }

    private func result(_ outcome: BrowserCareOutcomeSummary) -> some View {
        panel {
            HStack(alignment: .firstTextBaseline) {
                Label { Text(outcome.title) } icon: {
                    if outcome.allDone { Image(systemName: "checkmark.circle.fill").atlasCelebrate(.teal) }
                    else { Image(systemName: "exclamationmark.circle.fill") }
                }
                    .font(.title3.bold()).foregroundStyle(outcome.allDone ? Color.teal : .orange)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Hide") { model.dismissOutcome() }.accessibilityLabel("Hide the result")
            }
            ForEach(outcome.lines, id: \.self) { text($0).textSelection(.enabled) }
        }
    }
}
