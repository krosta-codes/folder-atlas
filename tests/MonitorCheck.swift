// sources: Health.swift Monitor.swift MonitorDetail.swift Readings.swift TopApps.swift SpeedTest.swift SystemCommand.swift Scan.swift Presence.swift Maintenance.swift AtlasPanel.swift StartupItems.swift Sensors.swift DeviceBatteries.swift
import SwiftUI

actor Flag {
    private(set) var started = false, cancelled = false
    func start() { started = true }
    func cancel() { cancelled = true }
}

@main struct MonitorCheck {
    /// Synthetic sources; the app list takes long enough to still be measuring when the panel closes.
    @MainActor static func navigation(_ flag: Flag) -> MonitorNavigation {
        MonitorNavigation { topic, folders in
            let sources = MonitorDetailSources(
                disk: { nil }, battery: { nil }, memory: { nil }, installedMemory: { nil }, pressure: { nil }, swap: { nil },
                load: { nil }, uptime: { nil }, temperature: { nil }, devices: { nil }, network: { nil },
                apps: {
                    await flag.start()
                    do { try await Task.sleep(for: .seconds(8)) } catch { await flag.cancel(); throw error }
                    return TopAppsReading(apps: [], someDenied: false)
                },
                target: { _ in nil }, icon: { _ in nil }, quit: { _ in .notPossible })
            return MonitorDetailModel(topic: topic, folders: folders, sources: sources,
                                      speed: SpeedTest(command: CommandInvocation(tool: "/bin/sleep", arguments: ["8"])))
        }
    }

    static func wait(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<300 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @MainActor static func panel() async throws {
        // Routing: every action, so a new one has to be decided here too.
        let routes: [MonitorAction: MonitorTopic] = [.storage: .disk, .cpu: .cpu, .memory: .memory,
                                                     .battery: .battery, .network: .network]
        precondition(MonitorAction.allCases.count == 14)
        for action in MonitorAction.allCases {
            precondition(action.topic == routes[action], "wrong route for \(action)")
            let nav = navigation(Flag())
            precondition(nav.open(action, folders: nil, noBattery: false) == (routes[action] != nil))
            precondition(nav.detail?.data.topic == routes[action])
            nav.close()
            precondition(nav.detail == nil)
        }

        // Closing the panel's window resets the topic and ends measuring and the speed test.
        for name in [NSWindow.didResignKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
            let flag = Flag()
            let nav = navigation(flag)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10), styleMask: .borderless,
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let anchor = PanelClose.Anchor()
            anchor.closed = nav.close
            window.contentView?.addSubview(anchor)
            precondition(nav.open(.memory, folders: nil, noBattery: false))
            let model = nav.detail!
            let measuring = await wait { await flag.started }
            precondition(measuring, "nothing was measuring")
            model.speed.start()
            precondition(model.speed.phase == .running && !window.isVisible)
            NotificationCenter.default.post(name: name, object: window)
            precondition(nav.detail == nil, "topic kept after \(name.rawValue)")
            precondition(model.speed.phase == .stopped, "speed test still running after close")
            let cancelled = await wait { await flag.cancelled }
            precondition(cancelled, "still measuring after close")
            await model.speed.task?.value
        }

        // Switching between topics leaves the previous one.
        let nav = navigation(Flag())
        _ = nav.open(.network, folders: nil, noBattery: false)
        let first = nav.detail!
        first.speed.start()
        _ = nav.open(.cpu, folders: nil, noBattery: false)
        precondition(first.speed.phase == .stopped && nav.detail?.data.topic == .cpu)
        await first.speed.task?.value

        // The container shows the dashboard, the detail in its place, and the dashboard again after Back.
        func size(_ nav: MonitorNavigation) -> CGSize {
            NSHostingView(rootView: MonitorPanel(navigation: nav, live: MonitorSnapshot(), reviewStorage: {},
                dashboard: MonitorDashboard(data: MonitorSnapshot(), scanner: false, activity: "No history",
                    recent: "View activity", suggestion: "Check storage and review old files.", scanning: false) { _ in })).fittingSize
        }
        nav.close()
        let dashboard = size(nav)
        _ = nav.open(.storage, folders: nil, noBattery: false)
        let detail = size(nav)
        nav.close()
        precondition(dashboard.width == 408 && detail.width == 408, "panel width changed: \(dashboard) \(detail)")
        precondition(detail.height != dashboard.height && size(nav) == dashboard, "back does not return to the dashboard")

        // Docking: whatever the height, the panel stays at the right edge and under the menu bar.
        let screen = CGRect(x: 1470, y: 0, width: 1470, height: 923)
        for height in [dashboard.height, detail.height, 120, MonitorDetail.height(visible: screen.height)] {
            let frame = CGRect(origin: Presence.docked(CGSize(width: 408, height: height), in: screen),
                               size: CGSize(width: 408, height: height))
            precondition(frame.maxX == screen.maxX && frame.maxY == screen.maxY, "panel moved: \(frame)")
        }

        // One sampling loop, on the container; the detail view adds none and no timer.
        let menu = try String(contentsOfFile: "Monitor.swift", encoding: .utf8)
        let panels = try String(contentsOfFile: "MonitorDetail.swift", encoding: .utf8)
        precondition(menu.components(separatedBy: "observe()").count == 2 && menu.components(separatedBy: "HealthModel()").count == 2)
        precondition(!panels.contains("observe()") && !panels.contains("HealthModel()"))
        for source in [menu, panels] { precondition(!source.contains("Timer") && !source.contains("TimelineView")) }
    }

    @MainActor static func main() async throws {
        precondition(!MenuEntrance.animated(reduced: true, preference: false, lowPower: false))
        precondition(!MenuEntrance.animated(reduced: false, preference: true, lowPower: false))
        precondition(!MenuEntrance.animated(reduced: false, preference: false, lowPower: true))
        precondition(MenuEntrance.animated(reduced: false, preference: false, lowPower: false))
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
        try await panel()
        print("PASS menu routing, reset on close, one loop, docking, storage thresholds, network directions, graph history, hover and four offscreen layouts")
    }
}
