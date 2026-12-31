// sources: Applications.swift LastUsed.swift
import AppKit
import SwiftUI

final class Reads: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var count = 0
    private(set) var main = 0
    func add(onMain: Bool) {
        lock.lock(); defer { lock.unlock() }
        count += 1
        if onMain { main += 1 }
    }
}

@main struct ApplicationsCheck {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Fixture.app")
        let mac = app.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: mac, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let exe = mac.appendingPathComponent("fixture")
        try Data([1]).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: app.path)
        let plist = app.appendingPathComponent("Contents/Info.plist")
        func write(_ key: String) throws {
            let dict = ["CFBundleIdentifier": key, "CFBundlePackageType": "APPL", "CFBundleExecutable": "fixture",
                        "CFBundleShortVersionString": "1.2"]
            try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0).write(to: plist, options: .atomic)
        }
        try write("com.example.Test")
        let item = AtlasApplication.info(app)!
        precondition(item.revalidated(roots: [root], ownBundle: nil, running: []))
        precondition(!item.revalidated(roots: [root], ownBundle: nil, running: [item.bundle]))
        precondition(!item.revalidated(roots: [root], ownBundle: item.bundle, running: []))
        precondition(!item.revalidated(roots: [mac], ownBundle: nil, running: []))
        let alias = root.appendingPathComponent("Alias.app")
        try fm.createSymbolicLink(at: alias, withDestinationURL: app)
        precondition(AtlasApplication.info(alias) == nil)
        try write(item.bundle)
        precondition(!item.revalidated(roots: [root], ownBundle: nil, running: []))
        try write("com.apple.Test")
        precondition(!AtlasApplication.info(app)!.eligible(roots: [root], ownBundle: nil, running: []))
        for key in ["com.example.Test", "org.fixture.Gone", "com.apple.System"] {
            try fm.createDirectory(at: root.appendingPathComponent(key), withIntermediateDirectories: false)
        }
        precondition(AtlasApplication.residues([root], installed: [item.bundle]).map(\.lastPathComponent) == ["org.fixture.Gone"])
        let xml = """
        <rss xmlns:sparkle="https://sparkle-project.org/xml-namespaces/sparkle"><channel>
        <item><sparkle:shortVersionString>1.10</sparkle:shortVersionString></item>
        <item><sparkle:channel>beta</sparkle:channel><enclosure sparkle:shortVersionString="4.0"/></item>
        <item><enclosure sparkle:shortVersionString="1.5"/></item></channel></rss>
        """
        precondition(AtlasAppcast.latest(Data(xml.utf8), current: "1.9") == "1.10")
        precondition(AtlasAppcast.latest(Data(xml.utf8), current: "1.10.0") == nil)
        precondition(AtlasApplication.trustedFeed("https://iterm2.com.example.org/appcasts/final_new.xml", bundle: "com.googlecode.iterm2") == nil)
        let good = "https://updates.example.com/stable/appcast.xml"
        precondition(AtlasApplication.trustedFeed(good, bundle: item.bundle)?.absoluteString == good)
        for bad in ["https://example.com.evil.net/appcast.xml", "http://example.com/appcast.xml",
                    "https://local@example.com/a.xml", "https://example.com:444/a.xml", good + "?id=foo",
                    "https://example.com/../appcast.xml", "https://example.local/a.xml", "https://127.0.0.1/a.xml"] {
            precondition(AtlasApplication.trustedFeed(bad, bundle: item.bundle) == nil)
        }
        let library = root.appendingPathComponent("Library")
        for folder in ["Caches", "Logs", "Preferences", "Saved Application State"] {
            try fm.createDirectory(at: library.appendingPathComponent(folder), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let logs = library.appendingPathComponent("Logs/" + item.bundle, isDirectory: true)
        let cache = library.appendingPathComponent("Caches/" + item.bundle, isDirectory: true)
        let prefs = library.appendingPathComponent("Preferences/" + item.bundle + ".plist")
        try fm.createDirectory(at: logs, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createSymbolicLink(at: cache, withDestinationURL: logs)
        try Data([1]).write(to: prefs)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: prefs.path)
        let selected = AppResidue.candidates(home: root, bundle: item.bundle)
        precondition(selected.map(\.url) == [logs, prefs])
        precondition(AppResidue.candidates(home: root, bundle: "../Logs").isEmpty)
        precondition(AppResidue.candidates(home: root, bundle: "com.apple.Test").isEmpty)
        try Data([1, 2]).write(to: prefs, options: .atomic)
        var calls: [URL] = []
        func simulate(_ allowed: Bool) -> Int {
            AppResidue.moveSelected(selected, home: root, bundle: item.bundle, allowed: { allowed }) { calls.append($0) }
        }
        precondition(simulate(false) == 0 && calls.isEmpty)
        precondition(simulate(true) == 1 && calls == [logs])
        try fm.moveItem(at: logs, to: root.appendingPathComponent("Original"))
        try fm.createSymbolicLink(at: logs, withDestinationURL: root)
        precondition(simulate(true) == 0 && calls == [logs])
        try await page(root.appendingPathComponent("page"))
        print("PASS app ownership, scope, process checks, signed feed URL restrictions, offline appcast, simulated residue actions, stale and linked paths, last opened filter on the page")
    }

    /// The real page over invented apps in a temporary folder.
    @MainActor static func page(_ home: URL) async throws {
        let fm = FileManager.default
        let folder = home.appendingPathComponent("Applications")
        let invented: [(name: String, daysAgo: Double?)] = [
            ("Amber Notes", 2), ("Cloud Sketch", nil), ("Harbor Mail", 120), ("Meadow Player", 230),
            ("Northern Lights Photo Studio Professional Edition", 800), ("Quill", nil)]
        for (index, entry) in invented.enumerated() {
            let app = folder.appendingPathComponent(entry.name + ".app")
            let mac = app.appendingPathComponent("Contents/MacOS")
            try fm.createDirectory(at: mac, withIntermediateDirectories: true)
            let exe = mac.appendingPathComponent("fixture")
            try Data([1]).write(to: exe)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: app.path)
            var dict = ["CFBundleIdentifier": "com.example.app\(index)", "CFBundlePackageType": "APPL",
                        "CFBundleExecutable": "fixture", "CFBundleShortVersionString": "2.\(index)"]
            if index == 0 { dict["SUFeedURL"] = "https://example.com/appcast.xml" }
            try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
        }
        let ages = Dictionary(uniqueKeysWithValues: invented.map { ($0.name + ".app", $0.daysAgo) })
        let reads = Reads()
        let model = AtlasAppsModel(home: home, writableRoots: [folder], systemRoots: []) { url, now in
            reads.add(onMain: Thread.isMainThread)
            return (ages[url.lastPathComponent] ?? nil).map { now.addingTimeInterval(-$0 * 86_400) }
        }
        func load() async throws {
            model.reload()
            while model.loading { try await Task.sleep(for: .milliseconds(10)) }
        }
        try await load()
        func names() -> [String] { model.listed.map(\.name) }
        precondition(names() == invented.map(\.name))
        model.age = .threeMonths
        precondition(names() == ["Harbor Mail", "Meadow Player", invented[4].name])
        model.age = .sixMonths
        precondition(names() == ["Meadow Player", invented[4].name])
        model.age = .oneYear
        precondition(names() == [invented[4].name])
        model.filter = "harbor"
        precondition(names().isEmpty, "search and age filter combine")
        model.age = .threeMonths
        precondition(names() == ["Harbor Mail"])
        model.age = .unknown
        precondition(names().isEmpty)
        model.filter = ""
        precondition(names() == ["Cloud Sketch", "Quill"])
        model.age = .oneYear
        model.tab = 1
        precondition(names() == ["Amber Notes"], "the age filter must not narrow the update list")
        model.tab = 0
        precondition(reads.count == invented.count && reads.main == 0, "one read per app, off the main thread")

        model.age = .all
        try await shot(model, width: 643, height: 694, "apps-all")
        model.age = .threeMonths
        try await shot(model, width: 810, height: 590, "apps-three-months")
        model.filter = "quill"
        try await shot(model, width: 643, height: 420, "apps-empty")
    }

    /// The real view, drawn by AppKit in a window that is never shown. Showing it reloads the model.
    @MainActor static func shot(_ model: AtlasAppsModel, width: CGFloat, height: CGFloat, _ name: String) async throws {
        let view = ApplicationsPane(model: model).background(Color(red: 0.044, green: 0.061, blue: 0.125))
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        for _ in 0..<30 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        while model.loading { try await Task.sleep(for: .milliseconds(10)) }
        host.layoutSubtreeIfNeeded()
        let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/\(name).png"))
        window.contentView = nil
    }
}
