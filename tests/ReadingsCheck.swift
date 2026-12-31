// sources: Readings.swift Scan.swift SystemCommand.swift
import Foundation

@main struct ReadingsCheck {
    static func plist(_ value: Any) -> Data {
        try! PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    }

    static func battery(_ changes: [String: Any] = [:], cells: [String: Any] = ["DesignCapacity": 5000, "NominalChargeCapacity": 4500],
                        drop: [String] = []) -> BatteryReading? {
        var entry: [String: Any] = ["BatteryInstalled": true, "CurrentCapacity": 60, "MaxCapacity": 100, "CycleCount": 120,
                                    "IsCharging": false, "ExternalConnected": false, "FullyCharged": false, "TimeRemaining": 200,
                                    "BatteryData": cells]
        entry.merge(changes) { _, new in new }
        for key in drop { entry[key] = nil }
        return BatteryReading.parse(plist([entry]))
    }

    static func batteries() {
        let normal = battery()!
        precondition(normal.percent == 60 && normal.healthPercent == 90 && normal.cycles == 120, "health is nominal / design")
        precondition(normal.state == .onBattery && normal.minutesRemaining == 200 && normal.adapterWatts == nil)
        let charging = battery(["IsCharging": true, "ExternalConnected": true, "TimeRemaining": 30, "AdapterDetails": ["Watts": 67]])!
        precondition(charging.state == .charging && charging.minutesRemaining == 30 && charging.adapterWatts == 67)
        let full = battery(["ExternalConnected": true, "FullyCharged": true, "TimeRemaining": 0, "AdapterDetails": ["Watts": 0]])!
        precondition(full.state == .full && full.minutesRemaining == nil && full.adapterWatts == nil)
        precondition(battery(["ExternalConnected": true])!.state == .pluggedIn)
        precondition(battery(["TimeRemaining": 65535])!.minutesRemaining == nil)
        precondition(battery(["CurrentCapacity": 2500, "MaxCapacity": 5000])!.percent == 50, "mAh scale")
        precondition(battery(["CurrentCapacity": 130])!.percent == nil)
        precondition(battery(["CurrentCapacity": -1])!.percent == nil)
        precondition(battery(["MaxCapacity": 0])!.percent == nil)
        precondition(battery(["CycleCount": -3])!.cycles == nil)
        func health(_ nominal: Int, _ design: Int) -> Int? {
            battery(cells: ["NominalChargeCapacity": nominal, "DesignCapacity": design])!.healthPercent
        }
        precondition(health(4500, 0) == nil && health(-1, 5000) == nil && health(0, 5000) == nil && health(4500, -5) == nil)
        precondition(health(5100, 5000) == 100 && health(6000, 5000) == 100 && health(6100, 5000) == nil)
        precondition(battery(cells: [:])!.healthPercent == nil)
        let bare = battery(drop: ["CurrentCapacity", "CycleCount", "ExternalConnected", "BatteryData"])!
        precondition(bare == BatteryReading(), "missing values stay missing")
        precondition(BatteryReading.parse(Data()) == nil, "no battery: ioreg prints nothing")
        precondition(BatteryReading.parse(plist([Any]())) == nil)
        precondition(BatteryReading.parse(Data("nonsense".utf8)) == nil)
        precondition(battery(["BatteryInstalled": false]) == nil)
    }

    static func system() {
        precondition(SwapReading.parse(used: 5, total: 10) == SwapReading(used: 5, total: 10))
        precondition(SwapReading.parse(used: 0, total: 0) == SwapReading(used: 0, total: 0))
        precondition(SwapReading.parse(used: 11, total: 10) == nil)

        func split(purgeable: UInt64 = 10, speculative: UInt64 = 5, size: Int = 100) -> MemorySplit? {
            MemorySplit.parse(internalPages: 100, externalPages: 40, purgeablePages: purgeable, wiredPages: 30,
                              compressorPages: 20, freePages: 25, speculativePages: speculative, pageSize: size)
        }
        precondition(split() == MemorySplit(app: 9000, wired: 3000, compressed: 2000, cached: 5000, free: 2000))
        precondition(split()!.used == 14000)
        precondition(split(purgeable: 101) == nil && split(speculative: 26) == nil && split(size: 0) == nil)

        precondition(Uptime.parse(boot: 1000, now: 4600) == 3600)
        precondition(Uptime.parse(boot: 0, now: 4600) == nil && Uptime.parse(boot: 5000, now: 4600) == nil)

        let load = LoadReading.parse([1, 4, 2], cores: 8)!
        precondition(load.one == 1 && load.five == 4 && load.fifteen == 2 && load.perCore == 0.5)
        precondition(LoadReading.parse([1, 2], cores: 8) == nil && LoadReading.parse([1, 2, 3], cores: 0) == nil)
        precondition(LoadReading.parse([-1, 2, 3], cores: 8) == nil && LoadReading.parse([.nan, 2, 3], cores: 8) == nil)
    }

    static func disks() {
        let apfs = DiskReading.parse(plist(["VolumeName": "Example", "FilesystemName": "APFS", "SMARTStatus": "Verified",
            "TotalSize": 900, "FreeSpace": 0, "APFSContainerSize": 1000, "APFSContainerFree": 250]))!
        precondition(apfs == DiskReading(name: "Example", fileSystem: "APFS", capacity: 1000, free: 250, smartStatus: "Verified"))
        precondition(apfs.freePercent == 25)
        let plain = DiskReading.parse(plist(["TotalSize": 800, "FreeSpace": 80, "SMARTStatus": "Not Supported"]))!
        precondition(plain.capacity == 800 && plain.free == 80 && plain.smartStatus == "Not Supported")
        let empty = DiskReading.parse(plist(["VolumeName": ""]))!
        precondition(empty == DiskReading() && empty.freePercent == nil)
        precondition(DiskReading.parse(plist(["TotalSize": 0, "FreeSpace": 0]))!.free == nil)
        precondition(DiskReading.parse(plist(["TotalSize": 10, "FreeSpace": 11]))!.free == nil)
        precondition(DiskReading.parse(plist(["TotalSize": 10, "FreeSpace": -1]))!.free == nil)
        precondition(DiskReading.parse(plist(["APFSContainerSize": 10]))!.free == nil, "missing free space is not zero")
        precondition(DiskReading.parse(Data("nonsense".utf8)) == nil)
    }

    static func folders() {
        func node(_ total: Int64, _ rows: [(String, Int64)]) -> FolderNode {
            FolderNode(FolderSum(bytes: total, allocated: total, files: 1),
                       rows.map { FolderRow(name: $0.0, folder: true, bytes: $0.1, allocated: $0.1) })
        }
        var index = FolderIndex(root: URL(fileURLWithPath: "/", isDirectory: true))
        precondition(FolderCategory.group(nil) == nil && FolderCategory.group(index) == nil)
        index.nodes["/"] = node(1000, [("Applications", 100), ("Users", 600), ("Library", 100), ("opt", 20), ("System", 180)])
        index.nodes["/Library"] = node(100, [("Developer", 30), ("Caches", 70)])
        index.nodes["/Users"] = node(600, [("sample", 600)])
        index.nodes["/Users/sample"] = node(600, [("Applications", 10), ("Documents", 50), ("Desktop", 20), ("Downloads", 30),
            ("Pictures", 100), ("Movies", 40), ("Music", 10), ("Developer", 60), ("Library", 200)])
        index.nodes["/Users/sample/Library"] = node(200, [("Developer", 80)])
        let groups = FolderCategory.group(index)!
        precondition(groups.map(\.kind) == FolderCategory.Kind.allCases)
        precondition(groups.map(\.bytes) == [110, 100, 150, 190, 450], "\(groups.map(\.bytes))")
        var other = FolderIndex(root: URL(fileURLWithPath: "/private/tmp/sample", isDirectory: true))
        other.nodes["/private/tmp/sample"] = node(10, [("Applications", 10)])
        precondition(FolderCategory.group(other) == nil, "only a startup disk scan counts")
    }

    static func network() {
        let list = [NetworkReading.Interface(device: "en0", type: "IEEE80211", name: "Wi-Fi"),
                    NetworkReading.Interface(device: "en5", type: "Ethernet", name: "Adapter")]
        let addresses = ["en0": "192.0.2.10", "utun3": "192.0.2.20"]
        precondition(NetworkReading.parse(primary: "en0", interfaces: list, addresses: addresses)
                     == NetworkReading(kind: .wifi, name: "Wi-Fi", address: "192.0.2.10"))
        precondition(NetworkReading.parse(primary: "en5", interfaces: list, addresses: addresses)
                     == NetworkReading(kind: .ethernet, name: "Adapter", address: nil))
        precondition(NetworkReading.parse(primary: "utun3", interfaces: list, addresses: addresses)!.kind == .other)
        precondition(NetworkReading.parse(primary: nil, interfaces: list, addresses: addresses) == nil)
    }

    static func ratings() {
        typealias Level = AtlasRating.Level
        func check(_ metric: AtlasRating.Metric, _ cases: [(Double?, Level?)]) {
            for (value, level) in cases {
                let rating = AtlasRating.rate(metric, value)
                precondition(rating.level == level, "\(metric) \(String(describing: value))")
                precondition((level == nil) == (rating.title == "Not available"))
            }
        }
        check(.diskFree, [(0, .warning), (9.99, .warning), (10, .fair), (19.99, .fair), (20, .good), (100, .good), (100.1, nil), (-1, nil), (nil, nil)])
        check(.batteryHealth, [(0, .warning), (69.9, .warning), (70, .fair), (79.9, .fair), (80, .good), (90, .good), (100, .good), (101, nil), (-1, nil), (nil, nil)])
        check(.batteryCycles, [(0, .good), (799, .good), (800, .fair), (5000, .fair), (-1, nil), (nil, nil)])
        check(.memoryPressure, [(0, nil), (1, .good), (2, .fair), (4, .warning), (5, nil), (nil, nil)])
        check(.swap, [(0, .good), (0.249, .good), (0.25, .fair), (0.999, .fair), (1, .warning), (-0.1, nil), (.nan, nil), (nil, nil)])
        check(.cpuLoad, [(0, .good), (0.69, .good), (0.7, .fair), (1.99, .fair), (2, .warning), (.infinity, nil), (-1, nil), (nil, nil)])
        check(.uptime, [(0, .good), (13.99, .good), (14, .fair), (400, .fair), (-1, nil), (nil, nil)])
        precondition(AtlasRating.rate(.batteryHealth, 89.9).sentence == "Good condition, some capacity lost.")
        precondition(AtlasRating.rate(.batteryHealth, 90).title == "Very good")
        for metric in AtlasRating.Metric.allCases {
            let bands = AtlasRating.table[metric]!.bands
            precondition(bands.map(\.from) == bands.map(\.from).sorted())
            for band in bands {
                precondition(band.sentence.hasSuffix(".") && band.sentence.filter { $0 == "." }.count == 1, "one sentence")
                precondition(!(band.title + band.sentence).contains { $0 == "\u{2013}" || $0 == "\u{2014}" })
            }
        }
    }

    static func main() {
        batteries()
        system()
        disks()
        folders()
        network()
        ratings()
        print("PASS readings: battery, swap, memory, uptime, load, disk, folders, network and rating boundaries on synthetic data")
    }
}
