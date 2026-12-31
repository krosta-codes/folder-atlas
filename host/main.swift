// The native messaging host Chrome starts. It connects to the app, checks it, and then only copies whole
// messages between Chrome (stdin, stdout) and the app (a socket). It blocks while nothing arrives and
// ends with either side. stdout carries framed messages only; nothing is logged.
import Foundation
import Darwin

signal(SIGPIPE, SIG_IGN)

/// Tells the extension why, then ends. Chrome may already be gone, which changes nothing.
func end(_ reason: BrowserCareClosedReason) -> Never {
    _ = BrowserCareSocket.writeAll(STDOUT_FILENO, BrowserCareFramer.frame(BrowserCareLink.closedMessage(reason)))
    exit(0)
}

guard CommandLine.arguments.count > 1, CommandLine.arguments[1] == BrowserCareLink.origin else { end(.refused) }

var folder = BrowserCareLink.defaultFolder
/// The app must be the one in the bundle this host sits in.
var accepts: (Int32) -> Bool = { fd in
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    var buffer = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buffer, &size) == 0, let own = realpath(buffer, nil) else { return false }
    defer { free(own) }
    let path = String(cString: own)
    let place = "/" + BrowserCareLink.hostPlace
    guard path.hasSuffix(place) else { return false }
    let bundle = URL(fileURLWithPath: String(path.dropLast(place.count)), isDirectory: true)
    return BrowserCarePeer.check(fd, executable: bundle.appendingPathComponent(BrowserCareLink.appPlace))
}

#if HEALTH_TEST
// A test build never reaches the real folder.
let environment = ProcessInfo.processInfo.environment
folder = environment["ATLAS_CARE_FOLDER"].map { URL(fileURLWithPath: $0, isDirectory: true) }
if environment["ATLAS_CARE_TRUST"] == "1" { accepts = { _ in true } }
#endif

// A missing folder or socket means the page is not open. A folder others could write to is refused.
var info = stat()
guard let folder, lstat(folder.path, &info) == 0 else { end(.notOpen) }
guard (try? BrowserCareSocket.check(folder)) != nil, let path = try? BrowserCareSocket.path(in: folder) else { end(.refused) }
guard let app = BrowserCareSocket.connect(path) else { end(.notOpen) }
guard accepts(app) else { end(.refused) }

var fromChrome = BrowserCareFramer()
var fromApp = BrowserCareFramer()
var chunk = [UInt8](repeating: 0, count: 65_536)

/// Reads what is there and passes on every whole message. False when this direction is over.
func copy(from source: Int32, to destination: Int32, _ framer: inout BrowserCareFramer) -> Bool {
    let count = read(source, &chunk, chunk.count)
    if count < 0 { return errno == EINTR || errno == EAGAIN }
    guard count > 0 else { return false }
    framer.append(chunk.prefix(count))
    do {
        while let message = try framer.next() {
            guard BrowserCareSocket.writeAll(destination, BrowserCareFramer.frame(message)) else { return false }
        }
    } catch {
        return false
    }
    return true
}

var items = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0), pollfd(fd: app, events: Int16(POLLIN), revents: 0)]
while true {
    // No time limit: the process sleeps until one side has something.
    if poll(&items, 2, -1) < 0 {
        if errno == EINTR { continue }
        end(.ended)
    }
    // Chrome or the app ended, or one broke the framing.
    if items[0].revents != 0, !copy(from: STDIN_FILENO, to: app, &fromChrome) { end(.ended) }
    if items[1].revents != 0, !copy(from: app, to: STDOUT_FILENO, &fromApp) { end(.ended) }
}
