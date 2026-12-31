import Foundation

/// Battery levels of connected input and audio devices. macOS documents neither source, so the
/// key names may change with an update. Addresses and serial numbers are used to match the two
/// sources and are not kept.
struct DeviceBattery: Identifiable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable { case mouse, keyboard, trackpad, headphones, other }

    enum Part: Int, Sendable {
        case single, left, right, chargingCase

        var label: String {
            switch self {
            case .single: return "Battery"
            case .left: return "Left"
            case .right: return "Right"
            case .chargingCase: return "Case"
            }
        }
    }

    struct Level: Equatable, Sendable {
        let part: Part
        let percent: Int
    }

    let id: String
    let name: String
    let kind: Kind
    /// Never empty, every percentage between 0 and 100.
    let levels: [Level]
}

struct DeviceBatteryReading: Equatable, Sendable {
    let devices: [DeviceBattery]
    /// One of the two sources could not be read.
    let mayBeIncomplete: Bool
}

extension DeviceBattery {
    static let ioregCommand = CommandInvocation(tool: "/usr/sbin/ioreg", arguments: ["-a", "-r", "-l", "-k", "BatteryPercent"])
    static let profilerCommand = CommandInvocation(tool: "/usr/sbin/system_profiler", arguments: ["SPBluetoothDataType", "-json"])

    typealias Runner = @Sendable (CommandInvocation, Duration, Int) async -> CommandResult

    /// Nil when the levels could not be read. Empty when no connected device reports a battery.
    /// An empty list with a failed source is nil too, since it proves nothing.
    static func read() async -> [DeviceBattery]? {
        guard let reading = await readWithStatus(), !(reading.devices.isEmpty && reading.mayBeIncomplete) else { return nil }
        return reading.devices
    }

    /// Like `read()`, and says whether a source was missing.
    static func readWithStatus(run: Runner = { await SystemCommand.run($0, timeout: $1, outputLimit: $2) }) async -> DeviceBatteryReading? {
        async let registry = run(ioregCommand, .seconds(10), 4 << 20)
        async let profiler = run(profilerCommand, .seconds(20), 1 << 20)
        return parse(ioreg: complete(await registry), profiler: complete(await profiler))
    }

    private static func complete(_ result: CommandResult) -> Data? {
        guard case .exited(0, let output) = result, !output.truncated else { return nil }
        return output.stdout
    }

    /// Nil data stands for a source that did not run. Nil result when neither source is usable.
    static func parse(ioreg: Data?, profiler: Data?) -> DeviceBatteryReading? {
        let registry = ioreg.flatMap(registryEntries)
        let bluetooth = profiler.flatMap(profilerEntries)
        guard registry != nil || bluetooth != nil else { return nil }

        // Bluetooth first: it has the name the user gave the device and the finer levels.
        var merged: [Entry] = []
        var positions: [String: Int] = [:]
        for entry in (bluetooth ?? []) + (registry ?? []) {
            guard let address = entry.address, let index = positions[address] else {
                if let address = entry.address { positions[address] = merged.count }
                merged.append(entry)
                continue
            }
            if merged[index].levels.isEmpty { merged[index].levels = entry.levels }
            if merged[index].name == nil { merged[index].name = entry.name }
            if merged[index].kind == .other { merged[index].kind = entry.kind }
        }

        let listed = merged.filter { !$0.levels.isEmpty }
            .map { (name: $0.name ?? fallbackName($0.kind), entry: $0) }
            .sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? ($0.entry.address ?? "") < ($1.entry.address ?? "") : order == .orderedAscending
            }
        var seen: [String: Int] = [:]
        let devices = listed.map { item -> DeviceBattery in
            let key = "\(item.entry.kind.rawValue)#\(item.name)"
            seen[key, default: 0] += 1
            return DeviceBattery(id: "\(seen[key]!)#\(key)", name: item.name, kind: item.entry.kind, levels: item.entry.levels)
        }
        return DeviceBatteryReading(devices: devices, mayBeIncomplete: registry == nil || bluetooth == nil)
    }

    private struct Entry {
        var address: String?
        var name: String?
        var kind: Kind
        var levels: [Level]
    }

    /// The `ioreg -a` tree. No output at all means that no service has the key.
    private static func registryEntries(_ data: Data) -> [Entry]? {
        if data.allSatisfy({ [9, 10, 13, 32].contains($0) }) { return [] }
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let list = root as? [[String: Any]] else { return nil }
        var entries: [Entry] = []
        var pending = list
        while !pending.isEmpty {
            let node = pending.removeFirst()
            pending += node["IORegistryEntryChildren"] as? [[String: Any]] ?? []
            guard let percent = percentage(node["BatteryPercent"]) else { continue }
            let product = node["Product"] as? String
            entries.append(Entry(address: address(node["DeviceAddress"]) ?? address(node["SerialNumber"]),
                                 name: usableName(product), kind: kind(of: product),
                                 levels: [Level(part: .single, percent: percent)]))
        }
        return entries
    }

    /// Connected devices only: macOS keeps the last known levels of the others.
    private static func profilerEntries(_ data: Data) -> [Entry]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sections = root["SPBluetoothDataType"] as? [[String: Any]], !sections.isEmpty else { return nil }
        let keys: [(String, Part)] = [("device_batteryLevelMain", .single), ("device_batteryLevelLeft", .left),
                                      ("device_batteryLevelRight", .right), ("device_batteryLevelCase", .chargingCase)]
        var entries: [Entry] = []
        for section in sections {
            for item in section["device_connected"] as? [[String: Any]] ?? [] {
                for (name, value) in item {
                    guard let properties = value as? [String: Any] else { continue }
                    let levels = keys.compactMap { key, part in
                        percentage(properties[key]).map { Level(part: part, percent: $0) }
                    }
                    var type = kind(of: properties["device_minorType"] as? String)
                    if type == .other { type = kind(of: name) }
                    if type == .other && levels.contains(where: { $0.part != .single }) { type = .headphones }
                    entries.append(Entry(address: address(properties["device_address"]), name: usableName(name),
                                         kind: type, levels: levels))
                }
            }
        }
        return entries
    }

    /// A whole number from 0 to 100, as a number or as text such as "85%" or "85 %".
    /// Text after the percent sign is ignored.
    private static func percentage(_ value: Any?) -> Int? {
        let number: Int
        if let text = value as? String {
            let pattern = #/\s*([0-9]{1,3})(?:\s*%(?:\s.*)?|\s*)/#
            guard let match = text.wholeMatch(of: pattern), let parsed = Int(match.1) else { return nil }
            number = parsed
        } else if let raw = value as? NSNumber, CFGetTypeID(raw) != CFBooleanGetTypeID(),
                  let exact = Int(exactly: raw.doubleValue) {
            number = exact
        } else {
            return nil
        }
        return (0...100).contains(number) ? number : nil
    }

    /// Twelve hex digits, whatever the separator and case.
    private static func address(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let digits = text.lowercased().filter { $0 != ":" && $0 != "-" }
        return digits.count == 12 && digits.allSatisfy(\.isHexDigit) ? digits : nil
    }

    /// Nil for a blank name, or an address that stands in for one.
    private static func usableName(_ name: String?) -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              address(trimmed) == nil else { return nil }
        return trimmed
    }

    private static func kind(of text: String?) -> Kind {
        let text = text?.lowercased() ?? ""
        if text.contains("trackpad") { return .trackpad }
        if text.contains("keyboard") { return .keyboard }
        if text.contains("mouse") { return .mouse }
        if ["headphone", "headset", "airpods"].contains(where: text.contains) { return .headphones }
        return .other
    }

    private static func fallbackName(_ kind: Kind) -> String {
        kind == .other ? "Bluetooth device" : kind.rawValue.capitalized
    }
}
