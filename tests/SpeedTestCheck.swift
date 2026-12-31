// sources: SystemCommand.swift SpeedTest.swift
import Foundation

// Synthetic only. The network test itself never runs; a sleeping shell stands in for it.
@main struct SpeedTestCheck {
    @MainActor static func main() async throws {
        alarm(60)
        parsing()
        uses()
        try await model()
        var status: Int32 = 0
        precondition(waitpid(-1, &status, WNOHANG) == -1 && errno == ECHILD, "child processes remain")
        print("PASS speed test: parsing, failures, use thresholds, start, stop and double start")
    }

    static func parse(_ json: String, status: Int32 = 0) -> Result<SpeedResult, SpeedFailure> {
        SpeedTest.parse(Data(json.utf8), status: status)
    }

    static func failed(_ result: Result<SpeedResult, SpeedFailure>) -> Bool {
        if case .failure(let failure) = result { return failure.sentence.hasSuffix(".") }
        return false
    }

    static let fixture = #"{"dl_throughput":250000000,"ul_throughput":40000000,"responsiveness":900.5,"base_rtt":18.25,"dl_flows":12}"#

    static func parsing() {
        precondition(parse(fixture) == .success(SpeedResult(download: 250, upload: 40, responsiveness: 900.5, idleLatency: 18.25)),
                     "values, units, or direction wrong")
        precondition(parse(#"{"dl_throughput":8000000}"#) == .success(SpeedResult(download: 8)), "missing values must stay nil")
        precondition(parse(#"{"ul_throughput":8000000,"dl_throughput":0,"base_rtt":"x"}"#)
            == .success(SpeedResult(upload: 8)), "zero and wrong types are not values")
        precondition(parse(#"{"dl_throughput":8000000,"error_code":0}"#) == .success(SpeedResult(download: 8)))
        for error in [#""error_code":-1009"#, #""error_domain":"NSURLErrorDomain""#,
                      #""error_code":-1001,"error_domain":"NSURLErrorDomain""#] {
            precondition(failed(parse("{\"dl_throughput\":8000000,\(error)}")), "error field ignored")
        }
        for broken in ["", "{", "[]", "not json", #"{"dl_throughput":80"#, "{}", #"{"base_rtt":20}"#] {
            precondition(failed(parse(broken)), "accepted \(broken)")
        }
        precondition(failed(parse(fixture, status: 1)), "non-zero exit accepted")
    }

    static func good(_ name: String, _ result: SpeedResult) -> Bool? {
        SpeedUse.list(for: result).first { $0.name == name }?.good
    }

    static func uses() {
        let edges: [(String, Double, WritableKeyPath<SpeedResult, Double?>)] = [
            ("HD streaming", 5, \.download), ("4K streaming", 15, \.download),
            ("Large downloads", 100, \.download), ("Cloud backup", 20, \.upload),
            ("Video calls", 3, \.download), ("Video calls", 3.8, \.upload),
        ]
        for (name, edge, key) in edges {
            var result = SpeedResult(download: 500, upload: 500)
            result[keyPath: key] = edge
            precondition(good(name, result) == true, "\(name) at threshold")
            result[keyPath: key] = edge - 0.01
            precondition(good(name, result) == false, "\(name) below threshold")
        }
        precondition(good("Online gaming", SpeedResult(idleLatency: 79.99)) == true)
        precondition(good("Online gaming", SpeedResult(idleLatency: 80)) == false)
        precondition(good("Online gaming", SpeedResult(responsiveness: 751)) == true)
        precondition(good("Online gaming", SpeedResult(responsiveness: 750)) == false)
        precondition(good("Online gaming", SpeedResult(responsiveness: 100, idleLatency: 20)) == true, "idle latency comes first")

        precondition(SpeedUse.list(for: SpeedResult(download: 500, upload: 500, idleLatency: 10)).map(\.name)
            == ["Video calls", "HD streaming", "4K streaming", "Large downloads", "Online gaming", "Cloud backup"])
        precondition(SpeedUse.list(for: SpeedResult(download: 500)).map(\.name)
            == ["HD streaming", "4K streaming", "Large downloads"], "missing values must drop entries")
        precondition(SpeedUse.list(for: SpeedResult(upload: 500)).map(\.name) == ["Cloud backup"])
        precondition(SpeedUse.list(for: SpeedResult()).isEmpty)
    }

    static func shell(_ script: String, _ argument: String = "") -> CommandInvocation {
        CommandInvocation(tool: "/bin/sh", arguments: ["-c", script, "sh", argument])
    }

    @MainActor static func model() async throws {
        precondition(SpeedTest.invocation == CommandInvocation(tool: "/usr/bin/networkQuality", arguments: ["-c", "-M", "30"]))
        precondition(SpeedTest.notice.contains("Apple") && SpeedTest.notice.contains("data"))
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }

        // Every start appends its process id, then becomes the sleep itself.
        let pids = folder.appendingPathComponent("pids")
        func started() -> [pid_t] {
            ((try? String(contentsOf: pids, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }
        }
        let test = SpeedTest(command: shell(#"echo $$ >> "$1"; exec /bin/sleep 30"#, pids.path))
        precondition(test.phase == .idle && test.task == nil, "started without being asked")
        test.stop()
        precondition(test.phase == .idle)

        test.start()
        let first = test.task
        test.start()
        precondition(test.phase == .running && test.task == first, "second start replaced the run")
        for _ in 0..<500 where started().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        precondition(started().count == 1, "double start ran twice")
        let child = started()[0]
        precondition(kill(child, 0) == 0, "child not running")

        let clock = ContinuousClock()
        let began = clock.now
        test.stop()
        precondition(test.phase == .stopped)
        await first?.value
        precondition(clock.now - began < .seconds(3), "stop was slow")
        precondition(kill(child, 0) == -1 && errno == ESRCH, "child still there")
        precondition(test.phase == .stopped, "late result replaced stopped")

        // Restart right after stop: the old run must not overwrite the new one.
        test.start()
        let second = test.task
        test.stop()
        test.start()
        await second?.value
        precondition(test.phase == .running, "old run changed the new one")
        test.stop()
        await test.task?.value

        let done = SpeedTest(command: shell(#"printf %s "$1""#, fixture))
        done.start()
        await done.task?.value
        guard case .finished(let result, let time) = done.phase else { preconditionFailure("not finished") }
        precondition(result.download == 250 && result.upload == 40 && abs(time.timeIntervalSinceNow) < 10)
        done.stop()
        precondition(done.phase == .finished(result, time), "stop dropped the result")

        for (command, timeout) in [(shell(#"echo '{"error_code":-1009}'"#), Duration.seconds(10)),
                                   (shell("exec /bin/sleep 30"), .milliseconds(200)),
                                   (CommandInvocation(tool: "/nonexistent/tool", arguments: []), .seconds(10))] {
            let failing = SpeedTest(command: command, timeout: timeout)
            failing.start()
            await failing.task?.value
            guard case .failed(let sentence) = failing.phase, sentence.hasSuffix(".") else {
                preconditionFailure("failure not reported")
            }
        }
    }
}
