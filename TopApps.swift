import AppKit
import Darwin

struct ProcessSample: Equatable, Sendable {
    var pid: pid_t
    /// Tells two processes that had the same pid apart.
    var startTime: UInt64
    var path: String?
    var name: String
    var cpuNanoseconds: UInt64
    var memory: UInt64
    /// Total since the process started. Nil when macOS does not account energy for it.
    var energyNanojoules: UInt64?
    /// Uptime clock at the moment of reading.
    var readAt: UInt64
}

struct ProcessSnapshot: Equatable, Sendable {
    var processes: [ProcessSample]
    /// macOS refused to describe at least one process, usually one of another user.
    var someDenied: Bool

    static func take() -> ProcessSnapshot {
        let expected = proc_listallpids(nil, 0)
        guard expected > 0 else { return ProcessSnapshot(processes: [], someDenied: false) }
        var pids = [pid_t](repeating: 0, count: Int(expected) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return take(pids: Array(pids.prefix(max(0, Int(count)))))
    }

    static func take(pids: [pid_t]) -> ProcessSnapshot {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        var processes: [ProcessSample] = []
        var denied = false
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        func text(_ length: Int32) -> String? {
            length > 0 ? String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self) : nil
        }
        for pid in pids where pid > 0 {
            var usage = rusage_info_v6()
            let status = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
            }
            guard status == 0 else {
                // ESRCH only means the process ended meanwhile.
                if errno == EPERM || errno == EACCES { denied = true }
                continue
            }
            let readAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let path = text(proc_pidpath(pid, &buffer, UInt32(buffer.count)))
            guard let name = path.map({ ($0 as NSString).lastPathComponent })
                    ?? text(proc_name(pid, &buffer, UInt32(buffer.count))) else { continue }
            // CPU times are Mach absolute time units, not nanoseconds (they differ on Apple Silicon).
            let cpu = (usage.ri_user_time + usage.ri_system_time) * UInt64(timebase.numer) / UInt64(timebase.denom)
            processes.append(ProcessSample(pid: pid, startTime: usage.ri_proc_start_abstime, path: path, name: name,
                                           cpuNanoseconds: cpu, memory: usage.ri_phys_footprint,
                                           energyNanojoules: usage.ri_energy_nj > 0 ? usage.ri_energy_nj : nil,
                                           readAt: readAt))
        }
        return ProcessSnapshot(processes: processes, someDenied: denied)
    }
}

/// One app with all processes inside its bundle, or one program outside any app.
struct AppUsage: Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    /// Outermost .app bundle; nil for a program outside an app.
    var bundlePath: String?
    var pids: [pid_t]
    var memory: UInt64
    /// Percent of one core, as in Activity Monitor, so an app can exceed 100. Nil without two samples.
    var cpuPercent: Double?
    /// Average power between the samples. Nil when macOS gives no value.
    var watts: Double?

    @MainActor var icon: NSImage? { bundlePath.map { NSWorkspace.shared.icon(forFile: $0) } }
}

struct TopAppsReading: Equatable, Sendable {
    var apps: [AppUsage]
    /// When true the panel says "Processes of other users are not included".
    var someDenied: Bool
}

enum AppMetric: Sendable { case memory, cpu, energy }

enum TopApps {
    /// The first `.app` component, so helper apps count to the app that contains them.
    static func outermostBundle(_ path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        // The last component is the executable itself.
        guard let index = parts.dropLast().firstIndex(where: { $0.lowercased().hasSuffix(".app") }) else { return nil }
        return parts[...index].joined(separator: "/")
    }

    static func bundleName(_ path: String) -> String {
        let bundle = Bundle(path: path)
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let name = bundle?.object(forInfoDictionaryKey: key) as? String, !name.isEmpty { return name }
        }
        return ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    static func reading(first: ProcessSnapshot, second: ProcessSnapshot,
                        name: (String) -> String = bundleName) -> TopAppsReading {
        let earlier = Dictionary(first.processes.map { ($0.pid, $0) }) { _, new in new }
        var apps: [String: AppUsage] = [:]
        for process in second.processes {
            let before = earlier[process.pid]
            // The pid was reused between the samples.
            if let before, before.startTime != process.startTime { continue }
            let bundle = process.path.flatMap(outermostBundle)
            let key = bundle ?? "program:" + process.name
            var app = apps[key] ?? AppUsage(id: key, name: bundle.map(name) ?? process.name, bundlePath: bundle,
                                            pids: [], memory: 0)
            app.pids.append(process.pid)
            app.memory += process.memory
            if let before, process.readAt > before.readAt {
                let elapsed = Double(process.readAt - before.readAt)
                if process.cpuNanoseconds >= before.cpuNanoseconds {
                    app.cpuPercent = (app.cpuPercent ?? 0) + Double(process.cpuNanoseconds - before.cpuNanoseconds) / elapsed * 100
                }
                if let now = process.energyNanojoules, let then = before.energyNanojoules, now >= then {
                    // Nanojoules per nanosecond are watts.
                    app.watts = (app.watts ?? 0) + Double(now - then) / elapsed
                }
            }
            apps[key] = app
        }
        return TopAppsReading(apps: Array(apps.values), someDenied: first.someDenied || second.someDenied)
    }

    /// Largest first. Apps without a value for the metric are left out, not shown as zero.
    static func top(_ apps: [AppUsage], by metric: AppMetric, limit: Int = 5) -> [AppUsage] {
        let valued = apps.compactMap { app -> (app: AppUsage, value: Double)? in
            let value: Double? = switch metric {
            case .memory: Double(app.memory)
            case .cpu: app.cpuPercent
            case .energy: app.watts
            }
            return value.map { (app, $0) }
        }
        return valued.sorted { $0.value == $1.value ? $0.app.id < $1.app.id : $0.value > $1.value }
            .prefix(limit).map(\.app)
    }

    /// One measurement on request: two samples `interval` apart. Cancelling the task throws. Nothing repeats.
    static func measure(interval: Duration = .seconds(1),
                        sample: @Sendable () -> ProcessSnapshot = { ProcessSnapshot.take() }) async throws -> TopAppsReading {
        try Task.checkCancellation()
        let first = sample()
        try await Task.sleep(for: interval, tolerance: .milliseconds(100))
        return reading(first: first, second: sample())
    }
}

/// The part of NSRunningApplication that quitting needs, so tests never touch a real app.
@MainActor protocol QuittableApp {
    var processIdentifier: pid_t { get }
    var bundleIdentifier: String? { get }
    var bundleURL: URL? { get }
    var executableURL: URL? { get }
    var activationPolicy: NSApplication.ActivationPolicy { get }
    var isTerminated: Bool { get }
    func terminate() -> Bool
    /// Calls `ended` on termination, without polling, for as long as the returned value is kept.
    func observeTermination(_ ended: @escaping @Sendable () -> Void) -> Any
}

extension NSRunningApplication: QuittableApp {
    func observeTermination(_ ended: @escaping @Sendable () -> Void) -> Any {
        observe(\.isTerminated, options: [.initial, .new]) { app, _ in
            if app.isTerminated { ended() }
        }
    }
}

struct QuitTarget: Equatable, Sendable {
    var pid: pid_t
    var bundleID: String?
    var bundlePath: String?
    var executablePath: String?
    var isRegular: Bool
}

enum QuitResult: Equatable, Sendable {
    /// The app was asked to quit and has ended.
    case askedToQuit
    /// It was asked and is still running after the time limit, for example because of an unsaved document.
    case stillRunning
    case notPossible
}

enum AppQuit {
    static let protectedIDs: Set<String> = ["com.apple.finder", "com.apple.dock", "com.apple.loginwindow",
                                            "com.apple.windowserver", "com.apple.systemuiserver",
                                            "com.apple.controlcenter", "com.apple.notificationcenterui",
                                            "com.apple.windowmanager", "com.apple.spotlight"]
    /// Where the ordinary apps that ship with macOS live.
    private static let systemAppFolders = ["/system/applications/",
                                           "/system/volumes/preboot/cryptexes/app/system/applications/"]

    static func canQuit(_ target: QuitTarget, ownPID: pid_t = getpid(),
                        ownBundleID: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard target.isRegular, target.pid > 1, target.pid != ownPID,
              let id = target.bundleID, !id.isEmpty, id != ownBundleID, !protectedIDs.contains(id.lowercased()),
              let bundle = target.bundlePath else { return false }
        func clean(_ path: String) -> String { (path as NSString).standardizingPath.lowercased() }
        let app = clean(bundle)
        let executable = target.executablePath.map(clean)
        if [app, executable].compactMap({ $0 }).contains(where: { $0.hasPrefix("/usr/") }) { return false }
        guard app.hasPrefix("/system/") || executable?.hasPrefix("/system/") == true else { return true }
        // Of everything under /System only those apps, running their own executable.
        return app.hasSuffix(".app") && systemAppFolders.contains(where: app.hasPrefix)
            && executable?.hasPrefix(app + "/") == true
    }

    @MainActor static func target(_ app: QuittableApp) -> QuitTarget {
        QuitTarget(pid: app.processIdentifier, bundleID: app.bundleIdentifier, bundlePath: app.bundleURL?.path,
                   executablePath: app.executableURL?.path, isRegular: app.activationPolicy == .regular)
    }

    @MainActor static func running(_ pid: pid_t) -> QuittableApp? { NSRunningApplication(processIdentifier: pid) }

    /// The process of this entry that may be asked to quit. Nil means: show no Quit button.
    @MainActor static func target(for usage: AppUsage,
                                  lookup: @MainActor (pid_t) -> QuittableApp? = { running($0) }) -> QuitTarget? {
        guard let bundle = usage.bundlePath else { return nil }
        for pid in usage.pids {
            guard let found = lookup(pid).map({ target($0) }), found.bundlePath == bundle, canQuit(found) else { continue }
            return found
        }
        return nil
    }

    /// Sends a normal quit request, never a forced one. The caller must have asked the user to confirm.
    /// Everything is checked again here, because the pid may belong to something else by now.
    @MainActor static func quit(_ target: QuitTarget, limit: Duration = .seconds(5),
                                lookup: @MainActor (pid_t) -> QuittableApp? = { running($0) }) async -> QuitResult {
        guard let app = lookup(target.pid), !app.isTerminated else { return .notPossible }
        let now = self.target(app)
        guard now.pid == target.pid, now.bundleID == target.bundleID, now.bundlePath == target.bundlePath,
              canQuit(now) else { return .notPossible }
        let (events, continuation) = AsyncStream.makeStream(of: Bool.self)
        let observation = app.observeTermination { continuation.yield(true) }
        guard app.terminate() else { return .notPossible }
        let deadline = Task {
            try? await Task.sleep(for: limit)
            continuation.yield(false)
        }
        var ended = false
        for await event in events {
            ended = event
            break
        }
        deadline.cancel()
        return withExtendedLifetime(observation) { ended || app.isTerminated ? .askedToQuit : .stillRunning }
    }
}
