// sources: BrowserCare.swift BrowserCareLink.swift TopApps.swift
import Foundation
import Darwin

#if !HEALTH_TEST
#error("Build with -D HEALTH_TEST, so no shared instance can reach a real Chrome or the real socket folder")
#endif

// Synthetic only: temporary folders, a test build of the real host, and pipes that pretend to be Chrome.
// Run from the repository root; the test compiles the host itself.

func expect(_ condition: Bool, _ what: String = "", line: UInt = #line) {
    if !condition { fatalError("line \(line): \(what)") }
}

func eventually(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
    let end = Date().addingTimeInterval(4)
    while !condition() {
        if Date() > end { fatalError("line \(line): never \(what)") }
        usleep(5000)
    }
}

func fails<T>(_ expected: some Error & Equatable, line: UInt = #line, _ body: () throws -> T) {
    do { _ = try body(); fatalError("line \(line): did not fail") }
    catch { expect(String(reflecting: error) == String(reflecting: expected), "\(error)", line: line) }
}

func rejects<T>(_ expected: BrowserCareError, line: UInt = #line, _ body: () async throws -> T) async {
    do { _ = try await body(); fatalError("line \(line): did not fail") }
    catch { expect(error as? BrowserCareError == expected, "\(error)", line: line) }
}

@discardableResult func run(_ tool: String, _ arguments: [String]) -> (status: Int32, text: String) {
    let process = Process()
    let out = Pipe()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardOutput = out
    process.standardError = out
    try! process.run()
    let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return (process.terminationStatus, text)
}

/// The real host process with pipes where Chrome would be.
final class Chrome {
    let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private var framer = BrowserCareFramer()
    private var outputOpen = true
    nonisolated(unsafe) static var all: [Process] = []

    init(_ host: URL, _ folder: URL, trust: Bool = true, origin: String = BrowserCareLink.origin) {
        process.executableURL = host
        process.arguments = [origin]
        process.environment = ["ATLAS_CARE_FOLDER": folder.path, "ATLAS_CARE_TRUST": trust ? "1" : "0"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try! process.run()
        Self.all.append(process)
    }

    func write(_ data: Data) { _ = BrowserCareSocket.writeAll(input.fileHandleForWriting.fileDescriptor, data) }
    func send(_ json: String) { write(BrowserCareFramer.frame(Data(json.utf8))) }
    func hello(_ protocolVersion: Int = 1) { send(#"{"type":"hello","protocol":\#(protocolVersion),"version":"1.0.0","extra":true}"#) }

    /// The next message, nil at the end of the stream. Anything that is not a frame fails the test.
    func message(line: UInt = #line) -> Data? {
        let fd = output.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            if let data = try! framer.next() { return data }
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            expect(poll(&item, 1, 4000) == 1, "host is silent", line: line)
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { expect(!framer.hasPartial, "cut frame on stdout"); return nil }
            framer.append(chunk.prefix(count))
        }
    }

    func object(line: UInt = #line) -> [String: Any] {
        guard let data = message(line: line),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            fatalError("line \(line): no message")
        }
        return object
    }

    /// Reads one command of this type and returns its id and tabs.
    @discardableResult func command(_ type: String, line: UInt = #line) -> (id: Int, tabs: [[String: Any]]) {
        let object = object(line: line)
        expect(object["type"] as? String == type, "\(object["type"] ?? "") \(object["reason"] ?? "")", line: line)
        return (object["id"] as! Int, object["tabs"] as? [[String: Any]] ?? [])
    }

    func closed(_ reason: String, line: UInt = #line) {
        let object = object(line: line)
        expect(object["type"] as? String == "closed" && object["reason"] as? String == reason, "\(object)", line: line)
        ends(line: line)
    }

    func ends(line: UInt = #line) {
        if outputOpen { expect(message(line: line) == nil, "more output", line: line) }
        eventually("ended", line: line) { !process.isRunning }
        expect(process.terminationStatus == 0 && process.terminationReason == .exit, "status", line: line)
        expect(errors.fileHandleForReading.readDataToEndOfFile().isEmpty, "stderr", line: line)
    }

    func closeInput() { try! input.fileHandleForWriting.close() }
    func closeOutput() { try! output.fileHandleForReading.close(); outputOpen = false }
}

func tab(_ id: Int, title: String = "Example", url: String = "https://example.org/", extra: String = "") -> String {
    #"{"tab":\#(id),"window":1,"index":\#(id),"title":"\#(title)","url":"\#(url)","active":false,"pinned":false,"audible":false,"discarded":false\#(extra)}"#
}

func tabs(_ id: Int, _ list: [String], truncated: Bool = false) -> String {
    #"{"type":"tabs","id":\#(id),"tabs":[\#(list.joined(separator: ","))],"truncated":\#(truncated)}"#
}

func results(_ id: Int, _ pairs: [(Int, String)]) -> String {
    let list = pairs.map { #"{"tab":\#($0.0),"result":"\#($0.1)"}"# }.joined(separator: ",")
    return #"{"type":"results","id":\#(id),"results":[\#(list)]}"#
}

let isConnected: (BrowserCareState) -> Bool = { $0 == .connected(version: "1.0.0") }

/// Connects, says hello and answers the list the engine asks for at once.
func connect(_ engine: BrowserCareEngine, _ host: URL, _ folder: URL, line: UInt = #line) -> Chrome {
    let chrome = Chrome(host, folder)
    chrome.hello()
    let first = chrome.command("list", line: line)
    chrome.send(tabs(first.id, [tab(1)]))
    eventually("connected", line: line) { isConnected(engine.state) }
    return chrome
}

@main struct BrowserCareCheck {
    static func main() async throws {
        if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "app-mode" { return appMode() }
        alarm(60)
        signal(SIGPIPE, SIG_IGN)
        let began = Date()
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/bc-" + UUID().uuidString.prefix(8), isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        framing()
        messages()
        try folders(root)
        for browser in BrowserCareBrowser.allCases {
            let own = root.appendingPathComponent("files-" + browser.rawValue)
            try FileManager.default.createDirectory(at: own, withIntermediateDirectories: false)
            try manifest(own, browser)
            if browser == .dia { try sharedFolder(own) }
        }
        usage()
        await inert()

        let host = root.appendingPathComponent("BrowserCareHost")
        let built = run("/usr/bin/xcrun", ["swiftc", "-D", "HEALTH_TEST", "BrowserCareLink.swift", "host/main.swift", "-o", host.path])
        expect(built.status == 0, built.text)

        try await roundTrip(root, host)
        try await endings(root, host)
        try sockets(root, host)
        try peers(root, host)

        for process in Chrome.all { expect(!process.isRunning, "a host is still running") }
        var status: Int32 = 0
        expect(waitpid(-1, &status, WNOHANG) == -1 && errno == ECHILD, "child processes remain")
        let left = fm.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
            .filter { var info = stat(); return lstat($0.path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK }
        expect(left.isEmpty, "socket left behind")
        expect(Date().timeIntervalSince(began) < 20, "too slow")
        print("PASS browser care: framing, messages, folder and socket, host manifest, round trip, endings, peer check")
    }

    static func framing() {
        var framer = BrowserCareFramer()
        let two = BrowserCareFramer.frame(Data("{}".utf8)) + BrowserCareFramer.frame(Data("[1]".utf8))
        var found: [String] = []
        for byte in two {
            framer.append([byte])
            if let message = try! framer.next() { found.append(String(decoding: message, as: UTF8.self)) }
        }
        expect(found == ["{}", "[1]"] && !framer.hasPartial)
        func header(_ length: Int) -> Data { var value = UInt32(length); return withUnsafeBytes(of: &value) { Data($0) } }
        for length in [0, BrowserCareLink.maxMessage + 1, Int(UInt32.max)] {
            var bad = BrowserCareFramer()
            bad.append(header(length))
            fails(BrowserCareFrameError()) { try bad.next() }
        }
        var full = BrowserCareFramer()
        full.append(BrowserCareFramer.frame(Data(count: BrowserCareLink.maxMessage)))
        expect(try! full.next()?.count == BrowserCareLink.maxMessage)
        var cut = BrowserCareFramer()
        cut.append(header(10) + Data("abc".utf8))
        expect(try! cut.next() == nil && cut.hasPartial)
    }

    static func messages() {
        func decode(_ text: String) throws -> BrowserCareIncoming { try BrowserCareIncoming.decode(Data(text.utf8)) }
        let good = try! decode(tabs(1, [tab(7, title: #"a\u202eb\nc"#, extra: #","lastAccessed":1700000000123.5,"new":1"#),
                                        tab(8)], truncated: true))
        guard case .tabs(1, let list) = good else { fatalError("tabs") }
        expect(list.truncated && list.tabs.count == 2 && list.tabs[0].title == "a b c" && list.tabs[1].lastAccessed == nil)
        expect(abs(list.tabs[0].lastAccessed!.timeIntervalSince1970 - 1_700_000_000.1235) < 0.001)
        expect(!list.tabs[0].addressIsCut)

        let long = String(repeating: "a", count: 301)
        let bad = [
            "", "{", "[]", #"{"type":"run","id":1}"#, #"{"id":1}"#,
            #"{"type":"hello","protocol":"1","version":"1.0.0"}"#, #"{"type":"hello","protocol":1,"version":"a b"}"#,
            tabs(0, []), tabs(1, [tab(-1)]), tabs(1, [tab(1), tab(1)]), tabs(1, [tab(1, title: long)]),
            tabs(1, [tab(1, url: String(repeating: "a", count: 2001))]), tabs(1, [tab(1, extra: #","lastAccessed":-1"#)]),
            tabs(1, [tab(1, extra: #","lastAccessed":1e400"#)]), tabs(1, (0 ... 2000).map { tab($0) }),
            tabs(1, [tab(1).replacingOccurrences(of: "false", with: "0")]),
            results(1, [(1, "notKnown")]), results(1, [(1, "notSent")]), results(1, [(1, "maybe")]),
            results(1, (0 ... 500).map { ($0, "done") }), #"{"type":"error","id":1,"reason":"other"}"#
        ]
        for text in bad { fails(BrowserCareMessageError()) { try decode(text) } }
        fails(BrowserCareMessageError()) { try BrowserCareIncoming.decode(Data([0x22, 0xFF, 0x22])) }
        fails(BrowserCareMessageError()) { try BrowserCareIncoming.decode(#"{"type":"x"}"#.data(using: .utf16)!) }

        // "<" counts six bytes on Chrome's side, so these need more messages than the plain size suggests.
        let wide = (0 ..< 500).map { BrowserCareTarget(tab: $0, url: String(repeating: "<", count: 1990)) }
        let plain = (0 ..< 1200).map { BrowserCareTarget(tab: $0, url: "https://example.org/\($0)") }
        for targets in [wide, plain] {
            let batches = BrowserCareCommand.batches(targets) { .suspend(id: $0, tabs: $1) }
            expect(batches.flatMap { $0 } == targets)
            for batch in batches {
                let data = BrowserCareCommand.suspend(id: Int.max, tabs: batch).encoded()
                expect(batch.count <= 500 && BrowserCareCommand.wireSize(data) <= BrowserCareLink.maxMessage, "batch too large")
            }
        }
        expect(BrowserCareCommand.batches(wide) { .close(id: $0, tabs: $1) }.count == 7)
        expect(BrowserCareCommand.batches(plain) { .close(id: $0, tabs: $1) }.map(\.count) == [500, 500, 200])
        expect(BrowserCareCommand.wireSize(Data("<\u{2028}\u{2029}".utf8)) == 18)
    }

    static func folders(_ root: URL) throws {
        let folder = root.appendingPathComponent("made")
        try BrowserCareSocket.prepare(folder)
        try BrowserCareSocket.prepare(folder)
        var info = stat()
        expect(lstat(folder.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        for mode: mode_t in [0o755, 0o770, 0o500] {
            chmod(folder.path, mode)
            fails(BrowserCareSocketError.folder) { try BrowserCareSocket.prepare(folder) }
        }
        chmod(folder.path, 0o700)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        fails(BrowserCareSocketError.folder) { try BrowserCareSocket.prepare(link) }
        let engine = BrowserCareEngine(folder: link) { _ in true }
        fails(BrowserCareSocketError.folder) { try engine.start() }
        let deep = root.appendingPathComponent(String(repeating: "x", count: 100))
        fails(BrowserCareSocketError.pathTooLong) { try BrowserCareSocket.path(in: deep) }
    }

    static func manifest(_ root: URL, _ browser: BrowserCareBrowser) throws {
        let fm = FileManager.default
        let support = root.appendingPathComponent("support")
        let mine = "/Applications/Folder Atlas.app/" + BrowserCareLink.hostPlace
        let manifest = BrowserCareHostManifest(supportRoot: support, hostPath: mine, browser: browser)
        let chrome = support.appendingPathComponent(browser == .chrome ? "Google/Chrome" : "Dia/User Data")
        let hosts = chrome.appendingPathComponent("NativeMessagingHosts")
        let file = manifest.file!
        expect(manifest.state() == .browserMissing)
        fails(BrowserCareHostError.refused(.browserMissing)) { try manifest.install() }
        expect(!fm.fileExists(atPath: support.path), "made the browser's folder")

        try fm.createDirectory(at: chrome, withIntermediateDirectories: true)
        expect(manifest.state() == .absent)
        expect(try manifest.install() == .current)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        expect(object["name"] as? String == "local.folderatlas.browsercare" && object["path"] as? String == mine
               && object["type"] as? String == "stdio"
               && object["allowed_origins"] as? [String] == ["chrome-extension://pbobjkgleigongokagkfbicocbjcboeg/"])
        var info = stat()
        expect(lstat(file.path, &info) == 0 && info.st_mode & 0o777 == 0o644)

        let moved = BrowserCareHostManifest(supportRoot: support, hostPath: "/private/tmp/Folder Atlas.app/" + BrowserCareLink.hostPlace, browser: browser)
        expect(moved.state() == .elsewhere)
        expect(try moved.install() == .current && manifest.state() == .elsewhere)
        let other = hosts.appendingPathComponent("org.example.other.json")
        try Data("other".utf8).write(to: other)
        expect(try manifest.remove() == .absent && manifest.state() == .absent)
        expect(try Data(contentsOf: other) == Data("other".utf8))

        func untouched(_ content: String, _ state: BrowserCareHostState, line: UInt = #line) throws {
            try Data(content.utf8).write(to: file)
            expect(manifest.state() == state, "\(manifest.state())", line: line)
            fails(BrowserCareHostError.refused(state), line: line) { try manifest.install() }
            fails(BrowserCareHostError.refused(state), line: line) { try manifest.remove() }
            expect(try Data(contentsOf: file) == Data(content.utf8), "changed", line: line)
        }
        try untouched(#"{"name":"local.folderatlas.browsercare","path":"/usr/local/bin/thing","type":"stdio"}"#, .foreign)
        try untouched(#"{"name":"org.example","path":"\#(mine)"}"#, .foreign)
        try untouched("not json", .unreadable)
        try untouched("[1]", .unreadable)
        try fm.removeItem(at: file)

        let target = root.appendingPathComponent("target.json")
        try Data("keep".utf8).write(to: target)
        try fm.createSymbolicLink(at: file, withDestinationURL: target)
        expect(manifest.state() == .foreign)
        fails(BrowserCareHostError.refused(.foreign)) { try manifest.install() }
        expect(try Data(contentsOf: target) == Data("keep".utf8))
        try fm.removeItem(at: file)
        expect(try fm.contentsOfDirectory(atPath: hosts.path) == ["org.example.other.json"], "temporary file left")

        let real = root.appendingPathComponent("real-folder")
        try fm.createDirectory(at: real, withIntermediateDirectories: false)
        for linked in [hosts, chrome] {
            try fm.removeItem(at: linked)
            try fm.createSymbolicLink(at: linked, withDestinationURL: real)
            expect(manifest.state() == .unreadable)
            fails(BrowserCareHostError.refused(.unreadable)) { try manifest.install() }
        }
        expect(try fm.contentsOfDirectory(atPath: real.path).isEmpty, "wrote through a link")
    }

    /// Dia reads Chrome's folder for connection files when there is one, else its own.
    static func sharedFolder(_ root: URL) throws {
        let fm = FileManager.default
        let support = root.appendingPathComponent("shared")
        let mine = "/Applications/Folder Atlas.app/" + BrowserCareLink.hostPlace
        let dia = BrowserCareHostManifest(supportRoot: support, hostPath: mine, browser: .dia)
        let chrome = BrowserCareHostManifest(supportRoot: support, hostPath: mine, browser: .chrome)
        let chromeHosts = support.appendingPathComponent("Google/Chrome/NativeMessagingHosts")
        let diaHosts = support.appendingPathComponent("Dia/User Data/NativeMessagingHosts")
        func has(_ folder: URL) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(BrowserCareLink.hostName + ".json").path) }

        try fm.createDirectory(at: chromeHosts, withIntermediateDirectories: true)
        expect(dia.state() == .browserMissing, "Chrome's folder stands in for a missing Dia")
        fails(BrowserCareHostError.refused(.browserMissing)) { try dia.install() }
        try fm.removeItem(at: chromeHosts)
        try fm.createDirectory(at: support.appendingPathComponent("Dia/User Data"), withIntermediateDirectories: true)

        // Chrome without that folder: Dia's own, and none is made for Chrome.
        expect(try dia.install() == .current && has(diaHosts) && !fm.fileExists(atPath: chromeHosts.path))
        // The folder appears later: Dia now looks there, so the old file no longer counts.
        try fm.createDirectory(at: chromeHosts, withIntermediateDirectories: true)
        expect(dia.state() == .absent, "still trusts the folder Dia does not read")
        expect(try dia.install() == .current && has(chromeHosts) && chrome.state() == .current)
        expect(!has(diaHosts), "left the old file behind")
        expect(try dia.remove() == .absent && !has(chromeHosts) && chrome.state() == .absent)

        // An old file of someone else stays.
        let old = diaHosts.appendingPathComponent(BrowserCareLink.hostName + ".json")
        try Data("other".utf8).write(to: old)
        expect(try dia.install() == .current)
        expect(try Data(contentsOf: old) == Data("other".utf8), "touched a file that is not ours")
        // Connecting Chrome never touches Dia's folder.
        try fm.removeItem(at: old)
        try fm.copyItem(at: chrome.file!, to: old)
        expect(try chrome.install() == .current && has(diaHosts) && chrome.remove() == .absent && has(diaHosts))
    }

    static func usage() {
        func app(_ bundle: String, _ memory: UInt64, _ cpu: Double?) -> AppUsage {
            AppUsage(id: bundle, name: "x", bundlePath: bundle, pids: [], memory: memory, cpuPercent: cpu)
        }
        var reading = TopAppsReading(apps: [app("/Applications/Google Chrome.app", 100, 3), app("/Applications/Other.app", 9, 9)],
                                     someDenied: false)
        expect(BrowserCareUsage.find(.chrome, in: reading) == BrowserCareUsage(memory: 100, cpuPercent: 3))
        expect(BrowserCareUsage.find(.dia, in: reading) == nil, "another browser's total")
        reading.apps[1] = app("/Applications/Dia.app", 50, 2)
        expect(BrowserCareUsage.find(.dia, in: reading) == BrowserCareUsage(memory: 50, cpuPercent: 2))
        reading.apps[0].cpuPercent = nil
        expect(BrowserCareUsage.find(.chrome, in: reading) == BrowserCareUsage(memory: 100, cpuPercent: nil))
        reading.apps.removeFirst()
        expect(BrowserCareUsage.find(.chrome, in: reading) == nil)
    }

    static func inert() async {
        fails(BrowserCareError.unavailable) { try BrowserCareEngine.shared.start() }
        expect(BrowserCareHostManifest.real(.dia).state() == .browserMissing && BrowserCareHostManifest.real(.dia).file == nil)
        let usage = await BrowserCareUsage.measure(.chrome)
        expect(usage == nil)
    }

    static func roundTrip(_ root: URL, _ host: URL) async throws {
        let folder = root.appendingPathComponent("care")
        let engine = BrowserCareEngine(folder: folder, timeout: 2) { _ in true }
        Chrome(host, folder).closed("notOpen")
        try BrowserCareSocket.prepare(folder)
        Chrome(host, folder).closed("notOpen")
        await rejects(.notConnected) { try await engine.list() }

        var states = engine.states().makeAsyncIterator()
        try engine.start()
        try engine.start()
        let stopped = await states.next(), listening = await states.next()
        expect(stopped == .stopped && listening == .listening)
        Chrome(host, folder, origin: "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/").closed("refused")
        expect(engine.state == .listening)

        let chrome = Chrome(host, folder)
        chrome.hello()
        let first = chrome.command("list")
        eventually("connected") { isConnected(engine.state) }
        // Asked before the answer is there: the same request serves it.
        let joined = Task { try await engine.list() }
        usleep(50_000)
        chrome.send(tabs(first.id, [tab(1, title: "First")]))
        var list = try await joined.value
        expect(list.tabs.map(\.title) == ["First"])

        let second = Chrome(host, folder)
        second.closed("ended")
        expect(isConnected(engine.state))

        let fresh = Task { try await engine.list() }
        let asked = chrome.command("list")
        chrome.send(tabs(asked.id + 40, [tab(1, title: "Foreign")]))
        chrome.send(tabs(asked.id, [tab(1, title: "Second"), tab(2), tab(3)]))
        list = try await fresh.value
        expect(list.tabs.first?.title == "Second")

        let targets = list.tabs.map(\.target)
        let closing = Task { try await engine.close(targets + targets) }
        let close = chrome.command("close")
        expect(close.tabs.map { $0["tab"] as! Int } == [1, 2, 3] && close.tabs[0]["url"] as? String == "https://example.org/")
        await rejects(.busy) { try await engine.suspend(targets) }
        await rejects(.busy) { try await engine.list() }
        chrome.send(results(close.id, [(1, "done"), (2, "changed"), (9, "done")]))
        chrome.send(tabs(chrome.command("list").id, [tab(3)]))
        var action = try await closing.value
        expect(action.results.map(\.outcome) == [.done, .changed, .notKnown] && action.list?.tabs.map(\.tab) == [3])

        let many = (0 ..< 1200).map { BrowserCareTarget(tab: $0, url: "https://example.org/\($0)") }
        let suspending = Task { try await engine.suspend(many) }
        for count in [500, 500, 200] {
            let batch = chrome.command("suspend")
            expect(batch.tabs.count == count)
            chrome.send(results(batch.id, batch.tabs.map { ($0["tab"] as! Int, "done") }))
        }
        chrome.send(tabs(chrome.command("list").id, []))
        action = try await suspending.value
        expect(action.results.count == 1200 && action.results.allSatisfy { $0.outcome == .done } && action.list?.tabs == [])
        await rejects(.tooMany) { try await engine.close((0 ... 2000).map { BrowserCareTarget(tab: $0, url: "") }) }

        // Refused before doing anything, then a general failure after it may have acted.
        let refused = Task { try await engine.close(targets) }
        chrome.send(#"{"type":"error","id":\#(chrome.command("close").id),"reason":"badRequest"}"#)
        await rejects(.extensionFailed(.badRequest)) { try await refused.value }
        let failed = Task { try await engine.close(targets) }
        chrome.send(#"{"type":"error","id":\#(chrome.command("close").id),"reason":"failed"}"#)
        chrome.send(tabs(chrome.command("list").id, []))
        action = try await failed.value
        expect(action.results.allSatisfy { $0.outcome == .notKnown })

        // No answer in time, then the answer arrives late.
        let slow = Task { try await engine.list() }
        let late = chrome.command("list")
        await rejects(.timedOut) { try await slow.value }
        chrome.send(tabs(late.id, [tab(1, title: "Late")]))
        let next = Task { try await engine.list() }
        let after = chrome.command("list")
        chrome.send(tabs(after.id, [tab(1, title: "After")]))
        list = try await next.value
        expect(list.tabs.map(\.title) == ["After"] && after.id != late.id)

        // Chrome goes away in the middle of a long suspend.
        let lost = Task { try await engine.suspend(many) }
        let batch = chrome.command("suspend")
        chrome.send(results(batch.id, batch.tabs.map { ($0["tab"] as! Int, "done") }))
        chrome.command("suspend")
        chrome.closeInput()
        chrome.closed("ended")
        action = try await lost.value
        expect(action.list == nil && action.results.map(\.outcome) == Array(repeating: .done, count: 500)
               + Array(repeating: .notKnown, count: 500) + Array(repeating: .notSent, count: 200), "lost connection")
        eventually("listening again") { engine.state == .listening }
        engine.stop()
    }

    static func endings(_ root: URL, _ host: URL) async throws {
        let folder = root.appendingPathComponent("care")
        let socket = folder.appendingPathComponent("s")
        let engine = BrowserCareEngine(folder: folder, timeout: 2) { _ in true }
        try engine.start()

        // The page closes while a close is waiting.
        var chrome = connect(engine, host, folder)
        let pending = Task {
            while true {
                do { return try await engine.close([BrowserCareTarget(tab: 1, url: "u")]) }
                // Connected comes before the first list has been read; until then the engine is busy.
                catch BrowserCareError.busy { try await Task.sleep(for: .milliseconds(5)) }
            }
        }
        // The first list is still cached: close drops it and sends at once.
        chrome.command("close")
        engine.stop()
        chrome.closed("ended")
        let action = try await pending.value
        expect(action.results.map(\.outcome) == [.notKnown] && action.list == nil)
        expect(engine.state == .stopped && !FileManager.default.fileExists(atPath: socket.path))
        await rejects(.notConnected) { try await engine.list() }
        Chrome(host, folder).closed("notOpen")

        try engine.start()
        // Anything outside the contract ends the connection.
        for bad in [#"{"type":"run"}"#, "{", #"{"type":"tabs","id":1}"#] {
            chrome = connect(engine, host, folder)
            chrome.send(bad)
            chrome.closed("ended")
            eventually("listening") { engine.state == .listening }
        }
        chrome = Chrome(host, folder)
        chrome.send(tabs(1, []))
        chrome.closed("ended")
        chrome = Chrome(host, folder)
        chrome.hello(2)
        chrome.closed("ended")
        expect(engine.state == .otherVersion)

        // Broken framing from Chrome, and a message cut by the end.
        var tooLarge = UInt32(BrowserCareLink.maxMessage + 1)
        for header in [withUnsafeBytes(of: &tooLarge) { Data($0) }, Data(count: 4)] {
            chrome = connect(engine, host, folder)
            chrome.write(header)
            chrome.closed("ended")
        }
        chrome = connect(engine, host, folder)
        chrome.write(BrowserCareFramer.frame(Data("{}".utf8)).dropLast())
        chrome.closeInput()
        chrome.closed("ended")
        eventually("listening") { engine.state == .listening }

        // Chrome stops reading: the next write must not kill the host.
        chrome = connect(engine, host, folder)
        _ = try await engine.list()
        chrome.closeOutput()
        let unread = Task { try await engine.list() }
        chrome.ends()
        await rejects(.connectionLost) { try await unread.value }

        // Chrome kills it.
        chrome = connect(engine, host, folder)
        chrome.process.terminate()
        eventually("killed") { !chrome.process.isRunning }
        eventually("listening") { engine.state == .listening }
        engine.stop()

        let strict = BrowserCareEngine(folder: folder) { _ in false }
        try strict.start()
        chrome = Chrome(host, folder)
        chrome.hello()
        chrome.closed("ended")
        eventually("refused") { strict.state == .refused }
        strict.stop()
    }

    static func sockets(_ root: URL, _ host: URL) throws {
        let folder = root.appendingPathComponent("sockets")
        try BrowserCareSocket.prepare(folder)
        let path = try BrowserCareSocket.path(in: folder)
        let engine = BrowserCareEngine(folder: folder) { _ in true }

        // Left behind by a crash: bound, then closed without removing the file.
        let stale = try BrowserCareSocket.listen(path)
        close(stale)
        try engine.start()
        let other = BrowserCareEngine(folder: folder) { _ in true }
        fails(BrowserCareSocketError.inUse) { try other.start() }
        other.stop()
        let chrome = connect(engine, host, folder)
        engine.stop()
        chrome.closed("ended")

        try Data("keep".utf8).write(to: URL(fileURLWithPath: path))
        fails(BrowserCareSocketError.occupied) { try engine.start() }
        engine.stop()
        expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("keep".utf8))
        unlink(path)
    }

    // MARK: The real check, on ad hoc signed programs in a made up bundle

    static func peers(_ root: URL, _ host: URL) throws {
        let fm = FileManager.default
        let bundle = root.appendingPathComponent("Fake.app")
        let app = bundle.appendingPathComponent(BrowserCareLink.appPlace)
        let helper = bundle.appendingPathComponent(BrowserCareLink.hostPlace)
        for folder in [app, helper] {
            try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data("""
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
        <key>CFBundleExecutable</key><string>FolderAtlas</string>
        <key>CFBundleIdentifier</key><string>local.folderatlas.test</string>
        </dict></plist>
        """.utf8).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let me = URL(fileURLWithPath: Bundle.main.executablePath!)
        try fm.copyItem(at: me, to: app)
        try fm.copyItem(at: host, to: helper)
        func sign(_ url: URL, _ identifier: String? = nil) {
            let done = run("/usr/bin/codesign", ["--force", "--sign", "-"] + (identifier.map { ["--identifier", $0] } ?? []) + [url.path])
            expect(done.status == 0, "signing")
        }
        sign(helper, "local.folderatlas.browsercare")
        sign(bundle)
        let outside = root.appendingPathComponent("copy")
        try fm.copyItem(at: helper, to: outside)
        let changed = root.appendingPathComponent("changed")
        try fm.copyItem(at: helper, to: changed)
        sign(changed, "org.example.changed")

        let folder = root.appendingPathComponent("peers")
        try BrowserCareSocket.prepare(folder)
        let path = try BrowserCareSocket.path(in: folder)
        let listener = try BrowserCareSocket.listen(path)
        defer { close(listener); unlink(path) }
        func accepted(_ program: URL, as expected: URL, before: () -> Void = {}) -> Bool {
            let chrome = Chrome(program, folder)
            var item = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            expect(poll(&item, 1, 4000) == 1, "host never connected")
            let fd = accept(listener, nil, nil)
            before()
            let result = BrowserCarePeer.check(fd, executable: expected)
            close(fd)
            chrome.closed("ended")
            return result
        }
        expect(accepted(helper, as: helper), "matching host refused")
        expect(!accepted(helper, as: app), "another program's requirement accepted")
        expect(!accepted(outside, as: helper), "same program from another place accepted")
        expect(!accepted(changed, as: helper), "differently signed host accepted")
        expect(!accepted(helper, as: root.appendingPathComponent("missing")), "nothing to compare with accepted")
        // The file at the expected place is exchanged while the old program runs.
        let kept = root.appendingPathComponent("kept")
        try fm.copyItem(at: helper, to: kept)
        let exchanged = accepted(helper, as: helper) {
            expect(rename(changed.path, helper.path) == 0)
        }
        expect(!exchanged, "exchanged file accepted")
        expect(rename(kept.path, helper.path) == 0)

        // Both directions at once: a copy of this test is the app and runs the engine with the real check.
        func pretend(_ program: URL, _ hostProgram: URL, trust: Bool) -> String {
            let done = run(program.path, ["app-mode", root.appendingPathComponent("peers-app").path, bundle.path,
                                          hostProgram.path, trust ? "1" : "0"])
            expect(done.status == 0, done.text)
            return done.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var answer = pretend(app, helper, trust: false)
        expect(answer == "connected", answer)
        // The app refuses a host from elsewhere, even one that would talk to anybody.
        answer = pretend(app, outside, trust: true)
        expect(answer == "ended refused", answer)
        // The host refuses an app from elsewhere.
        let stranger = root.appendingPathComponent("stranger")
        try fm.copyItem(at: app, to: stranger)
        sign(stranger, "org.example.stranger")
        answer = pretend(stranger, helper, trust: false)
        expect(answer.hasPrefix("refused "), answer)
    }

    static func appMode() {
        alarm(20)
        signal(SIGPIPE, SIG_IGN)
        let arguments = CommandLine.arguments
        let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let expected = URL(fileURLWithPath: arguments[3]).appendingPathComponent(BrowserCareLink.hostPlace)
        let engine = BrowserCareEngine(folder: folder) { BrowserCarePeer.check($0, executable: expected) }
        try! engine.start()
        let chrome = Chrome(URL(fileURLWithPath: arguments[4]), folder, trust: arguments[5] == "1")
        chrome.hello()
        let object = chrome.object()
        if object["type"] as? String == "list" {
            eventually("connected") { isConnected(engine.state) }
            print("connected")
            engine.stop()
            chrome.closed("ended")
        } else {
            chrome.ends()
            print(object["reason"] as? String ?? "?", engine.state)
            engine.stop()
        }
    }
}
