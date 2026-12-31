import Foundation
import Darwin

// The app side of Browser Care: listens while the page is on screen, keeps one checked connection,
// matches answers to requests, and installs or removes the browser's host manifest on request.

enum BrowserCareState: Equatable, Sendable {
    case stopped
    case listening
    /// The extension's version.
    case connected(version: String)
    /// Something connected that is not this app's host. Still listening.
    case refused
    /// The extension speaks another protocol version. Still listening.
    case otherVersion
}

enum BrowserCareError: Error, Equatable, Sendable {
    /// This build or this Mac cannot listen.
    case unavailable
    case notConnected
    /// Another request is still waiting.
    case busy
    case tooMany
    case timedOut
    case connectionLost
    case extensionFailed(BrowserCareExtensionError)
}

/// What a close or suspend did, and the tabs afterwards.
struct BrowserCareAction: Equatable, Sendable {
    /// One per tab, in the order given.
    var results: [BrowserCareResult]
    /// Read again afterwards, because suspending can change tab ids. Nil when it could not be read:
    /// the earlier list must then be dropped, not shown as current.
    var list: BrowserCareTabList?
}

/// All state lives on `queue`; sends go through `writer`, so a full socket never stops reading.
final class BrowserCareEngine: @unchecked Sendable {
    typealias PeerCheck = @Sendable (Int32) -> Bool

    static let shared: BrowserCareEngine = {
#if HEALTH_TEST
        return BrowserCareEngine(folder: nil) { _ in false }
#else
        let host = Bundle.main.bundleURL.appendingPathComponent(BrowserCareLink.hostPlace)
        return BrowserCareEngine(folder: BrowserCareLink.defaultFolder) { BrowserCarePeer.check($0, executable: host) }
#endif
    }()

    private final class Connection: @unchecked Sendable {
        let fd: Int32
        var framer = BrowserCareFramer()
        var version: String?
        var source: DispatchSourceRead?
        init(_ fd: Int32) { self.fd = fd }
        /// Closed only once no read source and no pending send holds it, so the number is never reused early.
        deinit { Darwin.close(fd) }
    }

    private enum Reply: Sendable {
        case answer(BrowserCareIncoming)
        case lost(BrowserCareError)
    }

    private struct Pending {
        let id: Int
        let timer: DispatchSourceTimer
        let finish: (Reply) -> Void
    }

    private typealias ListWaiter = CheckedContinuation<BrowserCareTabList, Error>

    private let folder: URL?
    private let accepts: PeerCheck
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "local.folderatlas.browser-care")
    private let writer = DispatchQueue(label: "local.folderatlas.browser-care.send")
    private var listener: DispatchSourceRead?
    private var socketPath: String?
    private var socketNode: ino_t?
    private var connection: Connection?
    private var pending: Pending?
    private var listing = false
    private var listWaiters: [ListWaiter] = []
    /// The list asked for right after hello, kept until the page takes it.
    private var firstList: BrowserCareTabList?
    private var acting = false
    private var lastID = 0
    private var current = BrowserCareState.stopped
    private var watcher: AsyncStream<BrowserCareState>.Continuation?

    init(folder: URL?, timeout: TimeInterval = 15, accepts: @escaping PeerCheck) {
        self.folder = folder
        self.timeout = timeout
        self.accepts = accepts
    }

    var state: BrowserCareState { queue.sync { current } }

    /// The present state, then every change. One watcher: a new call ends the earlier stream.
    func states() -> AsyncStream<BrowserCareState> {
        let (stream, continuation) = AsyncStream.makeStream(of: BrowserCareState.self, bufferingPolicy: .bufferingNewest(8))
        queue.sync {
            watcher?.finish()
            watcher = continuation
            continuation.yield(current)
        }
        return stream
    }

    private func set(_ state: BrowserCareState) {
        guard state != current else { return }
        current = state
        watcher?.yield(state)
    }

    // MARK: Listening

    /// Call when the page appears. Does nothing when already listening.
    func start() throws {
        try queue.sync {
            guard listener == nil else { return }
            guard let folder else { throw BrowserCareError.unavailable }
            try BrowserCareSocket.prepare(folder)
            let path = try BrowserCareSocket.path(in: folder)
            let fd = try BrowserCareSocket.listen(path)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            var info = stat()
            socketNode = lstat(path, &info) == 0 ? info.st_ino : nil
            socketPath = path
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.accept(fd) }
            source.setCancelHandler { Darwin.close(fd) }
            listener = source
            source.resume()
            set(.listening)
        }
    }

    /// Call when the page disappears or the app quits: closes everything, removes the socket, keeps no data.
    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            var info = stat()
            // Only the file this engine made.
            if let socketPath, lstat(socketPath, &info) == 0, info.st_ino == socketNode { unlink(socketPath) }
            socketPath = nil
            socketNode = nil
            drop()
            set(.stopped)
        }
    }

    private func accept(_ listening: Int32) {
        let fd = Darwin.accept(listening, nil, nil)
        guard fd >= 0 else { return }
        BrowserCareSocket.configure(fd)
        // The listener is non blocking and the accepted socket inherits that.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        guard connection == nil else { Darwin.close(fd); return }
        guard accepts(fd) else {
            Darwin.close(fd)
            set(.refused)
            return
        }
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let new = Connection(fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self, weak new] in
            if let self, let new { self.receive(new) }
        }
        source.setCancelHandler { withExtendedLifetime(new) {} }
        new.source = source
        connection = new
        set(.listening)
        source.resume()
    }

    private func receive(_ from: Connection) {
        guard from === connection else { return }
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let count = recv(from.fd, &chunk, chunk.count, MSG_DONTWAIT)
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else { return lose() }
        from.framer.append(chunk.prefix(count))
        do {
            while from === connection, let data = try from.framer.next() {
                handle(try BrowserCareIncoming.decode(data), from: from)
            }
        } catch {
            lose()
        }
    }

    private func handle(_ message: BrowserCareIncoming, from: Connection) {
        switch message {
        case .hello(let protocolVersion, let version):
            guard from.version == nil else { return }
            guard protocolVersion == BrowserCareLink.protocolVersion else {
                drop()
                set(.otherVersion)
                return
            }
            from.version = version
            // The extension shows "connected" on the first command, so ask at once.
            requestList(on: from)
            set(.connected(version: version))
        case .tabs(let id, _), .results(let id, _), .error(let id, _):
            // hello comes first. A late or foreign id is ignored.
            guard from.version != nil else { return lose() }
            if pending?.id == id { finish(.answer(message)) }
        }
    }

    /// Ends the connection and forgets everything received from it.
    private func drop() {
        if let connection {
            shutdown(connection.fd, SHUT_RDWR)
            connection.source?.cancel()
            connection.source = nil
        }
        connection = nil
        firstList = nil
        finish(.lost(.connectionLost))
    }

    private func lose() {
        drop()
        if listener != nil { set(.listening) }
    }

    // MARK: Requests

    /// On `queue`. Sends one command; `finish` runs on `queue` exactly once.
    private func send(_ command: (Int) -> BrowserCareCommand, on connection: Connection, finish: @escaping (Reply) -> Void) {
        lastID += 1
        let id = lastID
        let data = command(id).encoded()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeout, leeway: .milliseconds(Int(timeout * 100)))
        timer.setEventHandler { [weak self] in
            if self?.pending?.id == id { self?.finish(.lost(.timedOut)) }
        }
        pending = Pending(id: id, timer: timer, finish: finish)
        timer.resume()
        writer.async {
            if !BrowserCareSocket.writeAll(connection.fd, BrowserCareFramer.frame(data)) {
                self.queue.async { if connection === self.connection { self.lose() } }
            }
        }
    }

    private func finish(_ reply: Reply) {
        guard let waiting = pending else { return }
        pending = nil
        waiting.timer.cancel()
        waiting.finish(reply)
    }

    private func requestList(on connection: Connection) {
        listing = true
        send({ .list(id: $0) }, on: connection) { [unowned self] reply in
            listing = false
            let waiters = listWaiters
            listWaiters = []
            let outcome: Result<BrowserCareTabList, Error> = switch reply {
            case .answer(.tabs(_, let list)): .success(list)
            case .answer(.error(_, let reason)): .failure(BrowserCareError.extensionFailed(reason))
            case .answer: .failure(BrowserCareError.connectionLost)
            case .lost(let error): .failure(error)
            }
            if waiters.isEmpty, case .success(let list) = outcome, connection === self.connection { firstList = list }
            for waiter in waiters { waiter.resume(with: outcome) }
        }
    }

    /// The open tabs. The first call after connecting gets the list the engine already asked for.
    func list() async throws -> BrowserCareTabList {
        try await withCheckedThrowingContinuation { (waiter: ListWaiter) in
            queue.async {
                guard let connection = self.connection, connection.version != nil else {
                    return waiter.resume(throwing: BrowserCareError.notConnected)
                }
                if let first = self.firstList {
                    self.firstList = nil
                    return waiter.resume(returning: first)
                }
                if self.listing { return self.listWaiters.append(waiter) }
                guard self.pending == nil, !self.acting else { return waiter.resume(throwing: BrowserCareError.busy) }
                self.listWaiters.append(waiter)
                self.requestList(on: connection)
            }
        }
    }

    /// Without an answer a tab is `.notKnown`, never done. Large selections go in several messages.
    func close(_ tabs: [BrowserCareTarget]) async throws -> BrowserCareAction {
        try await act(tabs) { .close(id: $0, tabs: $1) }
    }

    func suspend(_ tabs: [BrowserCareTarget]) async throws -> BrowserCareAction {
        try await act(tabs) { .suspend(id: $0, tabs: $1) }
    }

    private func act(_ tabs: [BrowserCareTarget],
                     _ command: @escaping @Sendable (Int, [BrowserCareTarget]) -> BrowserCareCommand) async throws -> BrowserCareAction {
        var seen = Set<Int>()
        let targets = tabs.filter { seen.insert($0.tab).inserted }
        guard !targets.isEmpty else { return BrowserCareAction(results: [], list: nil) }
        guard targets.count <= BrowserCareLink.maxTabs else { throw BrowserCareError.tooMany }
        let connection: Connection = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard let connection = self.connection, connection.version != nil else {
                    return continuation.resume(throwing: BrowserCareError.notConnected)
                }
                guard self.pending == nil, !self.acting else { return continuation.resume(throwing: BrowserCareError.busy) }
                self.acting = true
                self.firstList = nil
                continuation.resume(returning: connection)
            }
        }
        var outcomes: [Int: BrowserCareOutcome] = [:]
        var refusal: BrowserCareExtensionError?
        for (number, batch) in BrowserCareCommand.batches(targets, command).enumerated() {
            let reply: Reply = await withCheckedContinuation { continuation in
                queue.async {
                    guard connection === self.connection else { return continuation.resume(returning: .lost(.notConnected)) }
                    self.send({ command($0, batch) }, on: connection) { continuation.resume(returning: $0) }
                }
            }
            if case .lost(.notConnected) = reply { break }
            // The extension refused before doing anything with this message.
            if case .answer(.error(_, let reason)) = reply, reason != .failed {
                if number == 0 { refusal = reason }
                break
            }
            for target in batch { outcomes[target.tab] = .notKnown }
            guard case .answer(.results(_, let results)) = reply else { break }
            var answered: [Int: BrowserCareOutcome] = [:]
            for result in results {
                // Two different answers for one tab say nothing.
                answered[result.tab] = answered[result.tab].map { $0 == result.outcome ? $0 : .notKnown } ?? result.outcome
            }
            for target in batch { outcomes[target.tab] = answered[target.tab] ?? .notKnown }
        }
        queue.sync { acting = false }
        if let refusal { throw BrowserCareError.extensionFailed(refusal) }
        return BrowserCareAction(results: targets.map { BrowserCareResult(tab: $0.tab, outcome: outcomes[$0.tab] ?? .notSent) },
                                 list: try? await list())
    }
}

// MARK: Browser

/// The browsers this was made for. All use the same extension; only their folders and names differ.
enum BrowserCareBrowser: String, CaseIterable, Sendable, Identifiable {
    case chrome, dia
    var id: String { rawValue }
    var name: String { self == .chrome ? "Chrome" : "Dia" }
    var appFile: String { self == .chrome ? "Google Chrome.app" : "Dia.app" }
    /// The browser's user data folder in Application Support. Dia keeps it one level deeper.
    var dataFolder: String { self == .chrome ? "Google/Chrome" : "Dia/User Data" }
}

// MARK: Host manifest

enum BrowserCareHostState: Equatable, Sendable {
    /// The browser's own folder is not there.
    case browserMissing
    case absent
    /// Ours and pointing at this app.
    case current
    /// Ours but pointing elsewhere or outdated: offer Repair.
    case elsewhere
    /// Someone else's file or a link: never touched.
    case foreign
    /// Cannot be read or understood: never overwritten.
    case unreadable
}

enum BrowserCareHostError: Error, Equatable, Sendable {
    case unavailable
    /// The state that forbids the change.
    case refused(BrowserCareHostState)
    case failed
}

struct BrowserCareHostManifest: Sendable {
    /// `~/Library/Application Support`, or a temporary folder in tests.
    let supportRoot: URL?
    let hostPath: String
    var browser = BrowserCareBrowser.chrome

    static func real(_ browser: BrowserCareBrowser) -> BrowserCareHostManifest {
        let host = Bundle.main.bundleURL.appendingPathComponent(BrowserCareLink.hostPlace).path
#if HEALTH_TEST
        return BrowserCareHostManifest(supportRoot: nil, hostPath: host, browser: browser)
#else
        return BrowserCareHostManifest(
            supportRoot: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
            hostPath: host, browser: browser)
#endif
    }

    private var data: URL? { supportRoot?.appendingPathComponent(browser.dataFolder, isDirectory: true) }
    private var own: URL? { data?.appendingPathComponent("NativeMessagingHosts", isDirectory: true) }
    /// Where the browser looks for connection files. Dia 1.63 reads Chrome's folder when there is one,
    /// else its own.
    private var folder: URL? {
        guard browser == .dia, let shared = supportRoot?.appendingPathComponent(BrowserCareBrowser.chrome.dataFolder, isDirectory: true)
            .appendingPathComponent("NativeMessagingHosts", isDirectory: true), kind(shared.path) != nil else { return own }
        return shared
    }
    var file: URL? { folder?.appendingPathComponent(BrowserCareLink.hostName + ".json") }

    private func kind(_ path: String) -> mode_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    func state() -> BrowserCareHostState {
        guard let data, let folder, let dataKind = kind(data.path) else { return .browserMissing }
        guard dataKind == S_IFDIR else { return .unreadable }
        return state(in: folder)
    }

    private func state(in folder: URL) -> BrowserCareHostState {
        let file = folder.appendingPathComponent(BrowserCareLink.hostName + ".json")
        if let folderKind = kind(folder.path), folderKind != S_IFDIR { return .unreadable }
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return errno == ENOENT ? .absent : .unreadable }
        if info.st_mode & S_IFMT == S_IFLNK { return .foreign }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= 65_536 else { return .unreadable }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return .unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try? handle.read(upToCount: 65_537), data.count <= 65_536,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .unreadable }
        // Ours: our name, and a path to a Folder Atlas host.
        guard object["name"] as? String == BrowserCareLink.hostName, let path = object["path"] as? String,
              path.hasPrefix("/"), path.hasSuffix(".app/" + BrowserCareLink.hostPlace) else { return .foreign }
        let current = path == hostPath && object["type"] as? String == "stdio"
            && object["allowed_origins"] as? [String] == [BrowserCareLink.origin]
        return current ? .current : .elsewhere
    }

    /// Writes or repairs the manifest, only when the file is absent or ours. Returns the state read back.
    @discardableResult func install() throws -> BrowserCareHostState {
        guard let folder, let file else { throw BrowserCareHostError.unavailable }
        let before = state()
        guard before == .absent || before == .elsewhere || before == .current else { throw BrowserCareHostError.refused(before) }
        if mkdir(folder.path, 0o755) != 0, errno != EEXIST { throw BrowserCareHostError.failed }
        let object: [String: Any] = [
            "name": BrowserCareLink.hostName, "description": "Folder Atlas Browser Care", "path": hostPath,
            "type": "stdio", "allowed_origins": [BrowserCareLink.origin]
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let temporary = folder.appendingPathComponent(".\(BrowserCareLink.hostName).\(UUID().uuidString)").path
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw BrowserCareHostError.failed }
        defer { unlink(temporary) }
        let written = fchmod(fd, 0o644) == 0 && BrowserCareSocket.writeAll(fd, data) && fsync(fd) == 0
        guard close(fd) == 0, written else { throw BrowserCareHostError.failed }
        // Looked at again right before the swap; a file that appeared since is not replaced.
        let now = state()
        switch now {
        case .absent: guard renamex_np(temporary, file.path, UInt32(RENAME_EXCL)) == 0 else { throw BrowserCareHostError.failed }
        case .current, .elsewhere: guard rename(temporary, file.path) == 0 else { throw BrowserCareHostError.failed }
        default: throw BrowserCareHostError.refused(now)
        }
        guard state() == .current else { throw BrowserCareHostError.failed }
        clearOld()
        return .current
    }

    /// Our file in Dia's own folder, from before Dia began to read Chrome's. Of no use there, so nothing is reported.
    private func clearOld() {
        guard let own, let folder, own.path != folder.path, kind(own.path) == S_IFDIR else { return }
        let old = state(in: own)
        if old == .current || old == .elsewhere { unlink(own.appendingPathComponent(BrowserCareLink.hostName + ".json").path) }
    }

    /// Removes our manifest. Anything else stays.
    @discardableResult func remove() throws -> BrowserCareHostState {
        guard let file else { throw BrowserCareHostError.unavailable }
        let before = state()
        switch before {
        case .absent, .browserMissing: return before
        case .current, .elsewhere:
            guard unlink(file.path) == 0, state() == .absent else { throw BrowserCareHostError.failed }
            clearOld()
            return .absent
        case .foreign, .unreadable: throw BrowserCareHostError.refused(before)
        }
    }
}

// MARK: The browser's total

/// The whole browser together: there are no figures per tab.
struct BrowserCareUsage: Equatable, Sendable {
    var memory: UInt64
    /// Percent of one core. Nil without two samples.
    var cpuPercent: Double?

    /// Nil when the browser is not in the reading.
    static func find(_ browser: BrowserCareBrowser, in reading: TopAppsReading) -> BrowserCareUsage? {
        let found = reading.apps.filter { $0.bundlePath.map { ($0 as NSString).lastPathComponent } == browser.appFile }
        let memory = found.reduce(0) { $0 + $1.memory }
        guard memory > 0 else { return nil }
        let cpu = found.compactMap(\.cpuPercent)
        return BrowserCareUsage(memory: memory, cpuPercent: cpu.isEmpty ? nil : cpu.reduce(0, +))
    }

    /// One measurement on request, about a second. Nothing repeats.
    static func measure(_ browser: BrowserCareBrowser) async -> BrowserCareUsage? {
#if HEALTH_TEST
        return nil
#else
        return (try? await TopApps.measure()).flatMap { find(browser, in: $0) }
#endif
    }
}
