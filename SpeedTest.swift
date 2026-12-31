import Combine
import Foundation

/// One finished run. A value the tool did not give stays nil.
struct SpeedResult: Equatable, Sendable {
    var download: Double?  // Mbps
    var upload: Double?  // Mbps
    var responsiveness: Double?  // round trips per minute under load
    var idleLatency: Double?  // milliseconds
}

struct SpeedFailure: Error, Equatable, Sendable {
    let sentence: String
}

/// Lowest values that count as good. Speeds in Mbps are met at the value, latency must stay below it.
enum SpeedThreshold {
    // Zoom library, "Calculating bandwidth usage for Zoom Meetings and Phone": group video call at 1080p.
    static let videoCallDownload = 3.0
    static let videoCallUpload = 3.8
    // Netflix Help Center, "Netflix-recommended internet speeds" (help.netflix.com/en/node/306): 1080p and 4K.
    static let hdDownload = 5.0
    static let ultraHDDownload = 15.0
    // FCC 2024 broadband benchmark of 100 down and 20 up (docs.fcc.gov, DOC-401205A1).
    static let largeDownload = 100.0
    static let backupUpload = 20.0
    // NVIDIA GeForce NOW system requirements (nvidia.com/en-us/geforce-now/system-reqs): below 80 ms.
    static let gamingLatency = 80.0
}

struct SpeedUse: Equatable, Sendable {
    let name: String
    let good: Bool

    /// A use whose needed value is missing is left out, not guessed.
    static func list(for result: SpeedResult) -> [SpeedUse] {
        func reaches(_ value: Double?, _ minimum: Double) -> Bool? { value.map { $0 >= minimum } }
        let call: Bool? = result.download.flatMap { down in
            result.upload.map { down >= SpeedThreshold.videoCallDownload && $0 >= SpeedThreshold.videoCallUpload }
        }
        // Idle latency first. Without it, the round trip under load is 60000 / RPM milliseconds.
        let latency = result.idleLatency ?? result.responsiveness.map { 60000 / $0 }
        let table: [(String, Bool?)] = [
            ("Video calls", call),
            ("HD streaming", reaches(result.download, SpeedThreshold.hdDownload)),
            ("4K streaming", reaches(result.download, SpeedThreshold.ultraHDDownload)),
            ("Large downloads", reaches(result.download, SpeedThreshold.largeDownload)),
            ("Online gaming", latency.map { $0 < SpeedThreshold.gamingLatency }),
            ("Cloud backup", reaches(result.upload, SpeedThreshold.backupUpload)),
        ]
        return table.compactMap { name, good in good.map { SpeedUse(name: name, good: $0) } }
    }
}

/// Runs the macOS network quality test, only when asked. Results stay in memory.
@MainActor final class SpeedTest: ObservableObject {
    enum Phase: Equatable {
        case idle
        case running
        case finished(SpeedResult, Date)
        case stopped
        case failed(String)
    }

    static let notice = "The speed test sends data to and from Apple's servers for about 30 seconds. "
        + "It can use several hundred MB on a fast connection."
    nonisolated static let invocation = CommandInvocation(tool: "/usr/bin/networkQuality", arguments: ["-c", "-M", "30"])
    /// The JSON lists every latency sample, so it can be longer than the default limit.
    nonisolated static let outputLimit = 4 * 1024 * 1024

    @Published private(set) var phase = Phase.idle
    private let command: CommandInvocation
    private let timeout: Duration
    private(set) var task: Task<Void, Never>?
    private var run = 0

    init(command: CommandInvocation = SpeedTest.invocation, timeout: Duration = .seconds(45)) {
        self.command = command
        self.timeout = timeout
    }

    deinit { task?.cancel() }

    func start() {
        guard phase != .running else { return }
        phase = .running
        run += 1
        task = Task { [weak self, run, command, timeout] in
            let result = await SystemCommand.run(command, timeout: timeout, outputLimit: Self.outputLimit)
            self?.receive(result, from: run)
        }
    }

    /// Ends the running test at once. Does nothing otherwise, so a finished result stays.
    func stop() {
        guard phase == .running else { return }
        phase = .stopped
        task?.cancel()
    }

    private func receive(_ result: CommandResult, from number: Int) {
        guard number == run, phase == .running else { return }
        switch result {
        case .exited(let status, let output):
            switch Self.parse(output.stdout, status: status) {
            case .success(let speeds): phase = .finished(speeds, Date())
            case .failure(let failure): phase = .failed(failure.sentence)
            }
        case .timedOut: phase = .failed("The speed test took too long and was ended.")
        case .couldNotLaunch: phase = .failed("The speed test could not be started on this Mac.")
        case .cancelled, .passwordCancelled: phase = .stopped
        }
    }

    nonisolated static func parse(_ data: Data, status: Int32 = 0) -> Result<SpeedResult, SpeedFailure> {
        let unreadable = SpeedFailure(sentence: "The speed test did not return a readable result.")
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(unreadable)
        }
        let code = (json["error_code"] as? NSNumber)?.intValue ?? 0
        if code != 0 || !((json["error_domain"] as? String) ?? "").isEmpty {
            return .failure(SpeedFailure(sentence: "The speed test reported an error. Check the internet connection and try again."))
        }
        guard status == 0 else { return .failure(SpeedFailure(sentence: "The speed test did not finish.")) }
        func value(_ key: String) -> Double? {
            guard let number = (json[key] as? NSNumber)?.doubleValue, number > 0 else { return nil }
            return number
        }
        // Throughput arrives in bits per second.
        let speeds = SpeedResult(download: value("dl_throughput").map { $0 / 1_000_000 },
                                 upload: value("ul_throughput").map { $0 / 1_000_000 },
                                 responsiveness: value("responsiveness"), idleLatency: value("base_rtt"))
        guard speeds.download != nil || speeds.upload != nil else {
            return .failure(SpeedFailure(sentence: "The speed test returned no speeds."))
        }
        return .success(speeds)
    }
}
