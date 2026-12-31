// sources: MonitorDetail.swift Readings.swift TopApps.swift SpeedTest.swift SystemCommand.swift Scan.swift Health.swift Monitor.swift Maintenance.swift AtlasPanel.swift StartupItems.swift Sensors.swift DeviceBatteries.swift
import SwiftUI

@MainActor final class Calls { var quit: [pid_t] = [] ; var apps = 0; var devices = 0 }

@main struct MonitorDetailCheck {
    static let longName = "Extraordinarily Long Invented Application Name For Layout Checks Professional Edition"

    @MainActor static func app(_ index: Int, _ name: String, _ value: String, quittable: Bool = true) -> DetailApp {
        DetailApp(id: "sample\(index)", name: name, value: value,
                  target: quittable ? QuitTarget(pid: pid_t(900 + index), bundleID: "example.sample\(index)",
                                                 bundlePath: "/Sample/\(index).app", executablePath: nil, isRegular: true) : nil)
    }

    @MainActor static func apps(_ values: [String]) -> [DetailApp] {
        ["Photo Studio", "Paper Planner", "Sound Desk", "Tile Garden", "helperd"].enumerated().map {
            app($0.offset, $0.element, values[$0.offset], quittable: $0.offset < 4)
        }
    }

    @MainActor static func normal(_ topic: MonitorTopic) -> MonitorDetailData {
        var data = MonitorDetailData(topic: topic)
        let gb: Int64 = 1_000_000_000, gib: Int64 = 1 << 30
        switch topic {
        case .disk:
            data.disk = DiskReading(name: "Sample", fileSystem: "APFS", capacity: 494 * gb, free: 182 * gb, smartStatus: "Verified")
            data.categories = [FolderCategory(kind: .applications, bytes: 42 * gb), FolderCategory(kind: .documents, bytes: 71 * gb),
                               FolderCategory(kind: .media, bytes: 96 * gb), FolderCategory(kind: .developer, bytes: 23 * gb),
                               FolderCategory(kind: .other, bytes: 80 * gb)]
        case .battery:
            data.battery = BatteryReading(percent: 72, healthPercent: 87, cycles: 214, state: .onBattery, minutesRemaining: 194, adapterWatts: nil)
            data.apps = apps(["6.2 W", "2.4 W", "1.1 W", "0.3 W", "< 0.1 W"])
        case .memory:
            data.memory = MemorySplit(app: 7 * gib, wired: 3 * gib, compressed: 2 * gib, cached: 3 * gib, free: 1 * gib)
            data.installedMemory = 16 * gib
            data.pressure = .elevated
            data.swap = SwapReading(used: 2 * gib, total: 3 * gib)
            data.apps = apps(["3.4 GB", "1.9 GB", "1.2 GB", "640 MB", "212 MB"])
        case .cpu:
            data.cpuPercent = 26
            data.load = LoadReading(one: 3.12, five: 2.84, fifteen: 2.51, cores: 10)
            data.uptime = 3 * 86_400 + 4 * 3600
            data.apps = apps(["132%", "41%", "12%", "3%", "0%"])
        case .network:
            data.network = NetworkReading(kind: .wifi, name: "Wi-Fi", address: "192.0.2.24")
            data.incoming = "3.2 MB/s"
            data.outgoing = "96 KB/s"
        }
        return data
    }

    static let mouse = DeviceBattery(id: "1", name: "Desk Mouse", kind: .mouse, levels: [.init(part: .single, percent: 64)])
    static let earbuds = DeviceBattery(id: "2", name: "Invented Earbuds With A Rather Long Device Name", kind: .headphones, levels: [
        .init(part: .left, percent: 100), .init(part: .right, percent: 95), .init(part: .chargingCase, percent: 40)])

    @MainActor static func render(_ data: MonitorDetailData, _ name: String) throws -> (png: Data, height: Int) {
        let view = MonitorDetailView(data: data, scrolls: false, actions: MonitorDetailActions(
            requestQuit: { _ in fatalError("Render must never invoke actions") },
            confirmQuit: { fatalError("Render must never invoke actions") }))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let cg = renderer.cgImage, cg.width == 816, cg.height < 2200,
              let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
            fatalError("Unexpected bounds for \(name)")
        }
        try png.write(to: URL(fileURLWithPath: ".build/detail-\(name).png"))
        return (png, cg.height)
    }

    /// Visible differences only: two renders of the same view can differ by a rounding step.
    static func differs(_ a: Data, _ b: Data) -> Bool {
        let a = NSBitmapImageRep(data: a)!, b = NSBitmapImageRep(data: b)!
        guard a.pixelsHigh == b.pixelsHigh, a.bytesPerRow == b.bytesPerRow else { return true }
        return (0..<a.bytesPerRow * a.pixelsHigh).contains { abs(Int(a.bitmapData![$0]) - Int(b.bitmapData![$0])) > 24 }
    }

    /// The real scrolling view, drawn by AppKit without a window.
    @MainActor static func hosted(_ data: MonitorDetailData, maxHeight: CGFloat, _ name: String) throws -> CGSize {
        let host = NSHostingView(rootView: MonitorDetailView(data: data, maxHeight: maxHeight))
        let size = host.fittingSize
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("No image for \(name)") }
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/detail-\(name).png"))
        return size
    }

    static func sources(_ calls: Calls, result: QuitResult) -> MonitorDetailSources {
        MonitorDetailSources(
            disk: { nil }, battery: { nil }, memory: { nil }, installedMemory: { nil }, pressure: { nil }, swap: { nil },
            load: { nil }, uptime: { nil },
            temperature: { TemperatureReading(cpu: 61, disk: 50, battery: 34) },
            devices: { @MainActor in calls.devices += 1; return DeviceBatteryReading(devices: [mouse], mayBeIncomplete: false) },
            network: { nil },
            apps: { @MainActor in
                calls.apps += 1
                return TopAppsReading(apps: [AppUsage(id: "a", name: "Photo Studio", bundlePath: "/Sample/a.app", pids: [901], memory: 5_000_000)],
                                      someDenied: true)
            },
            target: { QuitTarget(pid: $0.pids[0], bundleID: "example.a", bundlePath: $0.bundlePath, executablePath: nil, isRegular: true) },
            icon: { _ in nil },
            quit: { calls.quit.append($0.pid); return result })
    }

    @MainActor static func main() async throws {
        // Confirmation: the quit closure runs only after ask and confirm.
        for result in [QuitResult.askedToQuit, .stillRunning, .notPossible] {
            let calls = Calls()
            let model = MonitorDetailModel(topic: .memory, sources: sources(calls, result: result))
            await model.load()
            precondition(calls.apps == 1 && model.data.someDenied && !model.data.loading)
            guard let row = model.data.apps?.first else { fatalError("No row") }
            precondition(model.confirmQuit() == nil, "confirm without a question")
            model.requestQuit(row)
            await Task.yield()
            precondition(calls.quit.isEmpty && model.data.quit.pending?.id == row.id, "asking must not quit")
            model.cancelQuit()
            precondition(model.confirmQuit() == nil && calls.quit.isEmpty, "cancelled question must not quit")
            model.requestQuit(row)
            let work = model.confirmQuit()
            precondition(model.data.quit.busy)
            await work?.value
            precondition(calls.quit == [901] && model.data.quit.note?.result == result)
            precondition((model.data.apps?.isEmpty ?? true) == (result == .askedToQuit))
            precondition(model.confirmQuit() == nil && calls.quit.count == 1)
        }
        var noTarget = QuitFlow()
        noTarget.request(app(0, "helperd", "1 MB", quittable: false))
        precondition(noTarget.pending == nil)

        // No battery: the energy list is not measured.
        let desktop = Calls()
        let desk = MonitorDetailModel(topic: .battery, sources: sources(desktop, result: .notPossible))
        await desk.load(noBattery: true)
        precondition(desktop.apps == 0 && !desk.data.loading)
        precondition(desktop.devices == 1 && desk.data.devices?.devices == [mouse], "a Mac without a battery still shows its mouse")
        for topic in MonitorTopic.allCases where topic != .battery {
            let calls = Calls()
            let model = MonitorDetailModel(topic: topic, sources: sources(calls, result: .notPossible))
            await model.load()
            precondition(calls.devices == 0, "only the battery panel reads devices")
            precondition((model.data.temperature != nil) == (topic == .disk || topic == .cpu))
        }
        precondition(MonitorDetailData.degrees(nil) == nil && MonitorDetailData.degrees(49.6) == "50 °C")
        precondition(MonitorDetailData.levels(mouse) == "64%" && MonitorDetailData.levels(earbuds) == "Left 100% · Right 95% · Case 40%")

        let absent = MonitorDetailData(topic: .disk)
        precondition(absent.text(nil) == "Not available" && absent.text("0 B") == "0 B", "missing value shown as a number")
        precondition(MonitorDetailData(topic: .disk, loading: true).text(nil) == "Reading…")

        // Words the menu shows while it has no value are not values.
        var live = MonitorSnapshot()
        var applied = MonitorDetailData(topic: .cpu)
        applied.apply(live)
        precondition(applied.cpuPercent == nil && applied.incoming == nil && applied.outgoing == nil, "placeholder shown as value")
        live.cpu = "26%"; live.incoming = "0 B/s"
        applied.apply(live)
        precondition(applied.cpuPercent == 26 && applied.incoming == "0 B/s")
        precondition(MonitorDetailData.appValue(AppUsage(id: "x", name: "x", pids: [], memory: 0), .cpu) == nil)
        precondition(MonitorDetailData.duration(194 * 60) == "3 h 14 min" && MonitorDetailData.duration(273_600) == "3 d 4 h")
        precondition(MonitorDetailView.smartRating(nil).level == nil && MonitorDetailView.smartRating("Failing").level == .warning)
        precondition(MonitorDetail.height(visible: 600) == 584 && MonitorDetail.height(visible: 1400) == 720)

        var images: [String: Data] = [:]
        func shot(_ data: MonitorDetailData, _ name: String) throws { images[name] = try render(data, name).png }
        for topic in MonitorTopic.allCases {
            try shot(normal(topic), topic.rawValue)
            try shot(MonitorDetailData(topic: topic), topic.rawValue + "-missing")
        }
        for topic in [MonitorTopic.disk, .battery, .cpu] {
            var data = normal(topic)
            data.temperature = TemperatureReading(cpu: 61.4, disk: 50, battery: 33.9)
            data.devices = DeviceBatteryReading(devices: [mouse, earbuds], mayBeIncomplete: true)
            try shot(data, topic.rawValue + "-sensors")
            // Nothing to show looks exactly like never asked: no row, no zero.
            data.temperature = TemperatureReading()
            data.devices = DeviceBatteryReading(devices: [], mayBeIncomplete: false)
            let hidden = try render(data, topic.rawValue + "-hidden").png
            precondition(!differs(hidden, images[topic.rawValue]!), "a missing sensor leaves a trace")
            precondition(differs(images[topic.rawValue + "-sensors"]!, images[topic.rawValue]!), "a sensor is not shown")
        }
        var loading = MonitorDetailData(topic: .memory, loading: true)
        try shot(loading, "memory-loading")
        loading.loading = false
        precondition(loading.missing == "Not available")

        var warning = normal(.disk)
        warning.disk?.free = 21_000_000_000
        warning.disk?.smartStatus = "Failing"
        warning.categories = nil
        try shot(warning, "disk-warning")

        var none = MonitorDetailData(topic: .battery)
        none.hasNoBattery = true
        try shot(none, "battery-none")
        var charging = normal(.battery)
        charging.battery = BatteryReading(percent: 41, healthPercent: 66, cycles: 1_142, state: .charging, minutesRemaining: 58, adapterWatts: 92)
        try shot(charging, "battery-charging")

        var long = normal(.memory)
        long.memory = MemorySplit(app: 987 << 30, wired: 123 << 30, compressed: 456 << 30, cached: 222 << 30, free: 111 << 30)
        long.installedMemory = 2048 << 30
        long.swap = SwapReading(used: 1999 << 30, total: 2048 << 30)
        long.pressure = .critical
        long.apps = (0..<5).map { app($0, $0 == 4 ? "helperd" : longName, "1,023.9 GB", quittable: $0 < 4) }
        long.someDenied = true
        try shot(long, "long")

        var ask = normal(.memory)
        ask.quit.request(ask.apps![1])
        try shot(ask, "quit-confirm")
        var askLong = long
        askLong.quit.request(long.apps![0])
        try shot(askLong, "quit-confirm-long")
        for (name, result) in [("asking", nil), ("quit", QuitResult.askedToQuit), ("running", .stillRunning), ("impossible", .notPossible)] {
            var data = normal(.memory)
            data.quit.request(data.apps![0])
            let request = data.quit.confirm()!
            if let result { data.quit.finish(request.name, result) }
            try shot(data, "quit-" + name)
        }

        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for (name, phase) in [("running", SpeedTest.Phase.running), ("stopped", .stopped),
                              ("finished", .finished(SpeedResult(download: 248.4, upload: 8.6, responsiveness: 900, idleLatency: 18), date)),
                              ("partial", .finished(SpeedResult(download: 3.2), date)),
                              ("failed", .failed("The speed test took too long and was ended."))] {
            var data = normal(.network)
            data.speed = phase
            try shot(data, "speed-" + name)
        }
        precondition(Set(images.values).count == images.count, "two states look the same")

        // Disk: ring and card add up to 100, rounded against the disk; the rating keeps the exact value.
        for (free, shown) in [(36.4, 36), (36.9, 36), (9.96, 9), (0.4, 0), (0, 0), (100, 100)] {
            let shares = MonitorDetailData.diskShares(free)!
            precondition(shares.free == shown && shares.used + shares.free == 100, "disk shares \(free): \(shares)")
        }
        precondition(MonitorDetailData.diskShares(nil) == nil)
        precondition(AtlasRating.rate(.diskFree, 9.96).level == .warning && AtlasRating.rate(.diskFree, 19.9).level == .fair)

        // Network: no row that repeats the connection kind.
        var wired = normal(.network)
        precondition(!wired.showsInterface, "Wi-Fi shown twice")
        wired.network = NetworkReading(kind: .wifi, name: "Sample Adapter", address: "192.0.2.24")
        precondition(wired.showsInterface && MonitorDetailData(topic: .network).showsInterface)
        // The row is what differs: with the same name the picture no longer depends on it.
        var unnamed = normal(.network)
        unnamed.network = NetworkReading(kind: .wifi, name: nil, address: "192.0.2.24")
        let plain = try render(normal(.network), "network").png
        let missing = try render(unnamed, "network-unnamed").png
        precondition(missing != plain, "interface row not left out")

        // Height: the scrolling view stays inside the limit, a short one keeps its own height.
        var tall = normal(.disk)
        tall.categories = normal(.disk).categories
        let capped = try hosted(long, maxHeight: 600, "scroll-long")
        precondition(capped.width == 408 && capped.height == 600, "long content not capped: \(capped)")
        let full = try hosted(tall, maxHeight: 720, "scroll-disk")
        precondition(full.width == 408 && full.height <= 720, "panel too tall: \(full)")
        let short = try hosted(none, maxHeight: 720, "scroll-short")
        precondition(short.height < 200, "short content stretched: \(short)")

        print("PASS monitor detail: confirmation before quit, three results, \(images.count) states at 816 px, height limit")
    }
}
