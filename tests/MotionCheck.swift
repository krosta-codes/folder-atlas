// sources: AtlasPanel.swift
import AppKit
import SwiftUI

func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

@main struct MotionCheck {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        expect(!AtlasMotion.allowed && AtlasMotion.animation(AtlasMotion.pop) == nil, "motion is on without a request")
        expect(AtlasMotion.delay(at: -50) == 0 && AtlasMotion.delay(at: 200) < AtlasMotion.delay(at: 500)
               && AtlasMotion.delay(at: 90_000) <= 0.26, "stagger")
        try await compare("panel", settled: 1.4) { Text("Example").foregroundStyle(.white).padding(30).atlasPanel() }
        try await compare("ring", settled: 2) { AtlasRing(level: 0.7, color: .green, line: 11).frame(width: 90, height: 90) }
        try await compare("celebrate", settled: 2.2) {
            Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.mint).atlasCelebrate()
        }
        try await compare("wiper", settled: 4) { AtlasWiper() }
        try await compare("menu page", settled: 0.9) {
            Text("Example").foregroundStyle(.white).padding(30).atlasPage(from: 32, AtlasMotion.drift)
        }
        // It rests at the top of its last breath, so only stillness is compared.
        try await compare("hero", settled: 9.2, same: false) { AtlasHero(symbol: "envelope.open.fill") }
        try await closedPanel()
        try await pageChange()
        print("PASS motion: off means still, starts hidden, ends on the still picture, then rests, no old page behind the new one, ring fills again with the menu")
    }

    @MainActor static func compare(_ name: String, settled: Double, same: Bool = true,
                                   @ViewBuilder _ content: @escaping () -> some View) async throws {
        AtlasMotion.testing = false
        let still = Stage(content())
        await still.wait(0.2)
        let target = still.pixels()
        expect(target.contains { $0 > 40 }, "\(name): nothing drawn")
        AtlasMotion.testing = true
        let moving = Stage(content())
        await moving.wait(0.06)
        expect(difference(moving.pixels(), target) > 0.5, "\(name): no motion at the start")
        await moving.wait(settled)
        let end = moving.pixels()
        moving.save(name)
        if same { expect(difference(end, target) < 0.5, "\(name): ends \(difference(end, target)) away from the still picture") }
        await moving.wait(0.5)
        expect(difference(moving.pixels(), end) < 0.02, "\(name): still moving")
        AtlasMotion.testing = false
    }

    /// Red page to blue page, with quick changes back and forth. The two never mix.
    @MainActor static func pageChange() async throws {
        AtlasMotion.testing = true
        final class Pages: ObservableObject { @Published var number = 0 }
        struct Holder: View {
            @ObservedObject var pages: Pages
            var body: some View {
                ZStack {
                    Group { if pages.number.isMultiple(of: 2) { Color(red: 1, green: 0, blue: 0) } else { Color(red: 0, green: 0, blue: 1) } }
                        .atlasPage().id(pages.number)
                }
            }
        }
        let pages = Pages(), stage = Stage(Holder(pages: pages))
        await stage.wait(0.5)
        // The display's colours: a pure red page also has some blue in it.
        let blueInRed = stage.middle().1 / stage.middle().0
        pages.number = 1
        await stage.wait(0.5)
        let redInBlue = stage.middle().0 / stage.middle().1
        var between = 0
        for number in 2...7 {
            pages.number = number
            for _ in 0..<4 {
                await stage.wait(0.03)
                let (red, blue) = stage.middle()
                expect(number.isMultiple(of: 2) ? blue - red * blueInRed < 0.03 : red - blue * redInBlue < 0.03, "page \(number): old page visible, red \(red), blue \(blue)")
                if max(red, blue) > 0.03, max(red, blue) < 0.9 { between += 1 }
            }
        }
        expect(between > 0, "the page appears without a fade")
        await stage.wait(0.8)
        expect(stage.middle().1 > 0.9, "the last page is not fully shown")
        AtlasMotion.testing = false
    }

    /// The menu keeps its content alive while closed.
    @MainActor static func closedPanel() async throws {
        AtlasMotion.testing = true
        final class Menu: ObservableObject { @Published var shown = true }
        struct Holder: View {
            @ObservedObject var menu: Menu
            var body: some View {
                AtlasRing(level: 0.9, color: .green, line: 11).frame(width: 90, height: 90).environment(\.atlasShown, menu.shown)
            }
        }
        let menu = Menu(), stage = Stage(Holder(menu: menu))
        await stage.wait(2)
        let full = stage.pixels()
        menu.shown = false
        await stage.wait(2)
        expect(difference(stage.pixels(), full) > 0.5, "the ring stays full in the closed menu")
        menu.shown = true
        await stage.wait(2)
        expect(difference(stage.pixels(), full) < 0.1, "the ring does not fill again")
        AtlasMotion.testing = false
    }

    /// Mean difference per colour value.
    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255 }
        return zip(a, b).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count)
    }
}

@MainActor final class Stage {
    private let window: NSWindow, host: NSView
    init(_ content: some View) {
        let size = CGSize(width: 240, height: 180)
        host = NSHostingView(rootView: content.frame(width: size.width, height: size.height).background(.black)
            .environment(\.colorScheme, .dark))
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -4000, y: -4000), size: size), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        window.orderBack(nil)
    }
    deinit { MainActor.assumeIsolated { window.orderOut(nil) } }
    private func image() -> NSBitmapImageRep {
        let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }
    func pixels() -> [UInt8] {
        let image = image()
        return Array(UnsafeBufferPointer(start: image.bitmapData!, count: image.bytesPerRow * image.pixelsHigh))
    }
    /// Red and blue in the middle, as sRGB from 0 to 1.
    func middle() -> (Double, Double) {
        let image = image()
        let color = image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB)
        return (Double(color?.redComponent ?? -1), Double(color?.blueComponent ?? -1))
    }
    func save(_ name: String) {
        try? image().representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: ".build/motion-\(name).png"))
    }
    func wait(_ seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }
    }
}
