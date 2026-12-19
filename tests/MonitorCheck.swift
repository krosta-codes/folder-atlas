import SwiftUI

@main struct MonitorCheck {
    @MainActor static func main() throws {
        precondition(!MenuEntrance.animated(reduced: true, preference: false, lowPower: false))
        precondition(!MenuEntrance.animated(reduced: false, preference: true, lowPower: false))
        precondition(!MenuEntrance.animated(reduced: false, preference: false, lowPower: true))
        precondition(MenuEntrance.animated(reduced: false, preference: false, lowPower: false))
        precondition(MenuEntrance.delay(0) == 0 && MenuEntrance.delay(8) < 0.3)
        for i in 1...8 { precondition(MenuEntrance.delay(i) > MenuEntrance.delay(i-1)) }
        var data = MonitorSnapshot()
        precondition(data.used == nil && !data.low && data.ram == nil)
        precondition(MonitorSnapshot.fraction(4, of: 0) == nil)
        precondition(MonitorSnapshot.fraction(-1, of: 10) == nil)
        precondition(MonitorSnapshot.fraction(9, of: 6) == 1)
        data.capacity = 500_000_000_000
        data.free = 50_000_000_000
        precondition(data.low)
        data.free = 68_200_000_000
        precondition(!data.low)
        let old: [String: UInt64] = ["en0.in":10, "en0.out":30]
        let now: [String: UInt64] = ["en0.in":210, "en0.out":30]
        precondition(MonitorSnapshot.rate(".out", now, old, 2) == "0 B/s")
        precondition(MonitorSnapshot.rate(".in", now, old, 2).hasPrefix("100"))
        precondition(MonitorSnapshot.rate(".in", old, now, 2) == "Unavailable")
        for value in 0..<24 { data.remember(Double(value)) }
        precondition(data.history.count == 16 && data.history.first == 8)
        data.history = [5,10,14,67,26,34,10,40,9,47,19,26]
        data.memory = 8_100_000_000
        data.totalMemory = 17179869184
        data.cpu = "26%"
        data.incoming = "3.2 MB/s"
        data.outgoing = "96 KB/s"
        data.battery = "72%"
        data.power = "Charging"
        var normal = Data()
        for (name, hover) in [("overview",nil), ("hover",MonitorAction.memory), ("missing",.network), ("busy",.scan)] {
            let view = MonitorDashboard(data: name == "missing" ? MonitorSnapshot() : data,
                scanner: name == "busy", activity: name == "busy" ? "Cleanup candidates" : "Startup disk",
                recent: "Today at 11:24", suggestion: name == "busy" ? "Scan in progress" : "Check storage and review old files.",
                scanning: name == "busy", previewHover: hover) { _ in fatalError("Render must never invoke actions") }
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let cg = renderer.cgImage, cg.width == 816, cg.height < 1300,
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                fatalError("Unexpected menu bounds")
            }
            if name == "overview" { normal = png }
            if name == "hover" { precondition(normal != png) }
            try png.write(to: URL(fileURLWithPath: ".build/menu-" + name + ".png"))
        }
        print("PASS menu storage thresholds, network directions, graph history, hover and four offscreen layouts")
    }
}
