// sources: Sensors.swift
import Foundation

@main struct SensorsCheck {
    static let symbols = ["IOHIDEventSystemClientCreate", "IOHIDEventSystemClientSetMatching",
                          "IOHIDEventSystemClientCopyServices", "IOHIDServiceClientCopyProperty",
                          "IOHIDServiceClientCopyEvent", "IOHIDEventGetFloatValue"]

    static func main() {
        let normal = TemperatureReading.parse([
            ("PMU tdie1", 55), ("PMU2 tdie3", 64.5), ("PMU tdie2", 60), ("PMU tdev2", 90), ("PMU tcal", 91),
            ("NAND CH0 temp", 41), ("NAND CH1 temp", 44), ("gas gauge battery", 31), ("gas gauge battery", 33)])
        precondition(normal == TemperatureReading(cpu: 64.5, disk: 44, battery: 33), "hottest of each kind")

        for bad in [-22.0, 0, 0.99, 125.01, 126, .nan, .infinity, -.infinity] {
            let only = TemperatureReading.parse([("PMU tdie1", bad), ("NAND CH0 temp", bad), ("gas gauge battery", bad)])
            precondition(only == TemperatureReading(), "out of range is discarded: \(bad)")
            for pair in [[bad, 50], [50, bad]] {
                let mixed = TemperatureReading.parse(pair.map { ("PMU tdie1", $0) })
                precondition(mixed.cpu == 50, "a bad value does not hide a good one: \(bad)")
            }
        }
        let edges = TemperatureReading.parse([("PMU tdie1", 125), ("NAND CH0 temp", 1)])
        precondition(edges.cpu == 125 && edges.disk == 1)

        let unknown = TemperatureReading.parse([("PMU tdev2", 50), ("PMU tcal", 51), ("als-temp", 30),
                                                ("battery charger proximity", 40), ("?", 45)])
        precondition(unknown == TemperatureReading(), "unclassified sensors are ignored")
        precondition(TemperatureReading.parse([]) == TemperatureReading())
        let battery = TemperatureReading.parse([("gas gauge battery", 33)])
        precondition(battery == TemperatureReading(battery: 33))

        // Every lookup but the missing one gets a dummy address; none may be called.
        let dummy = UnsafeMutableRawPointer(bitPattern: 1)
        for missing in symbols {
            var asked: [String] = []
            let reading = TemperatureReading.readNow { name in
                asked.append(name)
                return name == missing ? nil : dummy
            }
            precondition(reading == nil, "missing \(missing) gives nil")
            precondition(asked.last == missing)
        }
        print("PASS sensors: ranges, classification, missing symbols")
    }
}
