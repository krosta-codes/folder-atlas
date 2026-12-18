import SwiftUI
import Darwin
import IOKit.ps

struct HealthTicks {
    let busy: UInt64
    let idle: UInt64
    func percent(since old: Self) -> Double? {
        guard busy >= old.busy, idle >= old.idle else { return nil }
        let work = Double(busy - old.busy), rest = Double(idle - old.idle)
        return work + rest > 0 ? 100 * work / (work + rest) : nil
    }
}

private func cpuTicks() -> HealthTicks? {
    var info = host_cpu_load_info()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
    let capacity = Int(count)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
            host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
        }
    }
    guard status == KERN_SUCCESS else { return nil }
    let ticks = info.cpu_ticks
    return HealthTicks(busy: UInt64(ticks.0) + UInt64(ticks.1) + UInt64(ticks.3), idle: UInt64(ticks.2))
}

private func memoryBytes() -> Int64? {
    var info = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
    let capacity = Int(count)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
            host_statistics64(host, HOST_VM_INFO64, $0, &count)
        }
    }
    guard status == KERN_SUCCESS else { return nil }
    return (Int64(info.active_count) + Int64(info.wire_count) + Int64(info.compressor_page_count)) * Int64(getpagesize())
}

private func batteryText() -> String {
    guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else { return "Unavailable" }
    for source in sources {
        guard let data = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
              data["Type"] as? String == "InternalBattery",
              let now = data["Current Capacity"] as? Int, let max = data["Max Capacity"] as? Int, max > 0 else { continue }
        return "\(100 * now / max)%" + ((data["Is Charging"] as? Bool == true) ? " · Charging" : "")
    }
    return "No battery"
}

private func transfer() -> [String: UInt64] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [:] }
    defer { freeifaddrs(list) }
    var data: [String: UInt64] = [:]
    var cursor = list
    while let current = cursor?.pointee {
        cursor = current.ifa_next
        guard current.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
              current.ifa_flags & UInt32(IFF_UP | IFF_LOOPBACK) == UInt32(IFF_UP),
              let stats = current.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { continue }
        let name = String(cString: current.ifa_name)
        guard name.hasPrefix("en") else { continue }
        data[name + ".in"] = UInt64(stats.ifi_ibytes)
        data[name + ".out"] = UInt64(stats.ifi_obytes)
    }
    return data
}

func atlasRate(_ data: [String: UInt64], since old: [String: UInt64], seconds: Double) -> Int64? {
    guard seconds > 0, !data.isEmpty, data.keys == old.keys else { return nil }
    var delta: Double = 0
    for (name, value) in data {
        guard let before = old[name], before <= value else { return nil }
        delta += Double(value - before)
    }
    return Int64(delta / seconds)
}

struct StartupRecord: Identifiable {
    let id: URL
    let scope: String
    let issue: Bool
}

private func readStartupFile(_ url: URL) -> Data? {
    let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_size <= 1_048_576,
          let data = try? file.read(upToCount: 1_048_577), data.count == info.st_size else { return nil }
    return data
}

func atlasStartup(_ locations: [(URL, String)], validate: Bool) -> (items: [StartupRecord], inaccessible: Int) {
    var rows = [StartupRecord]()
    var inaccessible = 0
    for (directory, scope) in locations {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                    options: .skipsHiddenFiles) else {
            inaccessible += 1
            continue
        }
        for file in urls where file.pathExtension == "plist" {
            guard let keys = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  keys.isRegularFile == true, keys.isSymbolicLink == false else { continue }
            var issue = false
            if validate {
                if (keys.fileSize ?? Int.max) <= 1_048_576,
                   let bytes = readStartupFile(file),
                   let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
                   let label = plist["Label"] as? String, !label.isEmpty {
                    issue = false
                } else { issue = true }
            }
            rows.append(StartupRecord(id: file, scope: scope, issue: issue))
        }
    }
    return (rows.sorted { $0.id.lastPathComponent < $1.id.lastPathComponent }, inaccessible)
}

private func atlasSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

@MainActor private final class HealthModel: ObservableObject {
    @Published var cpu = "Sampling…"
    @Published var ram = "Sampling…"
    @Published var battery = "Sampling…"
    @Published var disk = "Sampling…"
    @Published var network = "Sampling…"
    @Published var rows: [StartupRecord] = []
    @Published var activity = ""
    @Published var message = ""
    @Published var inventory = ""
    @Published var confirm = false

    func observe() async {
        var ticks: HealthTicks?, traffic: [String: UInt64] = [:], previous = 0.0
        var cycle = 0
        while !Task.isCancelled {
            let time = ProcessInfo.processInfo.systemUptime
            let current = cpuTicks(), counters = transfer()
            if let ticks {
                cpu = current?.percent(since: ticks).map { String(format: "%.0f%%", $0) } ?? "Unavailable"
                network = atlasRate(counters, since: traffic, seconds: time - previous).map { atlasSize($0) + "/s" } ?? "Unavailable"
            }
            ram = memoryBytes().map(atlasSize) ?? "Unavailable"
            if cycle % 10 == 0 {
                battery = batteryText()
                let root = URL(fileURLWithPath: "/", isDirectory: true)
                disk = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity)
                    .map { atlasSize(Int64($0)) } ?? "Unavailable"
            }
            ticks = current
            previous = time
            traffic = counters
            cycle += 1
            do { try await Task.sleep(for: .seconds(cycle == 1 ? 1 : 4), tolerance: .milliseconds(500)) }
            catch { return }
        }
    }

    func inspect(_ validate: Bool) {
        guard activity.isEmpty else { return }
        activity = validate ? "Checking property lists…" : "Reading startup folders…"
        Task {
            let result = await Task.detached(priority: .utility) {
                atlasStartup([(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents"), "User agent"),
                              (URL(fileURLWithPath: "/Library/LaunchAgents"), "Shared agent"),
                              (URL(fileURLWithPath: "/Library/LaunchDaemons"), "Daemon")], validate: validate)
            }.value
            rows = result.items
            inventory = "\(rows.count) definitions" + (result.inaccessible > 0 ? " · \(result.inaccessible) folders unavailable" : "")
            message = validate ? "\(rows.filter(\.issue).count) need review. Checked plist format and Label for files up to 1 MB." : ""
            activity = ""
        }
    }

    func refreshPreviews() {
        guard activity.isEmpty else { return }
        activity = "Reloading Quick Look generators…"
        Task {
            let ok = await Task.detached(priority: .utility) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
                process.arguments = ["-r"]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { return false }
                for _ in 0..<100 {
                    if !process.isRunning { return process.terminationStatus == 0 }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                process.terminate()
                return false
            }.value
            message = ok ? "Quick Look generators reloaded." : "Quick Look could not reload within 10 seconds."
            activity = ""
        }
    }
}

private struct ResourceTiles: View {
    @ObservedObject var model: HealthModel
    let compact: Bool
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: compact ? 260 : 148), spacing: 10)], spacing: 10) {
            tile("CPU", "cpu", model.cpu, .mint)
            tile("Active RAM¹", "memorychip", model.ram, .cyan)
            tile("Battery", "battery.75percent", model.battery, .green)
            tile("Disk free", "internaldrive", model.disk, .orange)
            tile("Network ↕", "network", model.network, .purple)
        }
        Text("¹ Active, wired and compressed memory. Network combines incoming and outgoing Ethernet and Wi-Fi traffic.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    private func tile(_ title: String, _ symbol: String, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 24)
            if compact {
                Text(title)
                Spacer()
                Text(value).monospacedDigit().bold()
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                    Text(value).font(.headline).monospacedDigit()
                }
                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))
    }
}

struct PerformancePane: View {
    @StateObject private var model = HealthModel()
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Text("Performance").font(.largeTitle.bold())
                ResourceTiles(model: model, compact: false)
                Divider()
                Text("Maintenance").font(.title2.bold())
                HStack {
                    Button("Check startup files") { model.inspect(true) }
                    Button("Reload Quick Look…") { model.confirm = true }
                }.disabled(!model.activity.isEmpty)
                if !model.activity.isEmpty {
                    HStack { ProgressView().controlSize(.small); Text(model.activity) }
                } else if !model.message.isEmpty {
                    Text(model.message).font(.callout).textSelection(.enabled)
                }
                Divider()
                Text("Login & background items").font(.title2.bold())
                Text("Manage login apps and background permissions in System Settings. The list below shows installed launch definitions, including inactive ones.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Link("Open Login Items", destination: URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!)
                    Spacer()
                    Text(model.inventory).foregroundStyle(.secondary)
                    Button { model.inspect(false) } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(!model.activity.isEmpty).help("Refresh inventory")
                }
                ForEach(model.rows) { row in
                    HStack {
                        Image(systemName: row.issue ? "exclamationmark.triangle.fill" : "doc.text")
                            .foregroundStyle(row.issue ? Color.orange : Color.secondary)
                        Text(row.id.deletingPathExtension().lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(row.scope).foregroundStyle(.secondary)
                        Button { NSWorkspace.shared.activateFileViewerSelecting([row.id]) } label: {
                            Image(systemName: "magnifyingglass")
                        }.buttonStyle(.borderless).help("Reveal in Finder")
                    }.padding(10).background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                }
            }.padding(24)
        }
        .task { model.inspect(false); await model.observe() }
        .alert("Reload Quick Look generators?", isPresented: $model.confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Reload") { model.refreshPreviews() }
        } message: { Text("macOS will refresh preview plug-ins for your account. Open previews may briefly pause.") }
    }
}

#if !HEALTH_TEST
struct AtlasMonitorMenu: View {
    @ObservedObject var owner: Model
    @ObservedObject var preferences: Preferences
    @Environment(\.openSettings) private var openSettings
    @StateObject private var model = HealthModel()
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Folder Atlas", systemImage: "waveform.path.ecg").font(.headline)
            ResourceTiles(model: model, compact: true)
            Divider()
            HStack {
                Button("Smart Scan") { owner.tool = .smart; openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
                Button("Storage alerts") { owner.tool = .automation; openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
            }
            HStack {
                Button("Settings…") { openSettings() }
                Button("Check for Updates…") {
                    preferences.page = .updates
                    preferences.check(busy: owner.busy, manual: true)
                    openSettings()
                }
            }
            HStack {
                Button("Open Folder Atlas") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }.padding(16).frame(width: 320)
        .task { await model.observe() }
    }
}
#endif
