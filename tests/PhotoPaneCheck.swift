// sources: Scan.swift Rules.swift SafeTrash.swift Duplicates.swift KeepOne.swift Review.swift Records.swift Visual.swift AtlasPanel.swift
import AppKit
import Darwin
import ImageIO
import InterfaceStudio
import SwiftUI

/// Invented pictures in a temporary folder. Every move is a rename inside it, nothing reaches the real Trash.
@main struct PhotoPaneCheck {
    static let fm = FileManager.default
    static let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    static let suite = "PhotoPaneCheck-" + UUID().uuidString
    static var bin: URL { root.appendingPathComponent("binned", isDirectory: true) }

    final class Gate: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    }

    static let binned: @Sendable (TrashTicket) throws -> URL = { ticket in
        try validatedTrashMove(ticket) { source in
            precondition(source.path.hasPrefix(root.path + "/"))
            let target = bin.appendingPathComponent(UUID().uuidString + "-" + source.lastPathComponent)
            try fm.moveItem(at: source, to: target)
            return target
        }
    }

    enum Scene { case dunes, window, harbour }

    /// A flat drawing per scene; `shift` moves and tints it a little, like a second shot.
    static func picture(_ url: URL, _ scene: Scene, shift: CGFloat = 0, taken: String? = nil, modified: Int) throws {
        let c = CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        func paint(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) { c.setFillColor(red: r, green: g, blue: b, alpha: 1) }
        let d = shift * 9
        switch scene {
        case .dunes:
            paint(0.93, 0.62, 0.38 + shift * 0.01); c.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
            paint(1, 0.93, 0.72); c.fillEllipse(in: CGRect(x: 520 + d, y: 340, width: 150, height: 150))
            paint(0.55, 0.26, 0.20); c.fillEllipse(in: CGRect(x: -260 + d, y: -240, width: 900, height: 480))
            paint(0.30, 0.13, 0.17); c.fillEllipse(in: CGRect(x: 260 + d, y: -330, width: 900, height: 500))
        case .window:
            paint(0.14, 0.17, 0.22); c.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
            paint(0.62, 0.79, 0.86); c.fill(CGRect(x: 90 + d, y: 130, width: 300, height: 380))
            paint(0.14, 0.17, 0.22); c.fill(CGRect(x: 232 + d, y: 130, width: 16, height: 380))
            paint(0.86, 0.52, 0.30); c.fill(CGRect(x: 520 + d, y: 90, width: 130, height: 150))
            paint(0.28, 0.55, 0.38); c.fillEllipse(in: CGRect(x: 480 + d, y: 220, width: 210, height: 230 + shift))
        case .harbour:
            paint(0.72, 0.82, 0.90); c.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
            paint(0.12, 0.33, 0.47); c.fill(CGRect(x: 0, y: 0, width: 800, height: 250))
            paint(0.82, 0.24, 0.20)
            for (i, x) in [60, 330, 560].enumerated() { c.fill(CGRect(x: CGFloat(x) + d, y: 250, width: 130, height: CGFloat(110 + i * 80))) }
            paint(0.96, 0.96, 0.94); c.fill(CGRect(x: 200 + d, y: 90, width: 320, height: 70))
        }
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        let exif = taken.map { [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: $0]] as CFDictionary }
        CGImageDestinationAddImage(dest, c.makeImage()!, exif)
        precondition(CGImageDestinationFinalize(dest))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(modified) * 86_400)],
                             ofItemAtPath: url.path)
    }

    /// Three dunes with capture dates (file dates run the other way), two windows without any.
    static func album(_ name: String) throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try picture(dir.appendingPathComponent("dunes-1.jpg"), .dunes, taken: "2026:05:03 18:00:00", modified: 30)
        try picture(dir.appendingPathComponent("dunes-2.jpg"), .dunes, shift: 1, taken: "2026:05:03 18:00:05", modified: 20)
        try picture(dir.appendingPathComponent("dunes-3.jpg"), .dunes, shift: 2, taken: "2026:05:03 18:00:09", modified: 10)
        try picture(dir.appendingPathComponent("window-1.jpg"), .window, modified: 5)
        try picture(dir.appendingPathComponent("window-2.jpg"), .window, shift: 1, modified: 6)
        return dir
    }

    @MainActor static func model(_ dir: URL, move: @escaping @Sendable (TrashTicket) throws -> URL = binned) async -> PhotoReview {
        let review = PhotoReview(records: Records(UserDefaults(suiteName: suite)!), move: move)
        await review.scan(dir)
        precondition(review.selection.isEmpty, "something is selected after a scan")
        return review
    }

    @MainActor static func photo(_ review: PhotoReview, _ name: String) -> VisualPhoto {
        guard let found = review.groups.joined().first(where: { $0.url.lastPathComponent == name }) else { fatalError("No " + name) }
        return found
    }

    @MainActor static func names(_ review: PhotoReview) -> Set<String> { Set(review.selection.map(\.lastPathComponent)) }

    @MainActor static func choose(_ review: PhotoReview, _ chosen: [String]) {
        for name in chosen { review.select(photo(review, name), true) }
        precondition(names(review) == Set(chosen), "could not select \(chosen)")
    }

    @MainActor static func move(_ review: PhotoReview) async {
        guard let work = review.confirmMove() else { fatalError("No plan") }
        await work.value
        precondition(review.selection.isEmpty && review.moving == nil, "something is selected after a move")
    }

    static func there(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }

    @MainActor static func selecting() async throws {
        let dir = try album("select")
        let locked = dir.appendingPathComponent("dunes-2.jpg")
        precondition(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(locked.path, 0) }
        let review = await model(dir)
        precondition(review.groups.map(\.count).sorted() == [2, 3], "grouping")
        for item in review.groups.joined() where item.url.lastPathComponent != "dunes-2.jpg" {
            precondition(item.ticket != nil && item.blocked == nil && item.bytes > 0)
        }
        let held = photo(review, "dunes-2.jpg")
        precondition(held.ticket == nil && held.blocked == "Cannot be moved: locked file")
        review.select(held, true)
        precondition(review.selection.isEmpty, "a photo without a ticket was selected")

        // Capture date where the whole group has one, file date otherwise.
        precondition(photoDates(review.groups[0]).taken != photoDates(review.groups[1]).taken)
        review.selectAll(but: .newest)
        precondition(names(review) == ["dunes-1.jpg", "window-1.jpg"], "\(names(review))")
        review.selectAll(but: .oldest)
        precondition(names(review) == ["dunes-3.jpg", "window-2.jpg"], "\(names(review))")
        review.clearSelection()
        precondition(review.selection.isEmpty)

        // The locked photo still counts as the one that stays.
        choose(review, ["dunes-1.jpg", "dunes-3.jpg", "window-1.jpg"])
        let last = photo(review, "window-2.jpg")
        let group = review.groups.first { $0.contains { $0.url == last.url } }!
        precondition(review.blocked(last, in: group) == "Stays: last one of this group")
        review.select(last, true)
        precondition(!review.selection.contains(last.url), "a whole group was selected")
        review.review()
        precondition(review.plan?.sources.count == 3 && review.message == nil)
    }

    @MainActor static func changedAfterScan() async throws {
        let dir = try album("changed")
        let review = await model(dir)
        choose(review, ["dunes-1.jpg", "dunes-2.jpg"])
        review.review()
        let edited = dir.appendingPathComponent("dunes-1.jpg")
        let handle = try FileHandle(forWritingTo: edited)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        await move(review)
        precondition(there(edited) && !there(dir.appendingPathComponent("dunes-2.jpg")), "changed photo was moved")
        let kept = review.receipt.filter { $0.outcome.destination == nil }
        precondition(kept.count == 1 && kept[0].outcome.failure?.contains("changed since the scan") == true)
        precondition(review.groups.map(\.count) == [2, 2], "groups after a partial move")
    }

    @MainActor static func otherDeleted() async throws {
        let dir = try album("deleted")
        let review = await model(dir)
        choose(review, ["window-1.jpg"])
        review.review()
        try fm.removeItem(at: dir.appendingPathComponent("window-2.jpg"))
        await move(review)
        precondition(there(dir.appendingPathComponent("window-1.jpg")), "the last photo was moved")
        precondition(review.receipt.count == 1 && review.receipt[0].outcome.destination == nil &&
                     review.receipt[0].outcome.failure?.contains("no other similar photo") == true)
        precondition(review.groups.count == 1 && review.groups[0].count == 3, "a group of one stayed listed")

        // Already gone before the button: the rule refuses and nothing is planned.
        review.sheet = nil
        choose(review, ["dunes-1.jpg"])
        for name in ["dunes-2.jpg", "dunes-3.jpg"] { try fm.removeItem(at: dir.appendingPathComponent(name)) }
        review.review()
        precondition(review.plan == nil && review.sheet == nil && review.message?.contains("no other similar photo") == true)
    }

    nonisolated static func wait(_ signal: DispatchSemaphore) { signal.wait() }

    @MainActor static func stopHalfway() async throws {
        let dir = try album("stop")
        try picture(dir.appendingPathComponent("dunes-4.jpg"), .dunes, shift: 3, taken: "2026:05:03 18:00:12", modified: 1)
        let gate = Gate()
        let review = await model(dir) { ticket in
            let target = try binned(ticket)
            gate.entered.signal()
            gate.release.wait()
            return target
        }
        var told = [URL]()
        review.didMove = { told += $0 }
        choose(review, ["dunes-1.jpg", "dunes-2.jpg", "dunes-3.jpg"])
        review.review()
        guard let work = review.confirmMove() else { fatalError("No plan") }
        await Task.detached { Self.wait(gate.entered) }.value
        review.stop()
        for _ in 0..<3 { gate.release.signal() }
        await work.value
        let moved = review.receipt.filter { $0.outcome.destination != nil }
        precondition(moved.count == 1 && review.receipt.count == 3, "Stop did not reach the move: \(moved.count) moved")
        precondition(review.receipt.filter { $0.outcome.failure?.contains("stopped") == true }.count == 2)
        precondition(told == [dir.appendingPathComponent("dunes-1.jpg")])
        precondition(review.groups.map(\.count).sorted() == [2, 3] && review.selection.isEmpty)
        let last = Records(UserDefaults(suiteName: suite)!).history.first
        precondition(last?.kind == "Moved to Trash" && last?.files == 1 && (last?.bytes ?? 0) > 0)
    }

    @MainActor static func shot(_ name: String, width: CGFloat, height: CGFloat?, _ view: some View) throws {
        let host = NSHostingView(rootView: view.frame(width: width, height: height)
            .background(Color(red: 0.055, green: 0.076, blue: 0.14)).environment(\.colorScheme, .dark))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("No image for " + name) }
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/photo-\(name).png"))
    }

    @MainActor static func renders() async throws {
        let dir = try album("Holiday picks")
        try picture(dir.appendingPathComponent("dunes-4-from-the-long-evening-walk-along-the-ridge.jpg"), .dunes,
                    shift: 3, taken: "2026:05:03 18:00:12", modified: 1)
        try picture(dir.appendingPathComponent("harbour-1.jpg"), .harbour, modified: 40)
        try picture(dir.appendingPathComponent("harbour-2.jpg"), .harbour, shift: 1, modified: 41)
        let locked = dir.appendingPathComponent("harbour-2.jpg")
        precondition(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(locked.path, 0) }
        let review = await model(dir)
        for item in review.groups.joined() {
            precondition(PhotoImages.card(item.url)?.width == PhotoImages.cardPixels, "card thumbnail")
        }
        precondition(PhotoImages.load(review.groups[0][0].url, pixels: 1600)?.width == 800, "larger view")
        precondition(PhotoImages.cache.totalCostLimit == 64 << 20)
        try shot("groups", width: 880, height: 900, SimilarPane(review: review))
        let held = review.groups.first { $0.contains { $0.ticket == nil } }!
        try shot("locked", width: 620, height: nil, PhotoGroupView(review: review, number: 2, group: held))
        try shot("larger", width: 724, height: nil, PhotoLargerSheet(photo: held[0]) {})
        review.selectAll(but: .newest)
        try shot("wide", width: 1180, height: 700, SimilarPane(review: review))
        try shot("selection", width: 880, height: 900, SimilarPane(review: review))
        try shot("narrow", width: 620, height: 760, SimilarPane(review: review))
        review.review()
        try shot("confirm", width: 520, height: nil, PhotoMoveSheet(review: review))
        let changed = review.plan!.sources[0]
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: changed.path)
        await move(review)
        try shot("receipt", width: 520, height: nil, PhotoMoveSheet(review: review))
        try shot("empty", width: 880, height: 600,
                 SimilarPane(review: PhotoReview(records: Records(UserDefaults(suiteName: suite)!), move: binned)))
    }

    @MainActor static func main() async throws {
        _ = NSApplication.shared
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: ".build", withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        try await selecting()
        try await changedAfterScan()
        try await otherDeleted()
        try await stopHalfway()
        try await renders()
        print("PASS tickets, nothing preselected, last photo stays, changed and lonely photos kept, Stop, groups after move, renders")
    }
}
