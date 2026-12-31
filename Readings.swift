import Foundation
import Darwin
import SystemConfiguration

// Parsers are pure and tested on fixtures. The readers below them only fetch the raw input.

struct BatteryReading: Equatable, Sendable {
    enum State: Equatable, Sendable { case charging, full, pluggedIn, onBattery }
    var percent: Int?
    var healthPercent: Int?
    var cycles: Int?
    var state: State?
    /// Minutes until full while charging, until empty on battery.
    var minutesRemaining: Int?
    var adapterWatts: Int?

    /// `ioreg -a -rn AppleSmartBattery`. Nil when there is no battery.
    static func parse(_ data: Data) -> BatteryReading? {
        guard let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]],
              let entry = list.first, entry["BatteryInstalled"] as? Bool != false else { return nil }
        var reading = BatteryReading()
        // MaxCapacity is the full-charge scale (100, or mAh on Intel). It says nothing about wear.
        if let now = entry["CurrentCapacity"] as? Int, let full = entry["MaxCapacity"] as? Int,
           full > 0, now >= 0, now <= full {
            reading.percent = Int((100 * Double(now) / Double(full)).rounded())
        }
        let cells = entry["BatteryData"] as? [String: Any]
        if let nominal = cells?["NominalChargeCapacity"] as? Int, let design = cells?["DesignCapacity"] as? Int,
           nominal > 0, design > 0 {
            let health = (100 * Double(nominal) / Double(design)).rounded()
            // New cells often measure a little above their design value; far above it is a bad reading.
            if health <= 120 { reading.healthPercent = Int(min(health, 100)) }
        }
        if let cycles = entry["CycleCount"] as? Int, cycles >= 0 { reading.cycles = cycles }
        if let external = entry["ExternalConnected"] as? Bool {
            if entry["IsCharging"] as? Bool == true { reading.state = .charging }
            else if !external { reading.state = .onBattery }
            else { reading.state = entry["FullyCharged"] as? Bool == true ? .full : .pluggedIn }
        }
        // 65535 means macOS is still estimating.
        if reading.state == .charging || reading.state == .onBattery,
           let minutes = entry["TimeRemaining"] as? Int, minutes > 0, minutes < 65535 {
            reading.minutesRemaining = minutes
        }
        if entry["ExternalConnected"] as? Bool == true,
           let watts = (entry["AdapterDetails"] as? [String: Any])?["Watts"] as? Int, watts > 0 {
            reading.adapterWatts = watts
        }
        return reading
    }

    static func read() async -> BatteryReading? {
        await toolOutput("/usr/sbin/ioreg", ["-a", "-rn", "AppleSmartBattery"]).flatMap(parse)
    }
}

struct SwapReading: Equatable, Sendable {
    let used: Int64
    let total: Int64

    static func parse(used: UInt64, total: UInt64) -> SwapReading? {
        guard used <= total, total <= UInt64(Int64.max) else { return nil }
        return SwapReading(used: Int64(used), total: Int64(total))
    }

    static func read() -> SwapReading? {
        var usage = xsw_usage()
        guard sysctlValue("vm.swapusage", &usage) else { return nil }
        return parse(used: usage.xsu_used, total: usage.xsu_total)
    }
}

/// Bytes, split the way Activity Monitor names them.
struct MemorySplit: Equatable, Sendable {
    let app: Int64
    let wired: Int64
    let compressed: Int64
    let cached: Int64
    let free: Int64
    var used: Int64 { app + wired + compressed }

    /// Page counts from `vm_statistics64`.
    static func parse(internalPages: UInt64, externalPages: UInt64, purgeablePages: UInt64, wiredPages: UInt64,
                      compressorPages: UInt64, freePages: UInt64, speculativePages: UInt64, pageSize: Int) -> MemorySplit? {
        guard pageSize > 0, purgeablePages <= internalPages, speculativePages <= freePages else { return nil }
        func bytes(_ pages: UInt64) -> Int64 { Int64(pages) * Int64(pageSize) }
        return MemorySplit(app: bytes(internalPages - purgeablePages), wired: bytes(wiredPages),
                           compressed: bytes(compressorPages), cached: bytes(externalPages + purgeablePages),
                           free: bytes(freePages - speculativePages))
    }

    static func read() -> MemorySplit? {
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
        return parse(internalPages: UInt64(info.internal_page_count), externalPages: UInt64(info.external_page_count),
                     purgeablePages: UInt64(info.purgeable_count), wiredPages: UInt64(info.wire_count),
                     compressorPages: UInt64(info.compressor_page_count), freePages: UInt64(info.free_count),
                     speculativePages: UInt64(info.speculative_count), pageSize: Int(getpagesize()))
    }
}

enum MemoryPressure: Int, Sendable {
    // The kernel's values, the same ones DispatchSource.MemoryPressureEvent uses.
    case normal = 1, elevated = 2, critical = 4

    static func read() -> MemoryPressure? {
        var level: Int32 = 0
        guard sysctlValue("kern.memorystatus_vm_pressure_level", &level) else { return nil }
        return MemoryPressure(rawValue: Int(level))
    }
}

enum Uptime {
    static func parse(boot: Int, now: Double) -> Double? {
        guard boot > 0, now >= Double(boot) else { return nil }
        return now - Double(boot)
    }

    /// Seconds since the Mac started, sleep included.
    static func read() -> Double? {
        var boot = timeval()
        guard sysctlValue("kern.boottime", &boot) else { return nil }
        return parse(boot: boot.tv_sec, now: Date().timeIntervalSince1970)
    }
}

struct LoadReading: Equatable, Sendable {
    let one: Double
    let five: Double
    let fifteen: Double
    let cores: Int
    /// The five minute average per core, which is what the CPU load rating takes.
    var perCore: Double { five / Double(cores) }

    static func parse(_ values: [Double], cores: Int) -> LoadReading? {
        guard values.count == 3, cores > 0, values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        return LoadReading(one: values[0], five: values[1], fifteen: values[2], cores: cores)
    }

    static func read() -> LoadReading? {
        var values = [Double](repeating: 0, count: 3)
        guard getloadavg(&values, 3) == 3 else { return nil }
        return parse(values, cores: ProcessInfo.processInfo.activeProcessorCount)
    }
}

struct DiskReading: Equatable, Sendable {
    var name: String?
    var fileSystem: String?
    var capacity: Int64?
    var free: Int64?
    /// The word macOS uses, such as "Verified" or "Not Supported". There is no percentage.
    var smartStatus: String?

    /// `diskutil info -plist /`
    static func parse(_ data: Data) -> DiskReading? {
        guard let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        func text(_ key: String) -> String? { (info[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        var disk = DiskReading(name: text("VolumeName"), fileSystem: text("FilesystemName"), smartStatus: text("SMARTStatus"))
        // On APFS the space belongs to the container; the volume's own FreeSpace reads 0.
        let apfs = info["APFSContainerSize"] != nil
        let capacity = (info[apfs ? "APFSContainerSize" : "TotalSize"] as? NSNumber)?.int64Value
        let free = (info[apfs ? "APFSContainerFree" : "FreeSpace"] as? NSNumber)?.int64Value
        if let capacity, capacity > 0 {
            disk.capacity = capacity
            if let free, free >= 0, free <= capacity { disk.free = free }
        }
        return disk
    }

    var freePercent: Double? {
        guard let free, let capacity, capacity > 0 else { return nil }
        return 100 * Double(free) / Double(capacity)
    }

    static func read() async -> DiskReading? {
        await toolOutput("/usr/sbin/diskutil", ["info", "-plist", "/"]).flatMap(parse)
    }
}

struct FolderCategory: Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case applications = "Applications"
        case documents = "Documents"
        case media = "Photos and media"
        case developer = "Developer"
        case other = "System and other"
    }
    let kind: Kind
    /// Space on disk.
    let bytes: Int64

    /// Groups the finished scan of the startup disk. Nil without one; nothing is scanned here.
    /// Folders the scan index left out as too small count as System and other.
    static func group(_ index: FolderIndex?) -> [FolderCategory]? {
        guard let index, index.root.path == "/", let top = index.node(index.root) else { return nil }
        var sums: [Kind: Int64] = [:]
        func children(_ path: String) -> [FolderRow] {
            index.node(URL(fileURLWithPath: path, isDirectory: true))?.rows.filter(\.folder) ?? []
        }
        for row in top.rows where row.folder {
            switch row.name {
            case "Applications": sums[.applications, default: 0] += row.allocated
            case "opt": sums[.developer, default: 0] += row.allocated
            case "Library":
                for item in children("/Library") where item.name == "Developer" { sums[.developer, default: 0] += item.allocated }
            case "Users":
                for user in children("/Users") {
                    let home = "/Users/" + user.name
                    for item in children(home) {
                        switch item.name {
                        case "Applications": sums[.applications, default: 0] += item.allocated
                        case "Documents", "Desktop", "Downloads": sums[.documents, default: 0] += item.allocated
                        case "Pictures", "Movies", "Music": sums[.media, default: 0] += item.allocated
                        case "Developer": sums[.developer, default: 0] += item.allocated
                        case "Library":
                            for inner in children(home + "/Library") where inner.name == "Developer" {
                                sums[.developer, default: 0] += inner.allocated
                            }
                        default: break
                        }
                    }
                }
            default: break
            }
        }
        sums[.other] = max(0, top.allocated - sums.values.reduce(0, +))
        return Kind.allCases.compactMap { kind in
            sums[kind].flatMap { $0 > 0 ? FolderCategory(kind: kind, bytes: $0) : nil }
        }
    }
}

struct NetworkReading: Equatable, Sendable {
    enum Kind: String, Sendable { case wifi = "Wi-Fi", ethernet = "Ethernet", other = "Other" }
    struct Interface: Equatable, Sendable {
        let device: String
        /// SystemConfiguration interface type.
        let type: String
        let name: String?
    }
    let kind: Kind
    let name: String?
    let address: String?

    /// Nil when no interface carries the default route.
    static func parse(primary: String?, interfaces: [Interface], addresses: [String: String]) -> NetworkReading? {
        guard let primary, !primary.isEmpty else { return nil }
        let match = interfaces.first { $0.device == primary }
        let kind: Kind = match?.type == "IEEE80211" ? .wifi : match?.type == "Ethernet" ? .ethernet : .other
        return NetworkReading(kind: kind, name: match?.name, address: addresses[primary])
    }

    /// Reads local configuration only. The Wi-Fi network name would need Location access, so it is not read.
    static func read() -> NetworkReading? {
        let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        let interfaces = all.compactMap { item -> Interface? in
            guard let device = SCNetworkInterfaceGetBSDName(item) as String?,
                  let type = SCNetworkInterfaceGetInterfaceType(item) as String? else { return nil }
            return Interface(device: device, type: type, name: SCNetworkInterfaceGetLocalizedDisplayName(item) as String?)
        }
        return parse(primary: global?["PrimaryInterface"] as? String, interfaces: interfaces, addresses: localAddresses())
    }

    private static func localAddresses() -> [String: String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [:] }
        defer { freeifaddrs(list) }
        var found: [String: String] = [:]
        var cursor = list
        while let current = cursor?.pointee {
            cursor = current.ifa_next
            guard let address = current.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            found[String(cString: current.ifa_name)] = text
        }
        return found
    }
}

struct AtlasRating: Equatable, Sendable {
    enum Level: Sendable { case good, fair, warning }
    enum Metric: CaseIterable, Sendable {
        /// Percent of the disk that is free.
        case diskFree
        /// Percent of design capacity.
        case batteryHealth
        case batteryCycles
        /// `MemoryPressure.rawValue`.
        case memoryPressure
        /// Swap used divided by installed memory.
        case swap
        /// `LoadReading.perCore`.
        case cpuLoad
        /// Days since the Mac started.
        case uptime
    }
    let title: String
    /// Nil when there is no value to rate.
    let level: Level?
    let sentence: String

    static let unavailable = AtlasRating(title: "Not available", level: nil, sentence: "macOS did not provide this value.")

    /// Each band starts at `from` and ends where the next one starts.
    struct Band { let from: Double; let title: String; let level: Level; let sentence: String }
    struct Scale { let maximum: Double; let bands: [Band] }

    static let table: [Metric: Scale] = [
        .diskFree: Scale(maximum: 100, bands: [
            Band(from: 0, title: "Almost full", level: .warning, sentence: "Free some space soon so macOS can keep working well."),
            Band(from: 10, title: "Getting full", level: .fair, sentence: "There is still room, but it is worth a cleanup."),
            Band(from: 20, title: "Enough space", level: .good, sentence: "The disk has plenty of room.")]),
        .batteryHealth: Scale(maximum: 100, bands: [
            Band(from: 0, title: "Worn", level: .warning, sentence: "Much capacity is lost, so consider a battery service."),
            Band(from: 70, title: "Aging", level: .fair, sentence: "Noticeable capacity is lost and runtime is shorter."),
            Band(from: 80, title: "Good", level: .good, sentence: "Good condition, some capacity lost."),
            Band(from: 90, title: "Very good", level: .good, sentence: "The battery holds nearly its full capacity.")]),
        .batteryCycles: Scale(maximum: .greatestFiniteMagnitude, bands: [
            Band(from: 0, title: "Normal", level: .good, sentence: "The battery has many charge cycles left."),
            Band(from: 800, title: "Well used", level: .fair, sentence: "The battery is close to or past its typical cycle rating.")]),
        .memoryPressure: Scale(maximum: 4, bands: [
            Band(from: 1, title: "Normal", level: .good, sentence: "There is enough memory for what is running."),
            Band(from: 2, title: "Elevated", level: .fair, sentence: "Memory is getting tight, so closing unused apps helps."),
            Band(from: 4, title: "Critical", level: .warning, sentence: "Memory is short and the Mac may slow down.")]),
        .swap: Scale(maximum: .greatestFiniteMagnitude, bands: [
            Band(from: 0, title: "Low", level: .good, sentence: "Little memory has been moved to disk."),
            Band(from: 0.25, title: "In use", level: .fair, sentence: "Some memory has been moved to disk, which is normal under load."),
            Band(from: 1, title: "Heavy", level: .warning, sentence: "More memory is on disk than the Mac has installed, so restart or close apps.")]),
        .cpuLoad: Scale(maximum: .greatestFiniteMagnitude, bands: [
            Band(from: 0, title: "Calm", level: .good, sentence: "The processor has room to spare."),
            Band(from: 0.7, title: "Busy", level: .fair, sentence: "The processor is working hard right now."),
            Band(from: 2, title: "Overloaded", level: .warning, sentence: "Far more work is waiting than the processor can handle.")]),
        .uptime: Scale(maximum: .greatestFiniteMagnitude, bands: [
            Band(from: 0, title: "Recently started", level: .good, sentence: "No restart is needed."),
            Band(from: 14, title: "Long running", level: .fair, sentence: "A restart can clear leftover processes.")])
    ]

    static func rate(_ metric: Metric, _ value: Double?) -> AtlasRating {
        guard let value, value.isFinite, let scale = table[metric], value <= scale.maximum,
              let band = scale.bands.last(where: { value >= $0.from }) else { return unavailable }
        return AtlasRating(title: band.title, level: band.level, sentence: band.sentence)
    }
}

private func sysctlValue<T>(_ name: String, _ value: inout T) -> Bool {
    var size = MemoryLayout<T>.size
    let status = withUnsafeMutableBytes(of: &value) { sysctlbyname(name, $0.baseAddress, &size, nil, 0) }
    return status == 0 && size == MemoryLayout<T>.size
}

private func toolOutput(_ tool: String, _ arguments: [String]) async -> Data? {
    let result = await SystemCommand.run(CommandInvocation(tool: tool, arguments: arguments),
                                         timeout: .seconds(10), outputLimit: 1_048_576)
    guard case .exited(0, let output) = result, !output.truncated else { return nil }
    return output.stdout
}
