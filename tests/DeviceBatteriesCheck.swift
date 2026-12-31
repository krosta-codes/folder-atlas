// sources: DeviceBatteries.swift SystemCommand.swift
import Foundation

@main struct DeviceBatteriesCheck {
    static func registry(_ nodes: [[String: Any]]) -> Data {
        try! PropertyListSerialization.data(fromPropertyList: nodes, format: .xml, options: 0)
    }

    static func node(_ name: String?, _ percent: Any?, address: String? = nil, serial: String? = nil) -> [String: Any] {
        var node: [String: Any] = [:]
        node["Product"] = name
        node["BatteryPercent"] = percent
        node["DeviceAddress"] = address
        node["SerialNumber"] = serial
        return node
    }

    static func device(_ name: String, _ address: String, type: String? = nil, _ extra: [String: Any] = [:]) -> [String: Any] {
        var properties = extra
        properties["device_address"] = address
        properties["device_minorType"] = type
        return [name: properties]
    }

    static func profiler(connected: [[String: Any]] = [], other: [[String: Any]] = []) -> Data {
        var section: [String: Any] = ["controller_properties": ["controller_state": "attrib_on"]]
        if !connected.isEmpty { section["device_connected"] = connected }
        if !other.isEmpty { section["device_not_connected"] = other }
        return try! JSONSerialization.data(withJSONObject: ["SPBluetoothDataType": [section]])
    }

    static func levels(_ device: DeviceBattery) -> [String] {
        device.levels.map { "\($0.part.label) \($0.percent)" }
    }

    static let empty = Data()
    static let pods = device("Sample Pods", "AA:00:00:00:00:01", type: "Headphones",
                             ["device_batteryLevelCase": "40 %", "device_batteryLevelLeft": "85%", "device_batteryLevelRight": 90,
                              "device_serialNumber": "SERIAL-SECRET-1"])

    static func devices() {
        let reading = DeviceBattery.parse(ioreg: empty, profiler: profiler(connected: [pods]))!
        precondition(!reading.mayBeIncomplete && reading.devices.count == 1)
        let first = reading.devices[0]
        precondition(first.name == "Sample Pods" && first.kind == .headphones)
        precondition(levels(first) == ["Left 85", "Right 90", "Case 40"])

        let mouse = DeviceBattery.parse(ioreg: registry([node("Sample Mouse", 55, address: "aa-00-00-00-00-02")]), profiler: profiler())!
        precondition(mouse.devices.count == 1 && mouse.devices[0].kind == .mouse && levels(mouse.devices[0]) == ["Battery 55"])

        // One device in both sources, with different separators and case.
        let both = DeviceBattery.parse(
            ioreg: registry([node("Product Name", 61, address: "aa-00-00-00-00-03"),
                             node("Product Name", 61, address: "aa-00-00-00-00-03")]),
            profiler: profiler(connected: [device("Desk Keys", "AA:00:00:00:00:03", type: "Keyboard")]))!
        precondition(both.devices.count == 1, "one device, once")
        precondition(both.devices[0].name == "Desk Keys" && both.devices[0].kind == .keyboard && levels(both.devices[0]) == ["Battery 61"])
        let preferred = DeviceBattery.parse(
            ioreg: registry([node("Sample Pods", 12, serial: "AA0000000001")]), profiler: profiler(connected: [pods]))!
        precondition(preferred.devices.count == 1 && preferred.devices[0].levels.count == 3, "serial in address form matches")

        // Same name, different address: two devices.
        let twins = DeviceBattery.parse(
            ioreg: registry([node("Twin Trackpad", 20, address: "aa-00-00-00-00-05")]),
            profiler: profiler(connected: [device("Twin Trackpad", "AA:00:00:00:00:04", ["device_batteryLevelMain": "70%"])]))!
        precondition(twins.devices.map { levels($0) } == [["Battery 70"], ["Battery 20"]])
        precondition(Set(twins.devices.map(\.id)).count == 2 && twins.devices.allSatisfy { $0.kind == .trackpad })

        let nothing = DeviceBattery.parse(ioreg: empty, profiler: profiler(
            connected: [device("Silent Speaker", "AA:00:00:00:00:06", type: "Speaker")],
            other: [device("Away Pods", "AA:00:00:00:00:07", type: "Headphones", ["device_batteryLevelMain": "100%"])]))!
        precondition(nothing.devices.isEmpty && !nothing.mayBeIncomplete, "no battery key, or not connected")

        let nested = registry([["IORegistryEntryChildren": [node("Nested Mouse", 33)]]])
        precondition(DeviceBattery.parse(ioreg: nested, profiler: profiler())!.devices.map(\.name) == ["Nested Mouse"])
    }

    static func values() {
        func level(_ value: Any) -> Int? {
            let data = profiler(connected: [device("Value", "AA:00:00:00:00:08", ["device_batteryLevelMain": value])])
            return DeviceBattery.parse(ioreg: empty, profiler: data)!.devices.first?.levels[0].percent
        }
        precondition(level("85 %") == 85 && level("85%") == 85 && level("85") == 85 && level(85) == 85)
        precondition(level(0) == 0 && level("0%") == 0 && level(100) == 100, "a reported zero is a value")
        precondition(level("85% (1/2/26, 10:00)") == 85, "text after the percent sign")
        for bad: Any in [101, -1, "101%", "-1%", "", "%", "n/a", "85.5%", 85.5, true, "1000%", "85 of 90"] {
            precondition(level(bad) == nil, "\(bad) must be dropped")
        }
        for bad: Any in [101, -1, true, "full"] {
            let data = registry([node("Bad", bad)])
            precondition(DeviceBattery.parse(ioreg: data, profiler: profiler())!.devices.isEmpty, "\(bad) from ioreg")
        }
        let partly = DeviceBattery.parse(ioreg: empty, profiler: profiler(connected: [
            device("Half", "AA:00:00:00:00:09", ["device_batteryLevelLeft": "101%", "device_batteryLevelRight": "50%"])]))!
        precondition(levels(partly.devices[0]) == ["Right 50"] && partly.devices[0].kind == .headphones)
        // An invalid Bluetooth value does not hide a valid one from the registry.
        let fallback = DeviceBattery.parse(
            ioreg: registry([node("Other", 44, address: "aa-00-00-00-00-10")]),
            profiler: profiler(connected: [device("Gadget", "AA:00:00:00:00:10", ["device_batteryLevelMain": "-1%"])]))!
        precondition(levels(fallback.devices[0]) == ["Battery 44"] && fallback.devices[0].kind == .other)
    }

    static func privacy() {
        let reading = DeviceBattery.parse(
            ioreg: registry([node("AA-00-00-00-00-11", 10, address: "aa-00-00-00-00-11"),
                             node(nil, 11, serial: "SERIAL-SECRET-2")]),
            profiler: profiler(connected: [pods, device("AA:00:00:00:00:12", "AA:00:00:00:00:12", ["device_batteryLevelMain": "12%"])]))!
        precondition(reading.devices.count == 4)
        var dumped = ""
        dump(reading, to: &dumped)
        dumped += String(describing: reading) + String(reflecting: reading)
        let plain = dumped.lowercased().filter { $0 != ":" && $0 != "-" }
        precondition(!plain.contains("aa00000000") && !plain.contains("secret"), "an address or serial got out")
        precondition(reading.devices.filter { $0.name == "Bluetooth device" }.count == 3)
    }

    static func damaged() {
        let junk = Data("{ not a list".utf8)
        let good = profiler(connected: [pods])
        precondition(DeviceBattery.parse(ioreg: junk, profiler: junk) == nil)
        precondition(DeviceBattery.parse(ioreg: nil, profiler: nil) == nil)
        precondition(DeviceBattery.parse(ioreg: nil, profiler: empty) == nil, "no output is not valid JSON")
        precondition(DeviceBattery.parse(ioreg: nil, profiler: Data(#"{"SPBluetoothDataType":[]}"#.utf8)) == nil)
        let half = DeviceBattery.parse(ioreg: junk, profiler: good)!
        precondition(half.mayBeIncomplete && half.devices.count == 1)
        let other = DeviceBattery.parse(ioreg: registry([node("Sample Mouse", 5)]), profiler: junk)!
        precondition(other.mayBeIncomplete && other.devices.count == 1)
    }

    static func commands() async {
        precondition(DeviceBattery.ioregCommand == CommandInvocation(
            tool: "/usr/sbin/ioreg", arguments: ["-a", "-r", "-l", "-k", "BatteryPercent"]))
        precondition(DeviceBattery.profilerCommand == CommandInvocation(
            tool: "/usr/sbin/system_profiler", arguments: ["SPBluetoothDataType", "-json"]))
        let good = profiler(connected: [pods])
        func reading(_ registry: CommandResult, _ bluetooth: CommandResult) async -> DeviceBatteryReading? {
            await DeviceBattery.readWithStatus { invocation, timeout, limit in
                precondition(timeout > .zero && limit > 0)
                if invocation == DeviceBattery.ioregCommand { return registry }
                precondition(invocation == DeviceBattery.profilerCommand, "unexpected command")
                return bluetooth
            }
        }
        let fine = CommandResult.exited(status: 0, output: CommandOutput(stdout: good))
        let none = CommandResult.exited(status: 0, output: CommandOutput())
        let whole = await reading(none, fine)
        precondition(whole?.mayBeIncomplete == false && whole?.devices.count == 1)
        for failure: CommandResult in [.timedOut, .couldNotLaunch, .cancelled,
                                       .exited(status: 1, output: CommandOutput()),
                                       .exited(status: 0, output: CommandOutput(truncated: true))] {
            let partial = await reading(failure, fine)
            precondition(partial?.mayBeIncomplete == true && partial?.devices.count == 1)
            let neither = await reading(failure, failure)
            precondition(neither == nil)
        }
    }

    static func main() async {
        devices()
        values()
        privacy()
        damaged()
        await commands()
        print("PASS device batteries: merge, connected only, value forms, damaged input, commands")
    }
}
