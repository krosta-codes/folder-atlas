import Foundation

/// Temperatures in °C. A value macOS does not give is nil.
struct TemperatureReading: Equatable, Sendable {
    var cpu: Double?
    var disk: Double?
    var battery: Double?

    /// The hottest sensor of each kind. Names as seen on Apple M4; unrecognised sensors are ignored,
    /// so a Mac that names them differently shows nothing.
    static func parse(_ sensors: [(name: String, value: Double)]) -> TemperatureReading {
        var reading = TemperatureReading()
        for sensor in sensors {
            // Unused channels report about -22. The range also drops NaN and infinity.
            guard (1...125).contains(sensor.value) else { continue }
            let name = sensor.name.lowercased()
            if name.contains("tdie") {
                reading.cpu = max(reading.cpu ?? sensor.value, sensor.value)
            } else if name.hasPrefix("nand ") {
                reading.disk = max(reading.disk ?? sensor.value, sensor.value)
            } else if name.hasSuffix("battery") {
                reading.battery = max(reading.battery ?? sensor.value, sensor.value)
            }
        }
        return reading
    }

    /// One read off the main thread. Nil when there is nothing to show.
    static func read() async -> TemperatureReading? {
        await Task.detached(priority: .utility) {
            guard let library = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
                return nil
            }
            defer { dlclose(library) }
            return autoreleasepool { readNow { dlsym(library, $0) } }
        }.value
    }

    /// The blocking read behind `read()`, with the symbol lookup passed in.
    static func readNow(lookup: (String) -> UnsafeMutableRawPointer?) -> TemperatureReading? {
        guard let events = HIDEvents(lookup: lookup) else { return nil }
        let reading = parse(events.temperatures())
        return reading == TemperatureReading() ? nil : reading
    }
}

/// The private IOKit HID event system calls, all resolved at run time.
private struct HIDEvents {
    // Create and Copy return an owned object: takeRetainedValue() releases it exactly once.
    private typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatching = @convention(c) (AnyObject, CFDictionary) -> Void
    private typealias CopyServices = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias CopyProperty = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias CopyEvent = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias FloatValue = @convention(c) (AnyObject, UInt32) -> Double

    private let create: Create
    private let setMatching: SetMatching
    private let copyServices: CopyServices
    private let copyProperty: CopyProperty
    private let copyEvent: CopyEvent
    private let floatValue: FloatValue

    init?(lookup: (String) -> UnsafeMutableRawPointer?) {
        guard let create = lookup("IOHIDEventSystemClientCreate"),
              let setMatching = lookup("IOHIDEventSystemClientSetMatching"),
              let copyServices = lookup("IOHIDEventSystemClientCopyServices"),
              let copyProperty = lookup("IOHIDServiceClientCopyProperty"),
              let copyEvent = lookup("IOHIDServiceClientCopyEvent"),
              let floatValue = lookup("IOHIDEventGetFloatValue") else { return nil }
        self.create = unsafeBitCast(create, to: Create.self)
        self.setMatching = unsafeBitCast(setMatching, to: SetMatching.self)
        self.copyServices = unsafeBitCast(copyServices, to: CopyServices.self)
        self.copyProperty = unsafeBitCast(copyProperty, to: CopyProperty.self)
        self.copyEvent = unsafeBitCast(copyEvent, to: CopyEvent.self)
        self.floatValue = unsafeBitCast(floatValue, to: FloatValue.self)
    }

    /// Empty when the client cannot be made or no sensor answers.
    func temperatures() -> [(name: String, value: Double)] {
        guard let client = create(kCFAllocatorDefault)?.takeRetainedValue() else { return [] }
        // Apple vendor usage page, temperature sensor usage.
        setMatching(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        guard let services = copyServices(client)?.takeRetainedValue() as [AnyObject]? else { return [] }
        let temperature: Int64 = 15
        return services.compactMap { service in
            guard let name = copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String,
                  let event = copyEvent(service, temperature, 0, 0)?.takeRetainedValue() else { return nil }
            // The level field of an event type is the type shifted into the upper half.
            return (name, floatValue(event, UInt32(temperature) << 16))
        }
    }
}
