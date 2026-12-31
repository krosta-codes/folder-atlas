// sources: BrowserCleaning.swift BrowserData.swift AtlasPanel.swift LibraryReview.swift Scan.swift Cloud.swift Targeted.swift
import AppKit
import SwiftUI

#if !HEALTH_TEST
#error("Build with -D HEALTH_TEST, so no real browser profile can be read")
#endif

func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

/// Stands in for the engine with invented sites and records every call.
final class Fake: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls: [String: Int] = [:]
    private(set) var onMain = 0
    private(set) var previews: [BrowserPreview] = []
    private(set) var removed: [BrowserPreview] = []
    var profileList: [BrowserProfile] = []
    var backupList: [BrowserBackup] = []
    var removeOutcome: BrowserOutcome?
    var restoreOutcome = BrowserOutcome.restoredBackup

    private func note(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        calls[name, default: 0] += 1
        if Thread.isMainThread { onMain += 1 }
    }

    func count(_ name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls[name] ?? 0
    }

    var engine: BrowserCleaningEngine {
        // The real preview is pure: it only counts the list it is given.
        let counter = BrowserData(environment: .live)
        return BrowserCleaningEngine(
            profiles: { self.note("profiles"); return self.profileList },
            preview: { selection, profiles in
                self.note("preview")
                let found = counter.preview(selection, in: profiles)
                self.lock.lock()
                self.previews.append(found)
                self.lock.unlock()
                return found
            },
            remove: { preview in
                self.note("remove")
                self.removed.append(preview)
                Thread.sleep(forTimeInterval: 0.05)
                return preview.items.map {
                    BrowserResult(browser: $0.browser, profileName: $0.profileName, kind: $0.kind, database: $0.database,
                                  outcome: self.removeOutcome ?? .removed($0.counts))
                }
            },
            backups: { self.note("backups"); return self.backupList },
            restore: { backup in
                self.note("restore")
                return BrowserResult(browser: backup.browser, profileName: backup.profileName, kind: backup.kind,
                                     database: backup.original, outcome: self.restoreOutcome)
            },
            removeExpired: { _ in self.note("removeExpired"); return 0 })
    }
}

func profile(_ browser: BrowserKind, _ folderName: String, _ sites: [(String, [String], Int, Int)],
             cookieProblem: String? = nil) -> BrowserProfile {
    let folder = URL(fileURLWithPath: "/nonexistent/\(browser.rawValue)/\(folderName)")
    var cookies: [String: BrowserCounts] = [:], history: [String: BrowserCounts] = [:]
    for (_, hosts, cookieCount, visitCount) in sites {
        if cookieCount > 0 { cookies[hosts[0], default: BrowserCounts()].cookies += cookieCount }
        if visitCount > 0 { history[hosts[hosts.count - 1], default: BrowserCounts()] = BrowserCounts(pages: max(1, visitCount / 3), visits: visitCount) }
    }
    let identity = BrowserFileIdentity(device: 1, inode: 1)
    var result = BrowserProfile(browser: browser, folderName: folderName, folder: folder, databases: [
        BrowserDatabase(url: folder.appendingPathComponent("History"), kind: .history, identity: identity, hosts: history),
        BrowserDatabase(url: folder.appendingPathComponent("Cookies"), kind: .cookies, identity: identity,
                        hosts: cookieProblem == nil ? cookies : [:], problem: cookieProblem),
    ])
    result.sites = sites.map { name, hosts, cookieCount, visitCount in
        BrowserSite(name: name, hosts: hosts, cookies: cookieProblem == nil ? cookieCount : nil,
                    pages: visitCount > 0 ? max(1, visitCount / 3) : 0, visits: visitCount)
    }
    return result
}

let longName = "an-extremely-long-invented-subdomain-name-for-layout-checks.another-very-long-label.shop.example"

func sample() -> [BrowserProfile] {
    var sites: [(String, [String], Int, Int)] = [
        ("shop.example", ["shop.example", "www.shop.example"], 12, 34),
        ("news.example", ["news.example"], 3, 0),
        ("forum.example", ["forum.example"], 0, 210),
        (longName, [longName, "cdn." + longName], 1, 1),
    ]
    for number in 1...9 { sites.append(("garden\(number).example", ["garden\(number).example"], number, number * 2)) }
    return [profile(.chrome, "Default", sites), profile(.firefox, "abc.default", [("travel.example", ["travel.example"], 2, 5)])]
}

func backup(_ name: String, _ kind: BrowserDataKind, sites: Int) -> BrowserBackup {
    BrowserBackup(folder: URL(fileURLWithPath: "/nonexistent/backups/\(name)"),
                  original: URL(fileURLWithPath: "/nonexistent/chrome/Default/\(kind.title)"),
                  date: Date(timeIntervalSince1970: 1_800_000_000), kind: kind, browser: .chrome,
                  profileName: "Default", sites: sites)
}

@MainActor final class Rig {
    let fake = Fake()
    var safariAnswers = true
    var safariOpened = 0
    lazy var model = BrowserCleaningModel(engine: fake.engine, openSafari: { [unowned self] in
        safariOpened += 1
        return safariAnswers
    })

    init(_ profiles: [BrowserProfile] = sample(), backups: [BrowserBackup] = []) {
        fake.profileList = profiles
        fake.backupList = backups
    }

    func shown() async -> BrowserCleaningModel {
        await model.appear()
        await model.show()
        return model
    }

    func pick(_ site: String, _ kinds: [BrowserDataKind] = BrowserDataKind.allCases) async {
        for kind in kinds { model.select(site, kind, true) }
        await model.settle()
    }
}

/// Lets any stray task run before a "did not happen" check.
@MainActor func quiet() async { try? await Task.sleep(for: .milliseconds(120)) }

@main struct BrowserCleaningCheck {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        try await reading()
        await selecting()
        await removing()
        await restoring()
        await texts()
        try await pictures()
        print("PASS browser cleaning page: reading on request, confirmation, selection, results, restore, pictures")
    }

    @MainActor static func reading() async throws {
        let rig = Rig(backups: [backup("a", .cookies, sites: 2)])
        await rig.model.appear()
        expect(rig.fake.count("profiles") == 0 && rig.model.profiles == nil, "read before the press")
        expect(rig.fake.count("removeExpired") == 1 && rig.fake.count("backups") == 1, "opening")
        async let first: Void = rig.model.show()
        async let second: Void = rig.model.show()
        _ = await (first, second)
        expect(rig.fake.count("profiles") == 1, "a second press read twice")
        expect(rig.model.profiles?.count == 2 && rig.model.visible.count == 13, "list")
        expect(rig.model.selection.isEmpty && rig.model.summary == "No sites selected", "something preselected")
        expect(rig.fake.onMain == 0, "engine call on the main thread")
        rig.model.safari()
        expect(rig.safariOpened == 1 && !rig.model.safariFailed, "Safari")
        rig.safariAnswers = false
        rig.model.safari()
        expect(rig.model.safariFailed, "Safari failure hidden")

        let shared = BrowserCleaningModel.shared
        await shared.appear()
        await shared.show()
        shared.safari()
        expect(shared.profiles == [] && shared.backups.isEmpty && shared.safariFailed, "shared model is not inert")
    }

    @MainActor static func selecting() async {
        let rig = Rig()
        let model = await rig.shown()
        model.ask()
        expect(model.pending == nil, "question without a selection")
        await rig.pick("shop.example")
        await rig.pick("news.example", [.cookies])
        await rig.pick("forum.example", [.history])
        expect(model.preview?.totals.cookies == 15 && model.preview?.totals.visits == 244, "preview counts")
        expect(model.action == "Remove 15 cookies and 244 visits…", model.action)
        model.filter = "shop"
        expect(model.summary == "3 sites selected, 2 hidden by the filter", model.summary)
        model.filter = "www.shop"
        expect(model.visible.map(\.name) == ["shop.example"], "search by host")
        model.filter = ""
        expect(model.selection.count == 4 && model.summary == "3 sites selected", "selection lost by filtering")
        model.sort = .entries
        expect(model.visible.first?.name == "forum.example" && model.visible[1].name == "shop.example", "sort by entries")
        model.sort = .name
        expect(model.visible.first?.name == longName, "sort by name")

        model.ask()
        expect(model.pending != nil, "question")
        model.select("news.example", .cookies, false)
        expect(model.pending == nil, "question stayed after the selection changed")
        await model.settle()

        let other = model.profiles![1].id
        model.choose(other)
        expect(model.selection.isEmpty && model.preview == nil && model.visible.map(\.name) == ["travel.example"],
               "selection after a profile change")
        await rig.pick("travel.example", [.cookies])
        await model.show()
        expect(model.selection.isEmpty && model.preview == nil && model.profileID == other, "selection after reading again")

        // Two changes while one count runs: the last one wins.
        model.select("travel.example", .cookies, true)
        model.select("travel.example", .history, true)
        await model.settle()
        expect(model.preview?.totals.cookies == 2 && model.preview?.totals.visits == 5, "stale preview")
        expect(rig.fake.onMain == 0, "engine call on the main thread")

        let none = BrowserSite(name: "x.example", hosts: ["x.example"], cookies: 0, pages: 0, visits: 0)
        expect(BrowserCleaningModel.label(none, .cookies) == nil && BrowserCleaningModel.label(none, .history) == nil,
               "checkbox for nothing")
    }

    @MainActor static func removing() async {
        let rig = Rig()
        let model = await rig.shown()
        await model.confirmRemoval()
        expect(rig.fake.count("remove") == 0, "removed without a question")
        await rig.pick("shop.example")
        await model.confirmRemoval()
        expect(rig.fake.count("remove") == 0, "removed without the confirmation")
        model.ask()
        await quiet()
        expect(rig.fake.count("remove") == 0 && !model.running, "the action button removed by itself")
        model.cancel()
        await model.confirmRemoval()
        expect(rig.fake.count("remove") == 0, "cancelled question ran")

        model.ask()
        let asked = model.pending
        let reads = rig.fake.count("profiles"), lists = rig.fake.count("backups")
        let first = Task { await model.confirmRemoval() }
        await Task.yield()
        expect(model.running, "not marked as running")
        await model.confirmRemoval()
        await first.value
        expect(rig.fake.count("remove") == 1, "confirming twice ran twice")
        expect(rig.fake.removed.first == asked && asked == rig.fake.previews.last, "another preview ran than the one shown")
        expect(rig.fake.count("profiles") == reads + 1 && rig.fake.count("backups") == lists + 1, "not read again")
        expect(model.selection.isEmpty && model.preview == nil, "selection after a removal")
        expect(model.results.count == 2 && !model.running, "results")
        expect(rig.fake.onMain == 0, "engine call on the main thread")
    }

    @MainActor static func restoring() async {
        let old = backup("a", .history, sites: 0)
        let rig = Rig(backups: [old])
        await rig.model.appear()
        await rig.model.confirmRestore()
        rig.model.askRestore(old)
        await quiet()
        expect(rig.fake.count("restore") == 0, "restored without its confirmation")
        rig.model.cancel()
        await rig.model.confirmRestore()
        expect(rig.fake.count("restore") == 0, "cancelled restore ran")

        rig.model.askRestore(old)
        await rig.model.confirmRestore()
        expect(rig.fake.count("restore") == 1 && rig.fake.count("backups") == 2, "restore and backup list")
        expect(rig.fake.count("profiles") == 0, "restore read sites nobody asked to see")
        expect(rig.model.results.first?.text == "The backup was put back.", "restored text")

        await rig.model.show()
        await rig.pick("shop.example")
        rig.model.askRestore(old)
        await rig.model.confirmRestore()
        expect(rig.fake.count("profiles") == 2 && rig.model.selection.isEmpty, "lists after a restore")
        expect(rig.fake.onMain == 0, "engine call on the main thread")
    }

    @MainActor static func texts() async {
        let cases: [(BrowserOutcome, String, String)] = [
            (.refused("Google Chrome is running. Quit it first."), "Nothing changed", "Nothing was changed."),
            (.restored("The file did not pass its checks after the removal."), "Nothing changed", "The backup was put back"),
            (.restoreFailed("The file did not take the backup.", backup: "/nonexistent/backups/b"), "Problem",
             "/nonexistent/backups/b"),
        ]
        for (outcome, word, part) in cases {
            let rig = Rig()
            rig.fake.removeOutcome = outcome
            let model = await rig.shown()
            await rig.pick("shop.example", [.cookies])
            model.ask()
            await model.confirmRemoval()
            let result = model.results[0]
            expect(BrowserCleaningModel.look(result).word == word && result.text.contains(part), "\(word): \(result.text)")
            expect(BrowserCleaningModel.look(result).problem == (word == "Problem"), "look")
        }
    }

    // MARK: pictures

    @MainActor static func picture(_ model: BrowserCleaningModel, _ name: String, height: CGFloat? = nil) async throws {
        for width: CGFloat in [640, 420] {
            let content = BrowserCleaningSection(model: model).padding(20).frame(width: width)
                .environment(\.colorScheme, .dark)
            let measured = NSHostingView(rootView: content.fixedSize(horizontal: false, vertical: true)).fittingSize.height
            let size = CGSize(width: width, height: height ?? measured)
            let host = NSHostingView(rootView: content.frame(height: size.height, alignment: .top)
                .background(Color(red: 0.044, green: 0.061, blue: 0.125)))
            host.frame = CGRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("No image for \(name)") }
            host.cacheDisplay(in: host.bounds, to: image)
            host.cacheDisplay(in: host.bounds, to: image)
            try image.representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: ".build/browser-\(name)-\(Int(width)).png"))
            window.contentView = nil
        }
    }

    /// The whole page at the size it has in the smallest window.
    @MainActor static func page(_ model: BrowserCleaningModel) async throws {
        for sites in [false, true] {
            let tab = BrowserPane.Tab()
            tab.sites = sites
            let size = CGSize(width: 643, height: 590)
            let host = NSHostingView(rootView: BrowserPane(tab: tab, cleaning: model)
                .background(Color(red: 0.044, green: 0.061, blue: 0.125)).environment(\.colorScheme, .dark))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            // The window decides the size, as in the app.
            host.sizingOptions = []
            window.contentView = host
            host.frame = CGRect(origin: .zero, size: size)
            for _ in 0..<15 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: image)
            try image.representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: ".build/browser-page-\(sites ? "sites" : "storage").png"))
            window.contentView = nil
        }
    }

    @MainActor static func pictures() async throws {
        let backups = [backup("a", .cookies, sites: 3), backup("b", .history, sites: 0)]
        let rig = Rig(backups: backups)
        await rig.model.appear()
        try await picture(rig.model, "before")
        let model = rig.model
        await model.show()
        try await picture(model, "list")
        model.expanded = ["shop.example", longName]
        model.filter = "shop"
        try await picture(model, "long-names")
        model.expanded = []
        await rig.pick("shop.example")
        await rig.pick("news.example", [.cookies])
        model.filter = "shop"
        try await picture(model, "selection")
        model.filter = ""
        for number in 1...9 { await rig.pick("garden\(number).example", [.cookies]) }
        try await page(model)
        model.ask()
        try await picture(model, "confirm")
        await model.confirmRemoval()
        // A short list, so the results are easy to see.
        model.filter = "shop"
        try await picture(model, "done")
        for (name, outcome) in [("refused", BrowserOutcome.refused("Google Chrome is running. Quit it first.")),
                                ("problem", .restoreFailed("The file did not take the backup.",
                                                           backup: "/nonexistent/backups/2027-01-15_090000-ABCD1234"))] {
            rig.fake.removeOutcome = outcome
            await rig.pick("shop.example", [.cookies])
            model.ask()
            await model.confirmRemoval()
            try await picture(model, name)
        }
        await model.show()
        model.askRestore(backups[0])
        try await picture(model, "restore")

        let broken = Rig([profile(.chrome, "Default", [("shop.example", ["shop.example"], 0, 7)],
                                  cookieProblem: "Not available while it keeps changing. Close the browser and refresh.")])
        _ = await broken.shown()
        try await picture(broken.model, "unavailable")
        let none = Rig([])
        _ = await none.shown()
        try await picture(none.model, "no-browser")

        let many = (1...600).map { ("site\($0).example", ["site\($0).example"], 1, 2) }
        let large = Rig([profile(.chrome, "Default", many)])
        let started = Date()
        _ = await large.shown()
        large.model.sort = .entries
        large.model.filter = "site1"
        large.model.filter = ""
        await large.pick("site5.example")
        expect(Date().timeIntervalSince(started) < 1, "600 sites are slow")
    }
}
