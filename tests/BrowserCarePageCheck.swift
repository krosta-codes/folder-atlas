// sources: BrowserCarePage.swift BrowserCare.swift BrowserCareLink.swift TopApps.swift AtlasPanel.swift
import AppKit
import SwiftUI

#if !HEALTH_TEST
#error("Build with -D HEALTH_TEST, so no real Chrome, socket or other app can be reached")
#endif

func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

let base = Date(timeIntervalSince1970: 1_790_000_000)

func tab(_ number: Int, _ title: String, _ url: String, window: Int = 1, index: Int? = nil, days: Double? = 1,
         active: Bool = false, pinned: Bool = false, audible: Bool = false, discarded: Bool = false) -> BrowserCareTab {
    BrowserCareTab(tab: number, window: window, index: index ?? number, title: title, url: url, active: active,
                   pinned: pinned, audible: audible, discarded: discarded,
                   lastAccessed: days.map { base - $0 * 86_400 })
}

func sample() -> [BrowserCareTab] {
    let article = "https://www.example.com/magazine/2026/garden/how-to-keep-a-balcony-herb-garden-alive-through-winter?utm_source=newsletter"
    return [
        tab(1, "Inbox (3) - Example Mail", "https://mail.example.com/u/0/#inbox", window: 70, days: 0, active: true, pinned: true),
        tab(2, "Team calendar, week 40", "https://calendar.example.test/team/week", window: 70, days: 0, pinned: true),
        tab(3, "How to keep a balcony herb garden alive through winter: watering, light and the pots that actually work", article, window: 70, days: 12),
        tab(4, "Autumn playlist, two hours of calm music", "https://radio.example.com/play/autumn", window: 70, days: 9, audible: true),
        tab(5, "How to keep a balcony herb garden alive through winter: watering, light and the pots that actually work", article, window: 70, days: 3),
        tab(6, "Train connections from Harbour Town to Northfield, Saturday morning", "https://travel.example.test/search?from=harbour&to=northfield&date=2026-10-03", window: 70, days: nil),
        tab(7, "Annual report draft - Shared documents", "https://docs.example.com/d/annual-report/edit", window: 82, index: 0, days: 2, active: true),
        tab(8, "Sourdough timetable that fits a working day", "https://kitchen.example.test/bread/sourdough-timetable", window: 82, index: 1, days: 31, discarded: true),
        tab(9, "Used bicycles near you, 28 inch, hub gears", "https://market.example.com/bicycles?size=28&gear=hub", window: 82, index: 2, days: 45),
        tab(10, "Used bicycles near you, 28 inch, hub gears", "https://market.example.com/bicycles?size=28&gear=hub", window: 82, index: 3, days: 8),
        tab(11, "Swift concurrency notes", "https://developer.example.com/notes/concurrency", window: 82, index: 4, days: 1),
    ]
}

/// Stands in for the engine, the manifest, Chrome's total, Finder and the clipboard, and records every call.
final class Fake: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String: Int] = [:]
    private var stream: AsyncStream<BrowserCareState>.Continuation?
    var tabs = sample()
    var truncated = false
    var listError: BrowserCareError?
    var listSeconds = 0.0
    var actionSeconds = 0.0
    var actionError: BrowserCareError?
    /// Outcome by tab id; everything else is done.
    var answers: [Int: BrowserCareOutcome] = [:]
    var shortResults = false
    var listAfterAction = true
    var host = BrowserCareHostState.current
    var hostError: BrowserCareHostError?
    var installSeconds = 0.0
    var startError: BrowserCareSocketError?
    var memory: BrowserCareUsage? = BrowserCareUsage(memory: 2_300_000_000, cpuPercent: 14)
    var present = true
    var sent: [[BrowserCareTarget]] = []
    var copied: [BrowserCareCopy] = []
    /// The browser of every call that depends on one.
    var browsers: [BrowserCareBrowser] = []

    private func note(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        log[name, default: 0] += 1
    }

    func count(_ name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return log[name] ?? 0
    }

    var changes: Int { count("close") + count("suspend") + count("install") + count("remove") }

    func emit(_ state: BrowserCareState) { stream?.yield(state) }

    private func act(_ name: String, _ targets: [BrowserCareTarget]) async throws -> BrowserCareAction {
        note(name)
        sent.append(targets)
        if actionSeconds > 0 { try? await Task.sleep(for: .seconds(actionSeconds)) }
        if let actionError { throw actionError }
        var results = targets.map { BrowserCareResult(tab: $0.tab, outcome: answers[$0.tab] ?? .done) }
        if shortResults { results.removeLast() }
        let gone = Set(results.filter { $0.outcome == .done && name == "close" }.map(\.tab))
        return BrowserCareAction(results: results, list: listAfterAction
                                 ? BrowserCareTabList(tabs: tabs.filter { !gone.contains($0.tab) }, truncated: truncated) : nil)
    }

    private func change(_ name: String, to state: BrowserCareHostState) throws -> BrowserCareHostState {
        note(name)
        if installSeconds > 0 { Thread.sleep(forTimeInterval: installSeconds) }
        if let hostError { throw hostError }
        host = state
        return state
    }

    var engine: BrowserCarePageEngine {
        BrowserCarePageEngine(
            start: { [unowned self] in
                note("start")
                if let startError { throw startError }
            },
            stop: { [unowned self] in note("stop") },
            states: { [unowned self] in
                let (stream, continuation) = AsyncStream.makeStream(of: BrowserCareState.self)
                self.stream = continuation
                continuation.yield(.listening)
                return stream
            },
            list: { [unowned self] in
                note("list")
                if listSeconds > 0 { try? await Task.sleep(for: .seconds(listSeconds)) }
                if let listError { throw listError }
                return BrowserCareTabList(tabs: tabs, truncated: truncated)
            },
            close: { [unowned self] in try await act("close", $0) },
            suspend: { [unowned self] in try await act("suspend", $0) },
            hostState: { [unowned self] in browsers.append($0); return host },
            install: { [unowned self] in browsers.append($0); return try change("install", to: .current) },
            remove: { [unowned self] in browsers.append($0); return try change("remove", to: .absent) },
            usage: { [unowned self] in
                browsers.append($0)
                note("usage")
                return memory
            },
            revealExtension: { [unowned self] in
                note("reveal")
                return present
            },
            extensionPresent: { [unowned self] in present },
            copy: { [unowned self] in
                copied.append($0)
                return true
            })
    }
}

/// Lets stream events and stray tasks run, also before a "did not happen" check.
@MainActor func settle(_ milliseconds: Int = 30) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

@MainActor final class Rig {
    let fake = Fake()
    lazy var model = BrowserCarePageModel(engine: fake.engine, now: { base })

    init(_ tabs: [BrowserCareTab] = sample()) { fake.tabs = tabs }

    func connected() async -> BrowserCarePageModel {
        model.appear()
        await settle(10)
        fake.emit(.connected(version: "1.0.0"))
        await settle()
        expect(model.connected && model.entries != nil, "did not connect")
        return model
    }
}

/// A window that reports what the test says.
final class PretendWindow: NSWindow {
    var shown = true
    var small = false
    override var isVisible: Bool { shown }
    override var isMiniaturized: Bool { small }
}

@main struct BrowserCarePageCheck {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        await visibility()
        await hosted()
        windowWatch()
        await setup()
        rules()
        await otherBrowser()
        await choosing()
        await lastCopy()
        await actions()
        await interrupted()
        await large()
        hostile()
        try await pictures()
        print("PASS browser care page: listens only when shown, one connection through every state of the page, setup states, Chrome and Dia, confirmations, unused and duplicate rules, the last copy stays, outcomes, lost connection, 2,000 tabs, pictures")
    }

    @MainActor static func visibility() async {
        let shared = BrowserCarePageModel.shared
        shared.appear()
        await settle()
        expect(shared.startProblem != nil && !shared.connected && shared.entries == nil && !shared.running, "shared is not inert")
        shared.disappear()

        let rig = Rig()
        let model = rig.model
        model.setWindowShown(false)
        model.setWindowShown(true)
        await settle()
        expect(rig.fake.count("start") == 0 && rig.fake.count("stop") == 0, "listened without the page")
        model.appear()
        model.appear()
        model.setWindowShown(true)
        await settle()
        expect(rig.fake.count("start") == 1 && model.state == .listening, "start \(rig.fake.count("start"))")
        rig.fake.emit(.connected(version: "1.0.0"))
        await settle()
        model.select(3, true)
        model.search = "garden"
        await model.measure()
        expect(model.entries?.count == 11 && model.usage != nil, "connected")
        model.setWindowShown(false)
        model.setWindowShown(false)
        expect(rig.fake.count("stop") == 1 && model.state == .stopped, "stop when the window goes")
        expect(model.entries == nil && model.selection.isEmpty && model.rows.isEmpty && model.visible.isEmpty
               && model.usage == nil && model.search.isEmpty, "tab data kept after stop")
        rig.fake.emit(.connected(version: "1.0.0"))
        await settle()
        expect(!model.connected && rig.fake.count("list") == 1, "an old stream still moved the page")
        model.setWindowShown(true)
        await settle()
        expect(rig.fake.count("start") == 2 && model.entries == nil, "start again")
        model.disappear()
        model.disappear()
        model.setWindowShown(true)
        expect(rig.fake.count("stop") == 2 && rig.fake.count("start") == 2, "after leaving")
        expect(rig.fake.changes == 0, "visibility changed something")

        let busy = Rig()
        busy.fake.startError = .inUse
        busy.model.appear()
        await settle()
        expect(busy.model.startProblem?.contains("Another copy") == true, "no word for a second copy")
        busy.fake.startError = nil
        busy.model.retry()
        await settle()
        expect(busy.model.startProblem == nil && busy.model.state == .listening && busy.fake.count("start") == 2, "retry")
    }

    /// The page changes its whole content while it stays on screen. That must not end the connection.
    @MainActor static func hosted() async {
        let rig = Rig()
        let model = rig.model
        let host = NSHostingView(rootView: BrowserCarePane(model: model))
        let window = PretendWindow(contentRect: CGRect(x: 0, y: 0, width: 643, height: 590), styleMask: [.borderless],
                                   backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host.sizingOptions = []
        window.contentView = host
        func draw() async {
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                await settle(20)
            }
        }
        func same(_ when: String) {
            expect(model.listening && model.connected && model.entries != nil && rig.fake.count("start") == 1
                   && rig.fake.count("stop") == 0,
                   "\(when): start \(rig.fake.count("start")), stop \(rig.fake.count("stop")), connected \(model.connected)")
        }
        await draw()
        expect(model.listening && rig.fake.count("start") == 1, "the shown page does not listen")
        rig.fake.emit(.connected(version: "1.0.0"))
        await draw()
        same("connected")
        model.select(9, true)
        model.ask(.close)
        await draw()
        same("question")
        expect(model.question != nil, "the question vanished")
        model.cancel()
        await draw()
        same("cancelled")
        model.ask(.suspend)
        rig.fake.actionSeconds = 0.2
        let run = Task { await model.confirm() }
        await draw()
        await run.value
        await draw()
        same("after a run")

        // As AppKit does it: the word first, then the window is gone. The page goes back to the setup.
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        window.shown = false
        await draw()
        expect(!model.listening && rig.fake.count("start") == 1 && rig.fake.count("stop") == 1, "listens without a window")
        window.shown = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await draw()
        expect(model.listening && rig.fake.count("start") == 2, "does not listen in the reopened window")
        window.contentView = nil
        await settle()
        expect(!model.listening && rig.fake.count("stop") == 2, "listens after the page has gone")
    }

    @MainActor static func windowWatch() {
        var said: [Bool] = []
        let view = BrowserCareWindowView { said.append($0) }
        let window = PretendWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        expect(said == [true], "first word \(said)")
        func post(_ name: Notification.Name, _ object: Any? = window) -> Bool? {
            said = []
            NotificationCenter.default.post(name: name, object: object)
            return said.last
        }
        window.small = true
        expect(post(NSWindow.didMiniaturizeNotification) == false, "miniaturized")
        window.small = false
        expect(post(NSWindow.didDeminiaturizeNotification) == true, "back")
        expect(post(NSApplication.didHideNotification, NSApp) == false, "app hidden")
        expect(post(NSApplication.didUnhideNotification, NSApp) == true, "app shown")
        expect(post(NSWindow.willCloseNotification) == false, "closed")
        window.shown = false
        expect(post(NSWindow.didChangeOcclusionStateNotification) == false, "gone from screen")
        window.shown = true
        // Covered by Chrome: AppKit still calls it visible.
        expect(post(NSWindow.didChangeOcclusionStateNotification) == true, "covered")
        expect(post(NSWindow.didBecomeKeyNotification) == true, "key")
        view.removeFromSuperview()
        window.shown = false
        said = []
        window.contentView?.addSubview(view)
        expect(said == [false], "a view in a closed window called itself visible: \(said)")
        view.removeFromSuperview()
        expect(post(NSWindow.willCloseNotification) == nil, "observer left behind")
    }

    @MainActor static func setup() async {
        for state in [BrowserCareHostState.browserMissing, .absent, .current, .elsewhere, .foreign, .unreadable] {
            let rig = Rig()
            rig.fake.host = state
            let model = rig.model
            model.appear()
            await settle(10)
            expect(model.host == state, "state \(state)")
            await model.confirmSetup()
            model.askConnect()
            expect((model.setupQuestion == .connect) == (state == .absent || state == .elsewhere), "connect question \(state)")
            model.cancel()
            model.askDisconnect()
            expect((model.setupQuestion == .disconnect) == (state == .current || state == .elsewhere), "disconnect question \(state)")
            model.cancel()
            await model.confirmSetup()
            await settle(10)
            expect(rig.fake.changes == 0, "changed the file without a confirmation in \(state)")
        }

        let rig = Rig()
        rig.fake.host = .absent
        rig.fake.installSeconds = 0.05
        let model = rig.model
        model.appear()
        model.askConnect()
        await settle(10)
        expect(rig.fake.changes == 0, "the first button wrote the file")
        async let first: Void = model.confirmSetup()
        await settle(10)
        expect(model.running, "writing is not marked as running")
        async let second: Void = model.confirmSetup()
        _ = await (first, second)
        expect(rig.fake.count("install") == 1 && model.host == .current && !model.running, "install once")

        rig.fake.installSeconds = 0
        rig.fake.hostError = .failed
        model.askDisconnect()
        await model.confirmSetup()
        expect(model.note == "The connection file could not be removed." && model.host == .current, "failed remove")
        rig.fake.hostError = nil
        let stops = rig.fake.count("stop")
        model.askDisconnect()
        await model.confirmSetup()
        await settle()
        expect(model.host == .absent && model.note?.contains("remove Folder Atlas Browser Care in Chrome yourself") == true,
               "removed: \(model.note ?? "nil")")
        expect(rig.fake.count("stop") == stops + 1 && model.listening, "the old connection stayed")

        rig.fake.hostError = .refused(.foreign)
        model.askConnect()
        await model.confirmSetup()
        expect(model.note?.contains("left alone") == true, "refused install")

        model.copy(.address)
        model.copy(.folderPath)
        expect(rig.fake.copied == [.address, .folderPath], "copy")
        model.revealExtension()
        expect(rig.fake.count("reveal") == 1 && model.note == nil, "reveal")
        rig.fake.present = false
        model.revealExtension()
        expect(model.note != nil, "a failed reveal is hidden")
        model.recheck()
        expect(!model.extensionHere, "missing folder")

        for state in [BrowserCareState.refused, .otherVersion] {
            rig.fake.emit(state)
            await settle(10)
            expect(model.state == state && !model.connected, "\(state)")
        }
    }

    static func rules() {
        let old = BrowserCareEntry.list([
            tab(1, "a", "https://a.example.com/", days: nil), tab(2, "b", "https://b.example.com/", days: 7),
            tab(3, "c", "https://c.example.com/", days: 7.01), tab(4, "d", "https://d.example.com/", days: 0),
        ], now: base)
        expect(old.map(\.unused) == [false, false, true, false], "unused: \(old.map(\.unused))")
        expect(old[0].lastUsed == "Last used: unknown" && old[3].lastUsed == "Last used today", old[0].lastUsed)

        func kept(_ tabs: [BrowserCareTab]) -> [Int] { BrowserCareEntry.list(tabs, now: base).filter(\.kept).map(\.id) }
        let same = "https://same.example.com/x"
        expect(kept([tab(1, "", same, days: 5), tab(2, "", same, days: 1), tab(3, "", same, days: nil)]) == [2], "most recent")
        expect(kept([tab(1, "", same, days: 0), tab(2, "", same, days: 40, pinned: true)]) == [2], "pinned first")
        expect(kept([tab(1, "", same, pinned: true), tab(2, "", same, days: 40, active: true)]) == [2], "active first")
        expect(kept([tab(1, "", same, days: 0), tab(2, "", same, days: 40, audible: true)]) == [2], "sounding first")
        expect(kept([tab(1, "", same, days: nil), tab(2, "", same, days: nil)]) == [1], "a tie keeps the first")
        expect(kept([tab(1, "", same), tab(2, "", same + "#part")]) == [], "not the same address")
        let cut = "https://cut.example.com/" + String(repeating: "a", count: 1976)
        let entries = BrowserCareEntry.list([tab(1, "", cut), tab(2, "", cut)], now: base)
        expect(cut.utf16.count >= 1999 && entries.allSatisfy { !$0.duplicate && !$0.kept }, "cut addresses called duplicates")

        expect(BrowserCareWords.address("https://www.example.com/") == "www.example.com", "plain host")
        expect(BrowserCareWords.address("https://paypal.example.com@evil.example.test/x") == "evil.example.test/x", "name part shown as host")
        expect(BrowserCareWords.address("https://example.com/a@b") == "example.com/a@b", "path kept")
        expect(BrowserCareWords.address("chrome://newtab/") == "chrome://newtab", BrowserCareWords.address("chrome://newtab/"))
        expect(BrowserCareWords.address("about:blank") == "about:blank", "other scheme")
    }

    @MainActor static func otherBrowser() async {
        expect(BrowserCareBrowser.first(saved: "dia", standard: "Google Chrome.app", here: [.chrome]) == .dia, "saved choice")
        expect(BrowserCareBrowser.first(saved: nil, standard: "Dia.app", here: [.chrome, .dia]) == .dia, "default browser")
        expect(BrowserCareBrowser.first(saved: "other", standard: "Safari.app", here: [.dia]) == .dia, "the one that is here")
        expect(BrowserCareBrowser.first(saved: nil, standard: nil, here: []) == .chrome, "nothing known")

        let fake = Fake()
        fake.host = .absent
        var remembered: [BrowserCareBrowser] = []
        let model = BrowserCarePageModel(engine: fake.engine, browser: .chrome, remember: { remembered.append($0) }, now: { base })
        model.appear()
        model.askConnect()
        model.choose(.dia)
        await model.confirmSetup()
        expect(fake.changes == 0 && remembered == [.dia], "a question for Chrome was answered for Dia")
        fake.browsers = []
        model.askConnect()
        await model.confirmSetup()
        fake.emit(.connected(version: "1.0.0"))
        await settle()
        await model.measure()
        expect(Set(fake.browsers) == [.dia] && model.usageText.hasPrefix("Dia's total"), "\(fake.browsers) \(model.usageText)")
        model.choose(.chrome)
        expect(model.browser == .dia && remembered == [.dia], "changed the browser while connected")
        fake.emit(.listening)
        await settle()
        expect(model.note?.contains("connection to Dia ended") == true, model.note ?? "nil")
    }

    @MainActor static func choosing() async {
        let rig = Rig()
        let model = await rig.connected()
        expect(model.selection.isEmpty && model.selectionSummary == "No tabs selected", "something preselected")
        expect(model.windowCount == 2 && model.rows.count == 13, "two headings and eleven tabs")
        expect(model.filterCounts == [.all: 11, .unused: 5, .duplicates: 4, .suspended: 1], "\(model.filterCounts)")

        model.selectDuplicates()
        expect(Set(model.selection.keys) == [3, 9], "duplicates \(model.selection.keys.sorted())")
        model.select(5, true)
        model.selectDuplicates()
        expect(Set(model.selection.keys) == [3, 9], "the kept copy stayed ticked")
        model.clearSelection()
        model.selectUnused()
        // 4 plays sound; 1 is active and pinned; 6 has no date.
        expect(Set(model.selection.keys) == [3, 8, 9, 10], "unused \(model.selection.keys.sorted())")
        model.clearSelection()
        let guarded = Rig([
            tab(1, "", "https://a.example.com/", days: 30, active: true), tab(2, "", "https://a.example.com/", days: 30, pinned: true),
            tab(3, "", "https://a.example.com/", days: 30, audible: true), tab(4, "", "https://a.example.com/", days: 30),
        ])
        let other = await guarded.connected()
        other.selectDuplicates()
        expect(Set(other.selection.keys) == [4], "ticked a protected duplicate")
        other.clearSelection()
        other.selectUnused()
        expect(Set(other.selection.keys) == [4], "ticked a protected tab as unused")

        model.filter = .unused
        expect(Set(model.visible.map(\.id)) == [3, 4, 8, 9, 10], "unused filter")
        model.filter = .suspended
        expect(model.visible.map(\.id) == [8], "suspended filter")
        model.filter = .duplicates
        expect(Set(model.visible.map(\.id)) == [3, 5, 9, 10], "duplicate filter")
        model.filter = .all
        model.search = "BICYCLES"
        expect(model.visible.map(\.id) == [9, 10], "search title")
        model.selectUnused()
        expect(Set(model.selection.keys) == [9, 10], "a button ticked outside the list")
        model.search = "market.example"
        expect(model.visible.count == 2, "search address")
        model.search = "sourdough"
        expect(model.selectionSummary == "2 tabs selected, 2 hidden by the filter", model.selectionSummary)
        model.ask(.close)
        expect(model.question?.hidden == 2 && model.question?.consequences.contains { $0.contains("hidden by the filter") } == true,
               "hidden not stated")
        model.cancel()
        await settle()
        expect(rig.fake.changes == 0, "acted without a confirmation")
        model.search = ""
        model.sort = .unused
        expect(model.visible.first?.id == 9 && model.visible.last?.id == 6 && model.rows.count == 11, "longest unused, unknown last")
        model.sort = .title
        expect(model.visible.first?.id == 7, "title \(model.visible.map(\.id))")
        model.sort = .site
        expect(model.visible.first?.address.hasPrefix("calendar.") == true, "site")
        model.sort = .window
        expect(model.visible.map(\.id) == Array(1...11), "window order")

        // Pruning: a changed address loses its tick, a gone tab too.
        model.clearSelection()
        for id in [2, 3, 9] { model.select(id, true) }
        rig.fake.tabs = sample().compactMap { entry in
            var tab = entry
            if tab.tab == 2 { tab.url += "?moved" }
            return tab.tab == 9 ? nil : tab
        }
        model.ask(.close)
        await settle()
        expect(rig.fake.changes == 0, "acted without a confirmation")
        await model.refresh()
        expect(Set(model.selection.keys) == [3] && model.question == nil, "pruned \(model.selection.keys.sorted())")
        rig.fake.listError = .timedOut
        await model.refresh()
        expect(model.entries?.count == 10 && model.note?.contains("from before") == true && !model.reading, "failed refresh")
    }

    /// "Select duplicates" promises that one copy stays, also when Chrome changed since the list was read.
    @MainActor static func lastCopy() async {
        func without(_ gone: Int...) -> [BrowserCareTab] { sample().filter { !gone.contains($0.tab) } }

        // 5 and 10 are kept, 3 and 9 are the spare copies.
        let rig = Rig()
        let model = await rig.connected()
        model.selectDuplicates()
        await model.refresh()
        expect(Set(model.selection.keys) == [3, 9], "a refresh dropped good ticks")
        rig.fake.tabs = without(5)
        await model.refresh()
        expect(Set(model.selection.keys) == [9], "the last copy stayed ticked: \(model.selection.keys.sorted())")

        // A tick the person made, before or after the button, is theirs.
        let own = Rig()
        let mine = await own.connected()
        mine.select(3, true)
        mine.selectDuplicates()
        mine.select(9, false)
        mine.select(9, true)
        own.fake.tabs = without(5, 10)
        await mine.refresh()
        expect(Set(mine.selection.keys) == [3, 9], "a tick by hand was dropped")

        // Without a refresh in between.
        let stale = Rig()
        let old = await stale.connected()
        old.selectDuplicates()
        old.ask(.close)
        stale.fake.tabs = without(5)
        await old.confirm()
        expect(stale.fake.count("close") == 0 && !old.running && old.outcome == nil, "closed the last copy")
        expect(Set(old.selection.keys) == [9] && old.entries?.count == 10 && old.note?.contains("nothing was closed") == true,
               "not explained: \(old.note ?? "nil")")
        old.ask(.close)
        await old.confirm()
        expect(stale.fake.sent.map { $0.map(\.tab) } == [[9]] && old.outcome?.allDone == true, "the second try")

        // No fresh list, so nothing is sent.
        let blind = Rig()
        let unread = await blind.connected()
        unread.selectDuplicates()
        unread.ask(.close)
        blind.fake.listError = .timedOut
        await unread.confirm()
        expect(blind.fake.count("close") == 0 && unread.outcome?.counts == [.notSent: 2] && !unread.running, "closed unseen")

        // Two different long addresses can look the same once cut.
        let cut = "https://cut.example.com/" + String(repeating: "a", count: 1976)
        let long = Rig([tab(1, "One", cut), tab(2, "Two", "https://b.example.com/")])
        let page = await long.connected()
        page.select(1, true)
        page.select(2, true)
        long.fake.tabs = [tab(1, "Another page", cut), tab(2, "Two", "https://b.example.com/")]
        await page.refresh()
        expect(Set(page.selection.keys) == [2], "a tick moved to another page: \(page.selection.keys.sorted())")
    }

    @MainActor static func actions() async {
        let rig = Rig()
        let model = await rig.connected()
        model.ask(.close)
        expect(model.question == nil, "question without a selection")
        for id in [1, 2, 4, 7] { model.select(id, true) }
        await model.confirm()
        model.ask(.close)
        await settle()
        expect(rig.fake.changes == 0 && !model.running, "acted without a confirmation")
        let question = model.question!
        expect(question.heading == "Close 4 tabs in 2 windows?" && question.button == "Close 4 tabs", question.heading)
        expect(question.sensitive == 4 && question.active == 2 && question.pinned == 2 && question.audible == 1, "counts")
        expect(question.warning == "4 of these tabs are active, pinned or playing sound (2 active, 2 pinned, 1 playing sound).",
               question.warning ?? "nil")
        expect(question.wholeWindows == 0 && question.consequences.contains { $0.contains("Cmd+Shift+T") }, "consequences")
        model.cancel()
        await model.confirm()
        expect(rig.fake.changes == 0, "a cancelled question ran")

        model.clearSelection()
        for id in [7, 8, 9, 10, 11] { model.select(id, true) }
        model.ask(.close)
        expect(model.question?.wholeWindows == 1
               && model.question?.consequences.contains("Every tab of 1 window is selected, so that window closes too.") == true,
               "whole window")
        model.ask(.suspend)
        expect(model.question?.consequences.contains("Active tabs are not suspended.") == true
               && model.question?.consequences.contains { $0.contains("window closes") } == false, "suspend words")

        // Double confirm, every outcome.
        model.cancel()
        model.clearSelection()
        for id in 2...8 { model.select(id, true) }
        rig.fake.answers = [3: .missing, 4: .changed, 5: .active, 6: .failed, 7: .notKnown, 8: .notSent]
        rig.fake.actionSeconds = 0.05
        model.ask(.close)
        async let first: Void = model.confirm()
        await settle(10)
        expect(model.running && model.activity == .closing, "not marked as running")
        model.select(9, true)
        model.ask(.suspend)
        async let second: Void = model.confirm()
        _ = await (first, second)
        expect(rig.fake.count("close") == 1 && rig.fake.count("suspend") == 0 && !model.running, "one run per confirmation")
        expect(rig.fake.sent[0].map(\.tab) == Array(2...8) && rig.fake.sent[0][0].url == sample()[1].url, "targets")
        let outcome = model.outcome!
        expect(outcome.counts == [.done: 1, .missing: 1, .changed: 1, .active: 1, .failed: 1, .notKnown: 1, .notSent: 1],
               "\(outcome.counts)")
        expect(outcome.title == "Check in the browser" && !outcome.allDone && outcome.lines.count == 7, "\(outcome.lines)")
        expect(outcome.lines[0] == "1 tab was closed." && outcome.lines[5].contains("may or may not"), "\(outcome.lines)")
        expect(model.selection.isEmpty && model.entries?.count == 10, "selection or list after a run")

        expect(BrowserCareOutcomeSummary(kind: .close, counts: [.notKnown: 2]).title == "Check in the browser", "not known is not done")
        expect(BrowserCareOutcomeSummary(kind: .close, counts: [.done: 1, .failed: 1]).title == "Partly done", "partly")
        expect(BrowserCareOutcomeSummary(kind: .suspend, counts: [.active: 1]).title == "Nothing suspended", "nothing")
        expect(BrowserCareOutcomeSummary(kind: .suspend, counts: [.done: 2]).lines == ["2 tabs were suspended."], "done words")

        // A result missing from the answer is not done; a nil list drops the old one.
        rig.fake.actionSeconds = 0
        rig.fake.answers = [:]
        rig.fake.shortResults = true
        rig.fake.listAfterAction = false
        model.select(9, true)
        model.select(10, true)
        model.ask(.suspend)
        await model.confirm()
        expect(rig.fake.count("suspend") == 1 && model.outcome?.counts == [.done: 1, .notKnown: 1], "\(model.outcome!.counts)")
        expect(model.entries == nil && model.visible.isEmpty && model.selection.isEmpty && model.connected, "old list kept")
        await model.refresh()
        expect(model.entries != nil, "refresh after a nil list")

        rig.fake.shortResults = false
        for (error, expected) in [(BrowserCareError.busy, BrowserCareOutcome.notSent), (.notConnected, .notSent),
                                  (.extensionFailed(.badRequest), .notSent), (.timedOut, .notKnown), (.connectionLost, .notKnown)] {
            rig.fake.actionError = error
            model.select(9, true)
            model.ask(.close)
            await model.confirm()
            expect(model.outcome?.counts == [expected: 1] && !model.outcome!.allDone && model.entries != nil, "\(error)")
        }
        model.dismissOutcome()
        expect(model.outcome == nil, "hide")

        let cutOff = Rig()
        cutOff.fake.truncated = true
        let short = await cutOff.connected()
        expect(short.truncated, "truncated")
        for id in 1...6 { short.select(id, true) }
        short.ask(.close)
        expect(short.question?.consequences.contains { $0.hasPrefix("Every listed tab of 1 window") } == true, "truncated wording")

        expect(short.usage == nil && short.usageText.hasSuffix("not measured") && cutOff.fake.count("usage") == 0, "measured by itself")
        short.cancel()
        await short.measure()
        expect(short.usageText.contains("memory") && short.usageText.contains("14% of one core"), short.usageText)
        cutOff.fake.memory = nil
        await short.measure()
        expect(short.usageText == "Chrome's total: Not available", short.usageText)
    }

    @MainActor static func interrupted() async {
        // Lost during a question.
        let asking = Rig()
        var model = await asking.connected()
        model.select(3, true)
        model.ask(.close)
        asking.fake.emit(.listening)
        await settle()
        expect(model.question == nil && model.entries == nil && model.selection.isEmpty, "question of an old connection")
        expect(model.note?.contains("ended") == true, "loss not said")
        asking.fake.emit(.connected(version: "1.0.0"))
        await settle()
        await model.confirm()
        expect(asking.fake.changes == 0 && model.entries != nil, "old question ran on the new connection")

        // Lost during an action: the result is told, the old list goes.
        let acting = Rig()
        model = await acting.connected()
        model.select(3, true)
        model.ask(.close)
        acting.fake.actionSeconds = 0.08
        acting.fake.answers = [3: .notKnown]
        let run = Task { await model.confirm() }
        await settle(10)
        acting.fake.emit(.listening)
        await settle(10)
        await run.value
        expect(!model.connected && model.entries == nil && model.outcome?.counts == [.notKnown: 1] && !model.running,
               "a list of the old connection came back")
        acting.fake.emit(.connected(version: "1.0.0"))
        await settle()
        expect(model.outcome != nil && model.entries != nil, "a shown result vanished")

        // A new connection during an action: its own list is read, not the old answer.
        let again = Rig()
        model = await again.connected()
        model.select(3, true)
        model.ask(.suspend)
        again.fake.actionSeconds = 0.1
        let second = Task { await model.confirm() }
        await settle(10)
        again.fake.emit(.listening)
        again.fake.emit(.connected(version: "1.0.0"))
        await settle(10)
        await second.value
        expect(model.entries != nil && again.fake.count("list") == 2, "no fresh list: \(again.fake.count("list"))")

        // A late list of an old connection is dropped.
        let late = Rig()
        late.fake.listSeconds = 0.08
        late.model.appear()
        late.fake.emit(.connected(version: "1.0.0"))
        await settle(10)
        expect(late.model.reading, "reading")
        late.fake.emit(.listening)
        await settle(120)
        expect(late.model.entries == nil && !late.model.reading, "late list shown")
    }

    static func many(_ count: Int) -> [BrowserCareTab] {
        (1...count).map { n in
            tab(n, "Invented article number \(n % 700) about tidy desks",
                "https://site\(n % 137).example.com/articles/\(n % 900)/a-rather-long-readable-address?ref=list",
                window: 1 + n / 180, days: n % 11 == 0 ? nil : Double(n % 40), discarded: n % 5 == 0)
        }
    }

    @MainActor static func large() async {
        let rig = Rig(many(2000))
        let started = Date()
        let model = await rig.connected()
        let listing = Date().timeIntervalSince(started)
        let next = Date()
        for sort in BrowserCarePageModel.Sort.allCases { model.sort = sort }
        model.sort = .window
        for filter in BrowserCarePageModel.Filter.allCases { model.filter = filter }
        model.filter = .all
        for text in ["site1", "tidy desks", "number 42", ""] { model.search = text }
        model.selectUnused()
        model.selectDuplicates()
        model.ask(.suspend)
        let arranging = Date().timeIntervalSince(next)
        print(String(format: "2,000 tabs: listed in %.3f s, four sorts, four filters, four searches and both ticks in %.3f s",
                     listing, arranging))
        expect(model.entries?.count == 2000 && listing < 2 && arranging < 3, "2,000 tabs are slow")
    }

    @MainActor static func hostile() {
        let entries = BrowserCareEntry.list([
            tab(1, "evil\u{202E}fdp.exe\nsecond line\u{0}", "https://a.example.com/\u{202E}gnp\n.x"),
            tab(2, "", "https://b.example.com/"), tab(3, "   \u{200B} ", "data:text/html,<script>x</script>"),
            tab(4, "**bold** [link](https://example.test) %@ %d", "https://c.example.com/%@"),
        ], now: base)
        for entry in entries {
            for text in [entry.title, entry.address] {
                expect(!text.unicodeScalars.contains { $0.value < 32 || (0x202A...0x202E).contains($0.value) }, "control character")
            }
        }
        expect(entries[1].title == "Untitled" && entries[2].title == "Untitled", "empty title")
        expect(entries[3].title == "**bold** [link](https://example.test) %@ %d", "title changed")
    }

    // MARK: pictures

    /// The page at the size it has in the smallest window. `down` scrolls that many points.
    @MainActor static func picture(_ model: BrowserCarePageModel, _ name: String, width: CGFloat = 643,
                                   down: CGFloat = 0, still check: @MainActor () -> Void = {}) async throws {
        let size = CGSize(width: width, height: 590)
        let host = NSHostingView(rootView: BrowserCarePane(model: model)
            .background(Color(red: 0.044, green: 0.061, blue: 0.125)).environment(\.colorScheme, .dark))
        // Never ordered on screen, so it says it is visible, as the app's window would.
        let window = PretendWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                                   backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        // The window decides the size, as in the app.
        host.sizingOptions = []
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        for round in 0..<14 {
            host.layoutSubtreeIfNeeded()
            if down > 0, round == 6 || round == 10, let scroll = scrollView(in: host), let document = scroll.documentView {
                let end = max(0, min(down, document.frame.height - scroll.contentView.bounds.height))
                scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? end : document.frame.height - end))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: ".build/care-\(name).png"))
        // Before the teardown, which is the page leaving the screen.
        check()
        window.contentView = nil
    }

    @MainActor static func scrollView(in view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView { return found }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    @MainActor static func pictures() async throws {
        let fresh = Rig()
        fresh.fake.host = .absent
        fresh.model.appear()
        try await picture(fresh.model, "setup-fresh")
        expect(fresh.model.host == .absent && !fresh.model.connected && fresh.fake.changes == 0, "not the fresh setup")
        try await picture(fresh.model, "setup-fresh-end", down: 2000)
        fresh.model.appear()
        fresh.model.askConnect()
        try await picture(fresh.model, "setup-question")
        expect(fresh.fake.changes == 0, "picture wrote a file")

        let waiting = Rig()
        waiting.model.appear()
        await settle()
        expect(waiting.model.host == .current && waiting.model.state == .listening, "not waiting for the click")
        try await picture(waiting.model, "setup-waiting")
        try await picture(waiting.model, "setup-waiting-end", down: 2000)

        let foreign = Rig()
        foreign.fake.host = .foreign
        foreign.model.appear()
        try await picture(foreign.model, "setup-foreign")
        expect(foreign.model.host == .foreign, "not foreign")

        func shown(_ rig: Rig, _ name: String, width: CGFloat = 643, down: CGFloat = 0,
                   prepare: @MainActor (BrowserCarePageModel) async -> Void = { _ in }) async throws {
            _ = await rig.connected()
            await prepare(rig.model)
            try await picture(rig.model, name, width: width, down: down) {
                expect(rig.model.connected && rig.model.entries != nil, "\(name): lost the state")
            }
        }
        try await shown(Rig(), "list")
        try await shown(Rig(), "rows", down: 310) { model in
            model.selectDuplicates()
            expect(model.selection.count == 2, "rows selection")
        }
        try await shown(Rig(), "close-confirmation") { model in
            for id in [1, 4, 7, 8, 9, 10, 11] { model.select(id, true) }
            model.ask(.close)
            expect(model.question?.warning != nil && model.question?.wholeWindows == 1, "not the warning question")
        }
        let mixed = Rig()
        mixed.fake.answers = [3: .missing, 4: .changed, 6: .failed, 8: .notKnown]
        try await shown(mixed, "result-mixed") { model in
            await model.measure()
            for id in [2, 3, 4, 6, 8] { model.select(id, true) }
            model.ask(.close)
            await model.confirm()
            expect(model.outcome?.title == "Check in the browser", "not the mixed result")
        }
        let wide = Rig()
        wide.fake.truncated = true
        try await shown(wide, "wide", width: 1000) { model in
            await model.measure()
            model.select(3, true)
        }
    }
}
