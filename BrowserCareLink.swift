import Foundation
import Darwin
import Security

// Shared by the app and the native messaging host that Chrome starts: constants, framing, messages,
// the socket and the check of who is on the other end.

enum BrowserCareLink {
    /// The ID of the extension in browser-care/, fixed by the "key" in its manifest. The only place it is named.
    static let extensionID = "pbobjkgleigongokagkfbicocbjcboeg"
    static var origin: String { "chrome-extension://\(extensionID)/" }
    static let hostName = "local.folderatlas.browsercare"
    static let protocolVersion = 1
    /// Per message, in both directions.
    static let maxMessage = 1_000_000
    static let maxTabs = 2000
    /// Tabs in one close or suspend message.
    static let maxBatch = 500
    /// UTF-16 units, as the extension counts them.
    static let maxTitle = 300
    static let maxURL = 2000
    static let folderName = "local.folderatlas.browser-care"
    static let socketName = "s"
    static let hostPlace = "Contents/Helpers/BrowserCareHost"
    static let appPlace = "Contents/MacOS/FolderAtlas"

    /// Nil when macOS does not name the per user folder.
    static var defaultFolder: URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_DIR, &buffer, buffer.count)
        guard length > 1, length <= buffer.count else { return nil }
        let path = String(decoding: buffer.prefix(length - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(folderName, isDirectory: true)
    }

    static func closedMessage(_ reason: BrowserCareClosedReason) -> Data {
        Data(#"{"type":"closed","reason":"\#(reason.rawValue)"}"#.utf8)
    }
}

enum BrowserCareClosedReason: String, Sendable { case notOpen, refused, ended }

// MARK: Framing

struct BrowserCareFrameError: Error, Equatable {}

/// Native messaging framing: a 32 bit length in native byte order, then that many bytes of JSON.
struct BrowserCareFramer {
    private var buffer: [UInt8] = []

    /// True when a stream ending now would cut a message.
    var hasPartial: Bool { !buffer.isEmpty }

    mutating func append<Bytes: Sequence>(_ bytes: Bytes) where Bytes.Element == UInt8 { buffer.append(contentsOf: bytes) }

    /// The next whole message, nil until one is complete. A length of zero or above the limit ends the stream.
    mutating func next() throws -> Data? {
        guard buffer.count >= 4 else { return nil }
        let length = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        guard length > 0, length <= BrowserCareLink.maxMessage else { throw BrowserCareFrameError() }
        guard buffer.count >= 4 + length else { return nil }
        let message = Data(buffer[4 ..< 4 + length])
        buffer.removeFirst(4 + length)
        return message
    }

    static func frame(_ message: Data) -> Data {
        var length = UInt32(message.count)
        return withUnsafeBytes(of: &length) { Data($0) } + message
    }
}

// MARK: Messages

/// One tab as the extension reported it. `title` is safe to show; `url` is kept exactly as received,
/// because the extension compares it before it acts. Show `displayURL`.
struct BrowserCareTab: Equatable, Identifiable, Sendable {
    var tab: Int
    var window: Int
    var index: Int
    var title: String
    var url: String
    var active: Bool
    var pinned: Bool
    var audible: Bool
    var discarded: Bool
    /// Nil when Chrome gives no value.
    var lastAccessed: Date?

    var id: Int { tab }
    var displayURL: String { BrowserCareText.plain(url) }
    /// The extension cut the address, so two that look equal may differ: never call these duplicates.
    var addressIsCut: Bool { url.utf16.count >= BrowserCareLink.maxURL - 1 }
    var target: BrowserCareTarget { BrowserCareTarget(tab: tab, url: url) }
}

struct BrowserCareTabList: Equatable, Sendable {
    var tabs: [BrowserCareTab]
    /// The extension left tabs out.
    var truncated: Bool
}

struct BrowserCareTarget: Equatable, Sendable, Encodable {
    var tab: Int
    var url: String
}

enum BrowserCareOutcome: String, Equatable, Sendable {
    case done, missing, changed, active, failed
    /// Sent, but no answer: it may or may not have happened. Never sent by the extension.
    case notKnown
    /// Never sent, so nothing happened to it. Never sent by the extension.
    case notSent
}

struct BrowserCareResult: Equatable, Sendable {
    var tab: Int
    var outcome: BrowserCareOutcome
}

enum BrowserCareExtensionError: String, Equatable, Sendable { case unknownCommand, badRequest, failed }

enum BrowserCareText {
    /// Control, line and direction characters become spaces, so a page title cannot reorder or break a row.
    static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            switch scalar.value {
            case 0 ... 0x1F, 0x7F ... 0x9F, 0x061C, 0x200B, 0x200E, 0x200F, 0x2028 ... 0x202E, 0x2060 ... 0x2069, 0xFEFF:
                return " "
            default: return scalar
            }
        }))
    }
}

struct BrowserCareMessageError: Error, Equatable {}

/// Extension to app. Unknown fields are ignored; unknown types and wrong values are refused.
enum BrowserCareIncoming: Equatable, Sendable {
    case hello(protocolVersion: Int, version: String)
    case tabs(id: Int, list: BrowserCareTabList)
    case results(id: Int, results: [BrowserCareResult])
    case error(id: Int, reason: BrowserCareExtensionError)

    private struct Head: Decodable { var type: String }
    private struct Hello: Decodable {
        var version: String
        var protocolVersion: Int
        enum CodingKeys: String, CodingKey { case version, protocolVersion = "protocol" }
    }
    private struct Tabs: Decodable {
        struct Tab: Decodable {
            var tab, window, index: Int
            var title, url: String
            var active, pinned, audible, discarded: Bool
            var lastAccessed: Double?
        }
        var id: Int
        var tabs: [Tab]
        var truncated: Bool
    }
    private struct Results: Decodable {
        struct Entry: Decodable { var tab: Int; var result: String }
        var id: Int
        var results: [Entry]
    }
    private struct Failure: Decodable { var id: Int; var reason: String }

    static func decode(_ data: Data) throws -> BrowserCareIncoming {
        // JSONDecoder would also take UTF-16 and UTF-32.
        guard data.count <= BrowserCareLink.maxMessage, String(data: data, encoding: .utf8) != nil,
              !data.contains(0) else { throw BrowserCareMessageError() }
        func read<T: Decodable>(_: T.Type) throws -> T {
            do { return try JSONDecoder().decode(T.self, from: data) } catch { throw BrowserCareMessageError() }
        }
        func require(_ condition: Bool) throws { if !condition { throw BrowserCareMessageError() } }
        switch try read(Head.self).type {
        case "hello":
            let hello = try read(Hello.self)
            try require(!hello.version.isEmpty && hello.version.utf8.count <= 32
                        && hello.version.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-+".contains($0)) })
            return .hello(protocolVersion: hello.protocolVersion, version: hello.version)
        case "tabs":
            let message = try read(Tabs.self)
            try require(message.id > 0 && message.tabs.count <= BrowserCareLink.maxTabs)
            var seen = Set<Int>()
            let tabs = try message.tabs.map { tab in
                try require(tab.tab >= 0 && tab.window >= 0 && tab.index >= 0 && seen.insert(tab.tab).inserted
                            && tab.title.utf16.count <= BrowserCareLink.maxTitle
                            && tab.url.utf16.count <= BrowserCareLink.maxURL)
                // Milliseconds since 1970, possibly with a fraction; the upper bound is far in the future.
                if let time = tab.lastAccessed { try require(time.isFinite && time >= 0 && time < 1e14) }
                return BrowserCareTab(tab: tab.tab, window: tab.window, index: tab.index,
                                      title: BrowserCareText.plain(tab.title), url: tab.url, active: tab.active,
                                      pinned: tab.pinned, audible: tab.audible, discarded: tab.discarded,
                                      lastAccessed: tab.lastAccessed.flatMap {
                                          $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil
                                      })
            }
            return .tabs(id: message.id, list: BrowserCareTabList(tabs: tabs, truncated: message.truncated))
        case "results":
            let message = try read(Results.self)
            try require(message.id > 0 && message.results.count <= BrowserCareLink.maxBatch)
            return .results(id: message.id, results: try message.results.map {
                guard $0.tab >= 0, let outcome = BrowserCareOutcome(rawValue: $0.result),
                      outcome != .notKnown, outcome != .notSent else { throw BrowserCareMessageError() }
                return BrowserCareResult(tab: $0.tab, outcome: outcome)
            })
        case "error":
            let message = try read(Failure.self)
            guard message.id > 0, let reason = BrowserCareExtensionError(rawValue: message.reason) else {
                throw BrowserCareMessageError()
            }
            return .error(id: message.id, reason: reason)
        default:
            throw BrowserCareMessageError()
        }
    }
}

/// App to extension: three commands, nothing else.
enum BrowserCareCommand: Sendable {
    case list(id: Int)
    case close(id: Int, tabs: [BrowserCareTarget])
    case suspend(id: Int, tabs: [BrowserCareTarget])

    private struct Wire: Encodable { var type: String; var id: Int; var tabs: [BrowserCareTarget]? }

    private static func json<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(value)) ?? Data()
    }

    func encoded() -> Data {
        switch self {
        case .list(let id): Self.json(Wire(type: "list", id: id))
        case .close(let id, let tabs): Self.json(Wire(type: "close", id: id, tabs: tabs))
        case .suspend(let id, let tabs): Self.json(Wire(type: "suspend", id: id, tabs: tabs))
        }
    }

    /// The size the extension sees: Chrome writes "<", U+2028 and U+2029 as \uXXXX.
    static func wireSize(_ data: Data) -> Int {
        var size = data.count
        var last: (UInt8, UInt8) = (0, 0)
        for byte in data {
            if byte == UInt8(ascii: "<") { size += 5 }
            if last == (0xE2, 0x80), byte == 0xA8 || byte == 0xA9 { size += 3 }
            last = (last.1, byte)
        }
        return size
    }

    /// Splits a selection so that each message stays within both limits.
    static func batches(_ targets: [BrowserCareTarget],
                        _ command: (Int, [BrowserCareTarget]) -> BrowserCareCommand) -> [[BrowserCareTarget]] {
        let empty = wireSize(command(Int.max, []).encoded())
        var batches: [[BrowserCareTarget]] = []
        var batch: [BrowserCareTarget] = []
        var size = empty
        for target in targets {
            let added = wireSize(json(target)) + 1
            if !batch.isEmpty, batch.count == BrowserCareLink.maxBatch || size + added > BrowserCareLink.maxMessage {
                batches.append(batch)
                batch = []
                size = empty
            }
            batch.append(target)
            size += added
        }
        if !batch.isEmpty { batches.append(batch) }
        return batches
    }
}

// MARK: Socket

enum BrowserCareSocketError: Error, Equatable {
    /// The folder is a link, belongs to someone else, is open to others or cannot be made.
    case folder
    case pathTooLong
    /// Something at the socket path is not our own socket.
    case occupied
    /// Another copy of the app is listening.
    case inUse
    case system
}

enum BrowserCareSocket {
    /// Makes the folder when it is missing and accepts it only as our own real folder with mode 0700.
    static func prepare(_ folder: URL) throws {
        if mkdir(folder.path, 0o700) == 0 { chmod(folder.path, 0o700) }
        else if errno != EEXIST { throw BrowserCareSocketError.folder }
        try check(folder)
    }

    static func check(_ folder: URL) throws {
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o777 == 0o700 else { throw BrowserCareSocketError.folder }
    }

    static func path(in folder: URL) throws -> String {
        let path = folder.appendingPathComponent(BrowserCareLink.socketName).path
        let address = sockaddr_un()
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw BrowserCareSocketError.pathTooLong }
        return path
    }

    private static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (offset, byte) in path.utf8.prefix(buffer.count - 1).enumerated() { buffer[offset] = byte }
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }

    /// A socket that no child process inherits and that never raises SIGPIPE.
    static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func make() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BrowserCareSocketError.system }
        configure(fd)
        return fd
    }

    /// Nil when nobody answers within the limit.
    static func connect(_ path: String, milliseconds: Int32 = 2000) -> Int32? {
        guard let fd = try? make() else { return nil }
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var status = withAddress(path) { Darwin.connect(fd, $0, $1) }
        if status != 0, errno == EINPROGRESS {
            var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            if poll(&item, 1, milliseconds) == 1, getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 {
                status = 0
            }
        }
        guard status == 0 else { close(fd); return nil }
        _ = fcntl(fd, F_SETFL, flags)
        return fd
    }

    /// A listening socket at `path`. A socket left behind by a crash is removed, anything else stays.
    static func listen(_ path: String) throws -> Int32 {
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw BrowserCareSocketError.occupied }
            let probe = try make()
            defer { close(probe) }
            let status = withAddress(path) { Darwin.connect(probe, $0, $1) }
            guard status != 0, errno == ECONNREFUSED else { throw BrowserCareSocketError.inUse }
            guard unlink(path) == 0 else { throw BrowserCareSocketError.system }
        } else if errno != ENOENT {
            throw BrowserCareSocketError.system
        }
        let fd = try make()
        guard withAddress(path, { bind(fd, $0, $1) }) == 0, Darwin.listen(fd, 4) == 0 else {
            close(fd)
            throw BrowserCareSocketError.system
        }
        return fd
    }

    /// False when the other end is gone or a send limit on the socket ran out.
    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                if written > 0 { offset += written }
                else if written < 0, errno == EINTR { continue }
                else { return false }
            }
            return true
        }
    }
}

// MARK: Peer

enum BrowserCarePeer {
    /// True only when the process on the other end of `fd` is our own user's, satisfies the designated
    /// requirement of the code at `executable`, and runs from that very place. Nothing here uses a pid,
    /// and no requirement or identity is ever printed.
    static func check(_ fd: Int32, executable: URL) -> Bool {
        var uid = uid_t()
        var gid = gid_t()
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { return false }
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == socklen_t(MemoryLayout<audit_token_t>.size) else { return false }
        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
        var code: SecCode?
        var expected: SecStaticCode?
        var requirement: SecRequirement?
        var actual: SecStaticCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecStaticCodeCreateWithPath(executable as CFURL, [], &expected) == errSecSuccess, let expected,
              SecCodeCopyDesignatedRequirement(expected, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &actual) == errSecSuccess, let actual,
              let wanted = place(expected), let found = place(actual) else { return false }
        return wanted == found
    }

    /// The bundle for a main executable, the file itself for a helper, with links resolved.
    private static func place(_ code: SecStaticCode) -> String? {
        var url: CFURL?
        guard SecCodeCopyPath(code, [], &url) == errSecSuccess, let url else { return nil }
        return realPath((url as URL).path)
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
