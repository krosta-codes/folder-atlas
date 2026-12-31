// sources: TopApps.swift
import AppKit

@MainActor final class FakeApp: QuittableApp {
    var processIdentifier: pid_t = 4242
    var bundleIdentifier: String? = "test.sample"
    var bundleURL: URL? = URL(fileURLWithPath: "/Applications/Sample.app")
    var executableURL: URL? = URL(fileURLWithPath: "/Applications/Sample.app/Contents/MacOS/Sample")
    var activationPolicy = NSApplication.ActivationPolicy.regular
    var isTerminated = false
    var accepts = true
    var ends = true
    var requests = 0
    private var ended: (@Sendable () -> Void)?

    func terminate() -> Bool {
        requests += 1
        if accepts && ends {
            isTerminated = true
            ended?()
        }
        return accepts
    }

    func observeTermination(_ ended: @escaping @Sendable () -> Void) -> Any {
        self.ended = ended
        return ()
    }
}

@main struct TopAppsCheck {
    static func sample(_ pid: pid_t, _ path: String, start: UInt64 = 1, cpu: UInt64 = 0, memory: UInt64 = 0,
                       energy: UInt64? = nil, at: UInt64 = 0) -> ProcessSample {
        ProcessSample(pid: pid, startTime: start, path: path, name: (path as NSString).lastPathComponent,
                      cpuNanoseconds: cpu, memory: memory, energyNanojoules: energy, readAt: at)
    }

    static func main() async throws {
        grouping()
        try await measuring()
        try await live()
        await quitting()
        print("PASS top apps: grouping, ordering, pid reuse, denied processes, CPU unit, quit rules")
    }

    static func grouping() {
        let second: UInt64 = 1_000_000_000
        let main = "/Applications/Alpha.app/Contents/MacOS/Alpha"
        let helper = "/Applications/Alpha.app/Contents/Frameworks/Alpha Helper.app/Contents/MacOS/Alpha Helper"
        precondition(TopApps.outermostBundle(helper) == "/Applications/Alpha.app")
        precondition(TopApps.outermostBundle("/opt/tools/bin/worker") == nil)
        precondition(TopApps.outermostBundle("/opt/tools/thing.app") == nil)

        let first = ProcessSnapshot(processes: [
            sample(10, main, cpu: 0, energy: 1), sample(11, helper, cpu: 0, energy: 1),
            sample(12, "/opt/bin/worker", cpu: 0), sample(13, "/opt/bin/old", start: 1, cpu: 0),
        ], someDenied: false)
        let next = ProcessSnapshot(processes: [
            sample(10, main, cpu: second / 2, memory: 100, energy: 1 + 2 * second, at: second),
            sample(11, helper, cpu: second, memory: 50, energy: 1 + second, at: second),
            sample(12, "/opt/bin/worker", cpu: second / 4, memory: 500, at: second),
            sample(13, "/opt/bin/reused", start: 2, cpu: 9 * second, memory: 9999, at: second),
            sample(14, "/opt/bin/fresh", cpu: 9 * second, memory: 1, at: second),
        ], someDenied: true)
        let reading = TopApps.reading(first: first, second: next) { _ in "Alpha" }
        precondition(reading.someDenied)
        precondition(!reading.apps.contains { $0.name == "reused" }, "reused pid counted")
        precondition(reading.apps.count == 3)
        let alpha = reading.apps.first { $0.name == "Alpha" }!
        precondition(alpha.pids == [10, 11] && alpha.memory == 150)
        precondition(alpha.cpuPercent == 150 && alpha.watts == 3)
        let worker = reading.apps.first { $0.name == "worker" }!
        precondition(worker.bundlePath == nil && worker.watts == nil && worker.cpuPercent == 25)
        let fresh = reading.apps.first { $0.name == "fresh" }!
        precondition(fresh.cpuPercent == nil && fresh.watts == nil)
        precondition(TopApps.top(reading.apps, by: .memory).map(\.name) == ["worker", "Alpha", "fresh"])
        precondition(TopApps.top(reading.apps, by: .cpu).map(\.name) == ["Alpha", "worker"])
        precondition(TopApps.top(reading.apps, by: .energy).map(\.name) == ["Alpha"])

        let many = (1...8).map { AppUsage(id: "\($0)", name: "\($0)", pids: [], memory: UInt64($0)) }
        precondition(TopApps.top(many, by: .memory).map(\.memory) == [8, 7, 6, 5, 4])
        precondition(TopApps.bundleName("/nowhere/Beta.app") == "Beta")
    }

    static func measuring() async throws {
        // pid 1 belongs to root, so a normal user is refused.
        if geteuid() != 0 {
            let refused = ProcessSnapshot.take(pids: [1])
            precondition(refused.processes.isEmpty && refused.someDenied)
        }
        let gone = ProcessSnapshot.take(pids: [99_999_999])
        precondition(gone.processes.isEmpty && !gone.someDenied)
        let task = Task { try await TopApps.measure(interval: .seconds(30)) { ProcessSnapshot(processes: [], someDenied: false) } }
        task.cancel()
        do {
            _ = try await task.value
            preconditionFailure("cancel ignored")
        } catch is CancellationError {}
    }

    /// One core kept busy by a child of this test must read close to 100 percent.
    static func live() async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "while :; do :; done"]
        // A failed check ends the process without running defers, so the child must be gone before checking.
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        let pid = child.processIdentifier
        let reading: TopAppsReading
        do {
            defer {
                child.terminate()
                child.waitUntilExit()
            }
            try await Task.sleep(for: .milliseconds(200))
            reading = try await TopApps.measure { ProcessSnapshot.take(pids: [pid]) }
        }
        let percent = reading.apps.first?.cpuPercent ?? -1
        precondition(percent > 60 && percent < 120, "busy child read \(percent) percent")
        precondition(reading.apps[0].memory > 0)
    }

    @MainActor static func quitting() async {
        func allowed(_ change: (inout QuitTarget) -> Void) -> Bool {
            var target = AppQuit.target(FakeApp())
            change(&target)
            return AppQuit.canQuit(target, ownPID: 77, ownBundleID: "test.own")
        }
        precondition(allowed { _ in })
        precondition(allowed { $0.bundleID = "com.apple.Sample" })
        for id in ["com.apple.finder", "com.apple.dock", "com.apple.loginwindow", "com.apple.WindowServer",
                   "com.apple.systemuiserver", "com.apple.controlcenter", "com.apple.notificationcenterui",
                   "com.apple.WindowManager", "com.apple.Spotlight", "test.own", ""] {
            precondition(!allowed { $0.bundleID = id }, "quit allowed for \(id)")
        }
        precondition(!allowed { $0.bundleID = nil })
        precondition(!allowed { $0.bundlePath = nil })
        precondition(!allowed { $0.pid = 77 })
        precondition(!allowed { $0.isRegular = false })

        func at(_ bundle: String, executable: String? = nil) -> Bool {
            allowed {
                $0.bundlePath = bundle
                $0.executablePath = executable ?? bundle + "/Contents/MacOS/Sample"
            }
        }
        for path in ["/System/Applications/Sample.app", "/System/Applications/Utilities/Sample.app",
                     "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Sample.app"] {
            precondition(at(path), "ordinary Apple app refused")
            precondition(!at(path, executable: "/System/Library/Sample"), "foreign executable allowed")
            precondition(!at(path, executable: path + "/../Other.app/Contents/MacOS/Other"))
            precondition(!allowed { $0.bundlePath = path; $0.executablePath = nil })
        }
        for path in ["/System/Library/CoreServices/Sample.app", "/System/Sample.app", "/usr/libexec/Sample.app",
                     "/System/Applications/../Library/CoreServices/Sample.app",
                     "/Applications/../System/Library/Sample.app",
                     "/System/Volumes/Preboot/Cryptexes/OS/System/Library/Sample.app"] {
            precondition(!at(path), "system app allowed")
        }
        precondition(!allowed { $0.executablePath = "/System/Library/Sample" }, "system executable allowed")
        precondition(!allowed { $0.executablePath = "/usr/libexec/Sample" }, "usr executable allowed")

        func quit(_ app: FakeApp?, _ target: QuitTarget? = nil) async -> QuitResult {
            await AppQuit.quit(target ?? AppQuit.target(FakeApp()), limit: .milliseconds(50)) { _ in app }
        }
        let normal = FakeApp()
        let done = await quit(normal)
        precondition(done == .askedToQuit && normal.requests == 1)
        let unsaved = FakeApp()
        unsaved.ends = false
        let waiting = await quit(unsaved)
        precondition(waiting == .stillRunning && unsaved.requests == 1)
        let refusing = FakeApp()
        refusing.accepts = false
        let refused = await quit(refusing)
        precondition(refused == .notPossible)
        let missing = await quit(nil)
        precondition(missing == .notPossible)

        // What the pid now belongs to differs from what the user confirmed.
        let other = FakeApp()
        other.bundleIdentifier = "test.other"
        let moved = FakeApp()
        moved.bundleURL = URL(fileURLWithPath: "/Applications/Other.app")
        let hidden = FakeApp()
        hidden.activationPolicy = .accessory
        let numbered = FakeApp()
        numbered.processIdentifier = 4343
        for app in [other, moved, hidden, numbered] {
            let result = await quit(app)
            precondition(result == .notPossible && app.requests == 0)
        }

        var usage = AppUsage(id: "a", name: "Sample", bundlePath: "/Applications/Sample.app", pids: [4242], memory: 1)
        precondition(AppQuit.target(for: usage) { _ in FakeApp() }?.pid == 4242)
        precondition(AppQuit.target(for: usage) { _ in hidden } == nil)
        usage.bundlePath = nil
        precondition(AppQuit.target(for: usage) { _ in FakeApp() } == nil)
    }
}
