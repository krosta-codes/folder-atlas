// sources: Scan.swift Rules.swift SafeTrash.swift Duplicates.swift KeepOne.swift Review.swift Records.swift ReviewPane.swift
import AppKit
import SwiftUI

// Stand-ins for the app's shell, which cannot be compiled next to a second entry point.
enum Pane {
    case duplicates, cleanup
    var light: Color { self == .duplicates ? Color(red: 1, green: 0.73, blue: 0.62) : Color(red: 0.92, green: 0.71, blue: 1) }
}
struct ScanView: View {
    let pane: Pane
    let title: String
    let progress: ScanProgress
    let stop: () -> Void
    var body: some View { Text(title) }
}
struct AtlasIntro: View {
    let pane: Pane
    let message: String?
    let label: String
    let action: () -> Void
    var body: some View { Text(label) }
}
extension View {
    func atlasPanel() -> some View {
        background(Color(red: 0.055, green: 0.076, blue: 0.14).opacity(0.78))
            .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 21, style: .continuous).strokeBorder(.white.opacity(0.12)))
    }
}

/// The injected move: renames into a folder of this test, never the real Trash.
final class FakeTrash: @unchecked Sendable {
    let folder: URL
    private let lock = NSLock()
    private var calls = 0
    let pause: DispatchSemaphore?
    init(_ folder: URL, pause: DispatchSemaphore? = nil) { self.folder = folder; self.pause = pause }
    var count: Int { lock.withLock { calls } }
    func move(_ ticket: TrashTicket) throws -> URL {
        try validatedTrashMove(ticket) { source in
            let destination = folder.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: source, to: destination)
            lock.withLock { calls += 1 }
            pause?.wait()
            return destination
        }
    }
}

@main struct DuplicatePaneCheck {
    @MainActor static func wait(_ condition: () -> Bool) async {
        for _ in 0..<600 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        fatalError("Timed out")
    }

    @MainActor static func render(_ view: some View, _ size: CGSize, _ name: String) async throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .background(Color(red: 0.044, green: 0.061, blue: 0.125)).environment(\.colorScheme, .dark))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("No image for \(name)") }
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/dup-\(name).png"))
    }

    @MainActor static func main() async throws {
        UserDefaults.standard.register(defaults: ["saveActivity": true])
        let suite = "atlas.fixture." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let fm = FileManager.default
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("atlas-dup-" + UUID().uuidString, isDirectory: true)
        let root = base.appendingPathComponent("Sample", isDirectory: true)
        let bin = base.appendingPathComponent("moved", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        func file(_ path: String, _ contents: String, day: Double) throws -> URL {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_750_000_000 + day * 86_400)], ofItemAtPath: url.path)
            return url
        }
        // Sizes descend, so the groups keep this order.
        let video = String(repeating: "v", count: 24_000), report = String(repeating: "r", count: 9_000)
        let photo = String(repeating: "p", count: 4_000), notes = String(repeating: "n", count: 900)
        let longName = "Quarterly planning notes from the offsite with every department, final version after review (copy 2).txt"
        var a = [URL](), b = [URL](), c = [URL](), d = [URL]()
        func rebuild() throws {
            try? fm.removeItem(at: root)
            a = try [file("Movies/holiday.mov", video, day: 1), file("Downloads/holiday.mov", video, day: 2),
                     file("Desktop/holiday copy.mov", video, day: 3)]
            b = try [file("Documents/report.pdf", report, day: 1), file("Downloads/report (1).pdf", report, day: 4)]
            c = try [file("Pictures/beach.jpg", photo, day: 1), file("Desktop/beach.jpg", photo, day: 5)]
            d = try [file("Documents/notes.txt", notes, day: 1), file("Documents/Archive/" + longName, notes, day: 2),
                     file("Desktop/notes.txt", notes, day: 3)]
            precondition(chflags(c[0].path, UInt32(UF_HIDDEN)) == 0)
            try? fm.removeItem(at: base.appendingPathComponent("outside"))
            try fm.linkItem(at: d[0], to: base.appendingPathComponent("outside"))
        }

        let state = ReviewState()
        state.records = Records(defaults)
        func scan() async throws {
            try rebuild()
            state.query = ""
            state.run(root, duplicates: true)
            await wait { state.job == nil }
        }
        func key(_ urls: some Sequence<URL>) -> Set<String> { Set(urls.map(\.path)) }
        func item(_ url: URL) -> Finding { state.report!.items.first { $0.url.path == url.path }! }
        func group(_ url: URL) -> [Finding] { state.duplicateGroups().first { $0.contains { $0.url.path == url.path } }! }
        func select(_ url: URL) { state.setSelected(item(url), true, in: group(url)) }
        func move(_ trash: FakeTrash, moved: @escaping ([URL]) -> Void = { _ in }) async {
            state.perform = { try trash.move($0) }
            state.prepareMove()
            await wait { !state.planning }
            precondition(state.plan != nil, state.message ?? "no plan")
            state.moveDuplicates(moved: moved)
        }

        // Tickets exist after a scan, and nothing is selected.
        state.selection = [URL(fileURLWithPath: "/private/tmp/stale")]
        try await scan()
        precondition(state.report!.groups == 4 && state.report!.items.count == 10 && state.selection.isEmpty && state.plan == nil)
        precondition(state.report!.items.filter { $0.ticket == nil }.count == 2)
        precondition(item(c[0]).blocked == "Protected, stays in place" && item(d[0]).blocked == "Hard linked, stays in place")
        precondition(item(a[0]).ticket != nil && item(a[0]).modified == Date(timeIntervalSince1970: 1_750_086_400))
        try await render(DuplicateResults(root: root, report: state.report!, state: state).atlasPanel(), CGSize(width: 600, height: 900), "groups")
        try await render(DuplicateResults(root: root, report: state.report!, state: state).atlasPanel(), CGSize(width: 595, height: 520), "narrow")

        // Blocked files and the last copy cannot be selected; the blocked one counts as the copy that stays.
        state.setSelected(item(c[0]), true, in: group(c[0]))
        precondition(state.selection.isEmpty)
        select(c[1]); precondition(state.selection == [item(c[1]).url])
        state.selection = []
        select(a[0]); select(a[1]); select(a[2])
        precondition(key(state.selection) == key([a[0], a[1]]) && !state.canSelect(item(a[2]), in: group(a[2])))
        select(b[0]); select(b[1])
        precondition(state.selection.count == 3)
        // planKeepOne still guards a selection the checkboxes would not allow.
        state.selection = Set(group(a[0]).map(\.url))
        state.prepareMove()
        await wait { !state.planning }
        precondition(state.plan == nil && !state.showBatch && state.message!.hasPrefix("Nothing moved"))

        // A filter clears the selection, shows whole groups and limits both buttons to them.
        state.selectAll(but: .newest)
        precondition(key(state.selection) == key([a[0], a[1], b[0], d[1]]), "newest: \(state.selection.map(\.lastPathComponent))")
        state.selectAll(but: .oldest)
        precondition(key(state.selection) == key([a[1], a[2], b[1], c[1], d[1], d[2]]))
        state.query = "Movies"
        precondition(state.selection.isEmpty && state.duplicateGroups().count == 1 && state.duplicateGroups()[0].count == 3)
        state.selectAll(but: .newest)
        precondition(key(state.selection) == key([a[0], a[1]]))
        state.query = "nothing matches this"
        precondition(state.selection.isEmpty && state.duplicateGroups().isEmpty)
        state.selectAll(but: .newest)
        precondition(state.selection.isEmpty)
        try await render(DuplicateResults(root: root, report: state.report!, state: state).atlasPanel(), CGSize(width: 600, height: 420), "empty")

        // A selected file that changed after the scan stays; the others move.
        try await scan()
        select(a[0]); select(a[1]); select(b[0])
        try await render(DuplicateResults(root: root, report: state.report!, state: state).atlasPanel(), CGSize(width: 600, height: 700), "selection")
        try Data(String(repeating: "x", count: 24_000).utf8).write(to: a[0])
        var trash = FakeTrash(bin)
        state.perform = { [trash] in try trash.move($0) }
        state.prepareMove()
        await wait { !state.planning }
        precondition(state.showBatch && state.plan?.sources.count == 3 && trash.count == 0)
        try await render(DuplicateReview(state: state) { _ in }, CGSize(width: 568, height: 488), "confirm")
        var gone = [String]()
        state.moveDuplicates { urls in
            precondition(!state.report!.items.contains { urls.contains($0.url) }, "owner told before the results dropped it")
            gone += urls.map(\.path)
        }
        precondition(state.moving != nil && !state.isOutdated(without: [d[0].standardizedFileURL]), "another page must not end a running move")
        await wait { state.moving == nil }
        precondition(state.isOutdated(without: [d[0].standardizedFileURL]) && !state.isOutdated(without: [a[1].standardizedFileURL]))
        precondition(key(state.outcomes.compactMap { $0.destination == nil ? $0.source : nil }) == key([a[0]]))
        precondition(state.outcomes.first { $0.destination == nil }!.failure!.contains("changed since the scan"))
        precondition(Set(gone) == key([a[1], b[0]]) && trash.count == 2 && state.movedCount == 2)
        precondition(state.selection.isEmpty && state.plan == nil && state.message != nil)
        // The report lost the moved files and the group that has one file left.
        precondition(state.report!.groups == 3 && state.report!.items.count == 7)
        precondition(!state.report!.items.contains { [a[1].path, b[0].path, b[1].path].contains($0.url.path) })
        precondition(state.records.history.first.map { $0.kind == "Moved to Trash" && $0.files == 2 && $0.bytes == 33_000 } == true)
        try await render(DuplicateReview(state: state) { _ in }, CGSize(width: 568, height: 488), "receipt")

        // A kept copy that changed after the plan keeps the selected file.
        try await scan()
        select(b[0])
        trash = FakeTrash(bin)
        state.perform = { [trash] in try trash.move($0) }
        state.prepareMove()
        await wait { !state.planning }
        try Data(String(repeating: "x", count: 9_000).utf8).write(to: b[1])
        state.moveDuplicates { _ in fatalError("Nothing may move") }
        await wait { state.moving == nil }
        precondition(trash.count == 0 && fm.fileExists(atPath: b[0].path))
        precondition(state.outcomes.count == 1 && state.outcomes[0].failure!.contains("no longer matches"))

        // Stop during the first move reaches the mover; the rest stays.
        try await scan()
        state.selectAll(but: .newest)
        let pause = DispatchSemaphore(value: 0)
        trash = FakeTrash(bin, pause: pause)
        await move(trash)
        await wait { trash.count == 1 }
        try await render(DuplicateReview(state: state) { _ in }, CGSize(width: 568, height: 488), "moving")
        state.moving!.cancel()
        for _ in 0..<5 { pause.signal() }
        await wait { state.moving == nil }
        precondition(trash.count == 1 && state.outcomes.count == 4)
        precondition(state.outcomes.filter { $0.destination == nil && $0.failure!.contains("stopped") }.count == 3)
        precondition(state.outcomes.filter { $0.destination == nil }.allSatisfy { fm.fileExists(atPath: $0.source.path) })
        precondition(state.selection.isEmpty)

        // A thousand groups stay quick to lay out and select.
        var large = ReviewReport()
        for number in 1...1000 {
            for copy in 0..<3 {
                let url = root.appendingPathComponent("bulk/\(number)/copy \(copy).bin")
                large.items.append(Finding(url: url, bytes: 1_000_000, reason: "", ticket: item(a[0]).ticket, group: number,
                                           modified: Date(timeIntervalSince1970: Double(copy) * 86_400)))
            }
        }
        large.groups = 1000
        state.report = large
        state.message = nil
        let clock = ContinuousClock()
        let start = clock.now
        state.selectAll(but: .newest)
        precondition(state.selection.count == 2000)
        try await render(DuplicateResults(root: root, report: large, state: state).atlasPanel(), CGSize(width: 600, height: 600), "thousand")
        precondition(clock.now - start < .seconds(3), "slow: \(clock.now - start)")
        print("PASS scan tickets, nothing preselected, last copy, filter scope, changed files, stop, results after a move, renders")
    }
}
