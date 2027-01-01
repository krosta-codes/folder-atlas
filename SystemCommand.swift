import Foundation

/// A tool and its argument array. A plain value, so callers and tests can inspect it without running it.
struct CommandInvocation: Equatable, Sendable {
    let tool: String
    let arguments: [String]
}

struct CommandOutput: Equatable, Sendable {
    var stdout = Data()
    var stderr = Data()
    /// Set when either stream was longer than the limit.
    var truncated = false

    var text: String { String(decoding: stdout, as: UTF8.self) }
    var errorText: String { String(decoding: stderr, as: UTF8.self) }
}

enum CommandResult: Equatable, Sendable {
    /// The tool ended by itself. A tool ended by a signal reports 128 plus the signal number.
    case exited(status: Int32, output: CommandOutput)
    case couldNotLaunch
    case timedOut
    case cancelled
    /// The user closed the administrator password dialog. Nothing ran.
    case passwordCancelled

    var succeeded: Bool {
        if case .exited(0, _) = self { return true }
        return false
    }
}

/// The only commands that may run with administrator privileges.
enum PrivilegedCommand: Equatable, Sendable {
    case flushDNS
    case rebuildSpotlightIndex
    case thinSnapshots
    case disableDaemon(label: String)
    case enableDaemon(label: String)
    case bootoutDaemon(label: String)
    /// Loads /Library/LaunchDaemons/<label>.plist. There is deliberately no way to pass a path.
    case bootstrapDaemon(label: String)

    var label: String? {
        switch self {
        case .flushDNS, .rebuildSpotlightIndex, .thinSnapshots: return nil
        case .disableDaemon(let label), .enableDaemon(let label),
             .bootoutDaemon(let label), .bootstrapDaemon(let label): return label
        }
    }

    /// Constant AppleScript. A label reaches it only as `argv` and is quoted by AppleScript itself.
    var script: String {
        switch self {
        case .flushDNS:
            return """
            on run argv
            do shell script "/usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder" with administrator privileges
            end run
            """
        case .rebuildSpotlightIndex:
            // "/" is only the sealed system volume. Files and their index are on the data volume.
            return """
            on run argv
            do shell script "/usr/bin/mdutil -E /System/Volumes/Data" with administrator privileges
            end run
            """
        case .thinSnapshots:
            // Ask for far more bytes than snapshots can hold, at the highest urgency.
            return """
            on run argv
            do shell script "/usr/bin/tmutil thinlocalsnapshots / 999999999999 4" with administrator privileges
            end run
            """
        case .disableDaemon:
            return """
            on run argv
            do shell script "/bin/launchctl disable system/" & quoted form of (item 1 of argv) with administrator privileges
            end run
            """
        case .enableDaemon:
            return """
            on run argv
            do shell script "/bin/launchctl enable system/" & quoted form of (item 1 of argv) with administrator privileges
            end run
            """
        case .bootoutDaemon:
            return """
            on run argv
            do shell script "/bin/launchctl bootout system/" & quoted form of (item 1 of argv) with administrator privileges
            end run
            """
        case .bootstrapDaemon:
            return """
            on run argv
            do shell script "/bin/launchctl bootstrap system /Library/LaunchDaemons/" & quoted form of (item 1 of argv) & ".plist" with administrator privileges
            end run
            """
        }
    }

    /// Nil when the label is not acceptable.
    var invocation: CommandInvocation? {
        var arguments = ["-e", script]
        if let label {
            guard SystemCommand.isValidDaemonLabel(label) else { return nil }
            arguments.append(label)
        }
        return CommandInvocation(tool: "/usr/bin/osascript", arguments: arguments)
    }
}

enum SystemCommand {
    static let defaultOutputLimit = 65536

    /// Checks every character of the whole string. Apple's own labels are refused.
    static func isValidDaemonLabel(_ label: String) -> Bool {
        let bytes = label.utf8
        guard !bytes.isEmpty, bytes.count <= 255, bytes.first != UInt8(ascii: "-"), bytes.first != UInt8(ascii: "."),
              !label.lowercased().hasPrefix("com.apple") else { return false }
        return bytes.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"): return true
            default: return false
            }
        }
    }

    static func environment(adding extra: [String: String] = [:]) -> [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
         "LC_ALL": "C"].merging(extra) { _, new in new }
    }

    /// Runs a tool without a shell. `timeout` and cancelling the task end the tool and everything it started
    /// in its process group. `outputLimit` applies to each stream; the rest is read and thrown away.
    /// `onErrorLines` gets the number of lines on the error stream so far, as they arrive.
    static func run(_ invocation: CommandInvocation, timeout: Duration, outputLimit: Int = defaultOutputLimit,
                    environment extra: [String: String] = [:],
                    onErrorLines: (@Sendable (Int) -> Void)? = nil) async -> CommandResult {
        let child = ChildProcess(invocation, environment: environment(adding: extra), limit: outputLimit, onErrorLines: onErrorLines)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { child.start(timeout: timeout, continuation: $0) }
        } onCancel: {
            child.cancel()
        }
    }

    /// Runs one of the fixed commands after macOS has asked for an administrator password.
    ///
    /// There is no timeout, and cancelling the task after the start does nothing: the dialog waits for the
    /// user, and killing osascript cannot stop a command that already runs as root. It would only make the
    /// app report "stopped" while the command goes on.
    static func run(_ command: PrivilegedCommand) async -> CommandResult {
        guard let invocation = command.invocation else { return .couldNotLaunch }
        guard !Task.isCancelled else { return .cancelled }
        let child = ChildProcess(invocation, environment: environment(), limit: defaultOutputLimit)
        let result = await withCheckedContinuation { child.start(timeout: nil, continuation: $0) }
        return privilegedResult(result)
    }

    /// AppleScript ends its message with the error number; -128 means the user cancelled.
    static func privilegedResult(_ result: CommandResult) -> CommandResult {
        if case .exited(let status, let output) = result, status != 0,
           output.errorText.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("(-128)") {
            return .passwordCancelled
        }
        return result
    }

    /// The resolved path of a regular executable owned by root or this user that others cannot rewrite.
    fileprivate static func trusted(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var info = stat()
        guard lstat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == 0 || info.st_uid == geteuid(),
              info.st_mode & 0o6022 == 0, access(resolved, X_OK) == 0 else { return nil }
        return resolved
    }
}

/// One child in its own process group. All state is confined to `queue`, and nothing polls:
/// output, exit and deadlines each arrive as dispatch events.
private final class ChildProcess: @unchecked Sendable {
    private let queue = DispatchQueue(label: "system-command")
    private let invocation: CommandInvocation
    private let environment: [String: String]
    private let limit: Int
    private var continuation: CheckedContinuation<CommandResult, Never>?
    private var pid: pid_t = 0
    private var output = CommandOutput()
    private var descriptors: [Int32] = []
    private var readers: [DispatchSourceRead?] = []
    private var exitSource: DispatchSourceProcess?
    private var deadline: DispatchSourceTimer?
    private var grace: DispatchSourceTimer?
    private var stopped: CommandResult?
    private var cancelled = false
    private var buffer = [UInt8](repeating: 0, count: 65536)
    private let onErrorLines: (@Sendable (Int) -> Void)?
    private var errorLines = 0

    init(_ invocation: CommandInvocation, environment: [String: String], limit: Int, onErrorLines: (@Sendable (Int) -> Void)? = nil) {
        self.onErrorLines = onErrorLines
        self.invocation = invocation
        self.environment = environment
        self.limit = max(0, limit)
    }

    func start(timeout: Duration?, continuation: CheckedContinuation<CommandResult, Never>) {
        queue.async { [self] in
            self.continuation = continuation
            if cancelled { return finish(.cancelled) }
            guard spawn() else { return finish(.couldNotLaunch) }
            for (index, descriptor) in descriptors.enumerated() {
                let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
                reader.setEventHandler { self.read(index) }
                reader.setCancelHandler { close(descriptor) }
                readers.append(reader)
                reader.resume()
            }
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            source.setEventHandler { self.reap(options: 0) }
            // The child may have ended before the source was watching.
            source.setRegistrationHandler { self.reap(options: WNOHANG) }
            exitSource = source
            source.resume()
            if let timeout {
                let parts = timeout.components
                deadline = timer(after: Double(parts.seconds) + Double(parts.attoseconds) / 1e18) { self.stop(.timedOut) }
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            cancelled = true
            stop(.cancelled)
        }
    }

    private func timer(after seconds: Double, _ action: @escaping () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds, leeway: .milliseconds(100))
        timer.setEventHandler(handler: action)
        timer.resume()
        return timer
    }

    /// Terminate first, kill after a short grace period. The result is delivered once the child is reaped.
    private func stop(_ reason: CommandResult) {
        guard pid > 0, stopped == nil else { return }
        stopped = reason
        killpg(pid, SIGTERM)
        grace = timer(after: 1) { [self] in
            if pid > 0 { killpg(pid, SIGKILL) }
        }
    }

    private func reap(options: Int32) {
        guard pid > 0 else { return }
        var status: Int32 = 0
        var info = siginfo_t()
        // Look without reaping first: while the child is unreaped its group id cannot be reused.
        guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | options) == 0, info.si_pid == pid else { return }
        if stopped != nil { killpg(pid, SIGKILL) }
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        pid = 0
        // Take what is already in the pipes. Something the tool left behind may hold them open for good.
        for index in descriptors.indices {
            for _ in 0..<64 where readers[index] != nil {
                if !read(index) { break }
            }
        }
        if let stopped { return finish(stopped) }
        let signal = status & 0x7f
        finish(.exited(status: signal == 0 ? (status >> 8) & 0xff : 128 + signal, output: output))
    }

    /// Reads one chunk. False when nothing more is available right now.
    @discardableResult private func read(_ index: Int) -> Bool {
        guard let reader = readers[index] else { return false }
        let count = Darwin.read(descriptors[index], &buffer, buffer.count)
        if count > 0 {
            append(count, to: index == 0 ? \.stdout : \.stderr)
            if index == 1, let onErrorLines {
                let new = buffer[0..<count].count { $0 == UInt8(ascii: "\n") }
                if new > 0 {
                    errorLines += new
                    onErrorLines(errorLines)
                }
            }
            return true
        }
        if count == -1 && (errno == EAGAIN || errno == EINTR) { return false }
        reader.cancel()
        readers[index] = nil
        return false
    }

    private func append(_ count: Int, to stream: WritableKeyPath<CommandOutput, Data>) {
        let room = min(count, limit - output[keyPath: stream].count)
        output[keyPath: stream].append(contentsOf: buffer[0..<room])
        if room < count { output.truncated = true }
    }

    private func finish(_ result: CommandResult) {
        deadline?.cancel()
        grace?.cancel()
        exitSource?.cancel()
        for reader in readers { reader?.cancel() }
        readers = []
        deadline = nil
        grace = nil
        exitSource = nil
        continuation?.resume(returning: result)
        continuation = nil
    }

    private func spawn() -> Bool {
        guard let path = SystemCommand.trusted(invocation.tool),
              !invocation.arguments.contains(where: { $0.utf8.contains(0) }) else { return false }
        var ends: [[Int32]] = []
        for _ in 0..<2 {
            var pair: [Int32] = [-1, -1]
            guard pipe(&pair) == 0 else { break }
            _ = fcntl(pair[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(pair[1], F_SETFD, FD_CLOEXEC)
            _ = fcntl(pair[0], F_SETFL, O_NONBLOCK)
            ends.append(pair)
        }
        var started = false
        defer {
            for pair in ends {
                close(pair[1])
                if !started { close(pair[0]) }
            }
        }
        guard ends.count == 2 else { return false }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, ends[0][1], 1)
        posix_spawn_file_actions_adddup2(&actions, ends[1][1], 2)
        if #available(macOS 26, *) {
            posix_spawn_file_actions_addchdir(&actions, "/")
        } else {
            posix_spawn_file_actions_addchdir_np(&actions, "/")
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK
            | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var arguments = ([invocation.tool] + invocation.arguments).map { strdup($0) } + [nil]
        var variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (arguments + variables).forEach { free($0) } }
        var child: pid_t = 0
        guard posix_spawn(&child, path, &actions, &attributes, &arguments, &variables) == 0 else { return false }
        pid = child
        descriptors = ends.map { $0[0] }
        started = true
        return true
    }
}
