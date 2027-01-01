// sources: Health.swift Monitor.swift MonitorDetail.swift Readings.swift TopApps.swift SpeedTest.swift SystemCommand.swift Scan.swift Maintenance.swift AtlasPanel.swift StartupItems.swift Sensors.swift DeviceBatteries.swift
import Foundation
import SwiftUI

@main struct HealthCheck {
    /// Counts loops that run now and loops ever started.
    @MainActor final class Loop {
        var running = 0, started = 0
        func run() async {
            running += 1; started += 1
            defer { running -= 1 }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
        }
    }

    /// The readings stop when the app goes to the background and start again when it comes back.
    @MainActor static func pausesInBackground() async throws {
        let loop = Loop(), center = NotificationCenter.default
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 40, height: 40),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Color.clear.frame(width: 40, height: 40).modifier(WhileInFront { await loop.run() }))
        window.orderBack(nil)
        defer { window.close() }
        func settle(_ running: Int, _ started: Int, _ step: String) async throws {
            for _ in 0..<100 where loop.running != running || loop.started != started { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(60))
            precondition(loop.running == running && loop.started == started, "\(step): \(loop.running) running, \(loop.started) started")
        }
        try await settle(0, 0, "opened in the background")
        center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await settle(1, 1, "came to the front")
        center.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        try await settle(0, 1, "went to the background")
        center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await settle(1, 2, "came back")
        let page = try String(contentsOfFile: "Health.swift", encoding: .utf8)
        precondition(page.components(separatedBy: "model.observe()").count == 2 && page.contains(".modifier(WhileInFront { await model.observe() })"),
                     "the Performance page reads outside WhileInFront")
        print("PASS live readings pause in the background")
    }

    @MainActor static func main() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        try await pausesInBackground()
        let start = HealthTicks(busy: 80, idle: 20)
        precondition(HealthTicks(busy: 90, idle: 50).percent(since: start) == 25)
        precondition(start.percent(since: start) == nil)
        precondition(HealthTicks(busy: 2, idle: 25).percent(since: start) == nil)
        precondition(atlasRate(["in": 60, "out": 30], since: ["in": 10, "out": 20], seconds: 2) == 30)
        precondition(atlasRate(["in": 0], since: ["in": 99], seconds: 1) == nil)
        precondition(atlasRate(["in": 1], since: [:], seconds: 1) == nil)
        let split = MemorySplit(app: 7, wired: 3, compressed: 2, cached: 100, free: 1000)
        precondition(usedMemory({ split }) == 12 && usedMemory({ split }) == split.used, "menu and panel count memory differently")
        precondition(usedMemory({ nil }) == nil)
        print("PASS CPU, network and memory definition on fixtures")
    }
}
