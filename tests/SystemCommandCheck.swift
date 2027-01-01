// sources: SystemCommand.swift
import Foundation

// Synthetic only. Nothing here runs with privileges, opens a dialog or calls a system maintenance tool.
@main struct SystemCommandCheck {
    static func main() async throws {
        alarm(60)
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let clock = ContinuousClock()
        let began = clock.now

        try await privileged(folder)
        await results()
        await output()
        try await endings(folder)

        precondition(clock.now - began < .seconds(20), "too slow")
        var status: Int32 = 0
        precondition(waitpid(-1, &status, WNOHANG) == -1 && errno == ECHILD, "child processes remain")
        print("PASS system commands: fixed privileged invocations, hostile labels, quoting, results, limits, timeout and cancel")
    }

    static func sh(_ script: String, _ extra: [String] = [], timeout: Duration = .seconds(10),
                   limit: Int = SystemCommand.defaultOutputLimit) async -> CommandResult {
        await SystemCommand.run(CommandInvocation(tool: "/bin/sh", arguments: ["-c", script] + extra),
                                timeout: timeout, outputLimit: limit)
    }

    static func exited(_ result: CommandResult) -> (status: Int32, output: CommandOutput) {
        guard case .exited(let status, let output) = result else { preconditionFailure("not an exit: \(result)") }
        return (status, output)
    }

    static func privileged(_ folder: URL) async throws {
        let label = "org.example.daemon_1-x"
        let admin = " with administrator privileges"
        func script(_ line: String) -> String { "on run argv\ndo shell script \(line)\(admin)\nend run" }
        let expected: [(PrivilegedCommand, [String])] = [
            (.flushDNS, ["-e", script("\"/usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder\"")]),
            (.rebuildSpotlightIndex, ["-e", script("\"/usr/bin/mdutil -E /System/Volumes/Data\"")]),
            (.thinSnapshots, ["-e", script("\"/usr/bin/tmutil thinlocalsnapshots / 999999999999 4\"")]),
            (.disableDaemon(label: label), ["-e", script("\"/bin/launchctl disable system/\" & quoted form of (item 1 of argv)"), label]),
            (.enableDaemon(label: label), ["-e", script("\"/bin/launchctl enable system/\" & quoted form of (item 1 of argv)"), label]),
            (.bootoutDaemon(label: label), ["-e", script("\"/bin/launchctl bootout system/\" & quoted form of (item 1 of argv)"), label]),
            (.bootstrapDaemon(label: label), ["-e", script("\"/bin/launchctl bootstrap system /Library/LaunchDaemons/\" & quoted form of (item 1 of argv) & \".plist\""), label]),
        ]
        for (index, (command, arguments)) in expected.enumerated() {
            precondition(command.invocation == CommandInvocation(tool: "/usr/bin/osascript", arguments: arguments), "\(command)")
            precondition(!command.script.contains(label))
            // osacompile only checks the syntax, it never runs the script.
            let compiled = await SystemCommand.run(CommandInvocation(tool: "/usr/bin/osacompile", arguments: [
                "-o", folder.appendingPathComponent("\(index).scpt").path, "-e", command.script]), timeout: .seconds(10))
            precondition(compiled.succeeded, "\(compiled)")
        }

        let hostile = ["", "a;b", "a b", "a\nb", "a\n", "\na", "a\r\n", "a\0b", "$(x)", "`x`", "a'b", "a\"b", "a\\b", "a&b", "a|b",
                       "../x", "a/b", "-x", ".x", "com.apple.x", "Com.Apple.x", "com.apple", "org.ex\u{430}mple",
                       "org\u{2024}example", "org.example\u{301}", "\u{FF41}", "a\u{200B}", String(repeating: "a", count: 256)]
        for label in hostile {
            precondition(!SystemCommand.isValidDaemonLabel(label), "accepted \(label.debugDescription)")
            for command: PrivilegedCommand in [.disableDaemon(label: label), .enableDaemon(label: label),
                                               .bootoutDaemon(label: label), .bootstrapDaemon(label: label)] {
                precondition(command.invocation == nil, "invocation for \(label.debugDescription)")
            }
        }
        precondition(SystemCommand.isValidDaemonLabel(String(repeating: "a", count: 255)))
        precondition(SystemCommand.isValidDaemonLabel("_a.B-9"))

        // The quoting pattern of the privileged scripts, without privileges and with echo.
        let quoting = """
        on run argv
        do shell script "/bin/echo system/" & quoted form of (item 1 of argv) without altering line endings
        end run
        """
        let nasty = "a'b \"c\" $(echo X) `echo Y`; echo Z && \\ * ~ | > /dev/null\nnext '"
        let echoed = exited(await SystemCommand.run(
            CommandInvocation(tool: "/usr/bin/osascript", arguments: ["-e", quoting, nasty]), timeout: .seconds(10)))
        precondition(echoed.status == 0 && echoed.output.text == "system/\(nasty)\n\n", "quoting: \(echoed.output.text) \(echoed.output.errorText)")

        // The real message of a cancelled dialog, raised without a dialog.
        let refused = await SystemCommand.run(
            CommandInvocation(tool: "/usr/bin/osascript", arguments: ["-e", "error number -128"]), timeout: .seconds(10))
        precondition(SystemCommand.privilegedResult(refused) == .passwordCancelled, "\(refused)")
        let other = CommandResult.exited(status: 1, output: CommandOutput(stderr: Data("execution error: (-128) no (1)\n".utf8)))
        precondition(SystemCommand.privilegedResult(other) == other && !other.succeeded)
        precondition(SystemCommand.privilegedResult(.couldNotLaunch) == .couldNotLaunch)
    }

    static func results() async {
        let ok = await sh("printf out; printf err >&2")
        precondition(ok.succeeded && exited(ok).output == CommandOutput(stdout: Data("out".utf8), stderr: Data("err".utf8)), "\(ok)")
        let failed = await sh("printf out; printf why >&2; exit 3")
        precondition(!failed.succeeded && exited(failed).status == 3)
        precondition(exited(failed).output.text == "out" && exited(failed).output.errorText == "why")
        let signalled = await sh("kill -KILL $$")
        precondition(!signalled.succeeded && exited(signalled).status == 128 + SIGKILL)

        for tool in ["/nonexistent/tool", "sh", "/private/tmp", "/etc/hosts"] {
            let missing = await SystemCommand.run(CommandInvocation(tool: tool, arguments: []), timeout: .seconds(5))
            precondition(missing == .couldNotLaunch, "\(tool): \(missing)")
        }

        let literal = await SystemCommand.run(CommandInvocation(tool: "/bin/echo", arguments: ["$(id)", "a;b"]), timeout: .seconds(5))
        precondition(exited(literal).output.text == "$(id) a;b\n")
        setenv("SYNTHETIC_LEAK", "1", 1)
        let environment = exited(await SystemCommand.run(CommandInvocation(tool: "/usr/bin/env", arguments: []),
                                                         timeout: .seconds(5), environment: ["EXTRA": "yes"])).output.text
        precondition(!environment.contains("SYNTHETIC_LEAK") && environment.contains("LC_ALL=C\n") && environment.contains("EXTRA=yes\n"))
        let input = await sh("cat; pwd")
        precondition(input.succeeded && exited(input).output.text == "/\n")
    }

    static func output() async {
        // More than a pipe holds, on both streams, within and over the limit.
        let flood = "head -c 300000 /dev/zero; head -c 300000 /dev/zero >&2"
        let whole = exited(await sh(flood, limit: 400000))
        precondition(whole.status == 0 && whole.output.stdout.count == 300000 && whole.output.stderr.count == 300000 && !whole.output.truncated)
        let cut = exited(await sh(flood, limit: 1000))
        precondition(cut.status == 0 && cut.output.stdout.count == 1000 && cut.output.stderr.count == 1000 && cut.output.truncated)
        let exact = exited(await sh("printf 1234", limit: 4))
        precondition(exact.output.text == "1234" && !exact.output.truncated)
    }

    /// True once no process has this id. Orphans are collected by launchd, so allow it a moment.
    static func gone(_ file: URL) async -> Bool {
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return false }
        for _ in 0..<50 {
            if kill(pid, 0) == -1 && errno == ESRCH { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        kill(pid, SIGKILL)
        return false
    }

    static func endings(_ folder: URL) async throws {
        let clock = ContinuousClock()
        let parent = folder.appendingPathComponent("parent"), grandchild = folder.appendingPathComponent("grandchild")

        var start = clock.now
        let slow = await sh("echo $$ > \"$0\"; exec sleep 30", [parent.path], timeout: .milliseconds(500))
        precondition(slow == .timedOut && !slow.succeeded, "\(slow)")
        precondition(clock.now - start < .seconds(3), "timeout took too long")
        var dead = await gone(parent)
        precondition(dead, "child survived the timeout")

        // Ignores TERM, as does what it starts: only the kill ends them.
        start = clock.now
        let stubborn = await sh("trap '' TERM; echo $$ > \"$0\"; sleep 30 & echo $! > \"$1\"; wait",
                                [parent.path, grandchild.path], timeout: .milliseconds(500))
        precondition(stubborn == .timedOut && clock.now - start < .seconds(4), "\(stubborn)")
        dead = await gone(parent)
        precondition(dead, "stubborn child survived")
        dead = await gone(grandchild)
        precondition(dead, "stubborn grandchild survived")

        let endless = await SystemCommand.run(CommandInvocation(tool: "/usr/bin/yes", arguments: []), timeout: .milliseconds(500))
        precondition(endless == .timedOut, "\(endless)")

        start = clock.now
        try? FileManager.default.removeItem(at: parent)
        let task = Task { await sh("echo $$ > \"$0\"; exec sleep 30", [parent.path], timeout: .seconds(25)) }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        let stopped = await task.value
        precondition(stopped == .cancelled && clock.now - start < .seconds(3), "\(stopped)")
        dead = await gone(parent)
        precondition(dead, "child survived the cancel")

        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await sh("sleep 30")
        }
        let never = await early.value
        precondition(never == .cancelled, "\(never)")

        // The tool ends but what it started keeps both pipes open.
        start = clock.now
        let held = exited(await sh("sleep 30 & echo $! > \"$0\"; echo done", [grandchild.path]))
        precondition(held.status == 0 && held.output.text == "done\n" && clock.now - start < .seconds(3), "held pipe")
        let text = try String(contentsOf: grandchild, encoding: .utf8)
        if let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 { kill(pid, SIGKILL) }
        dead = await gone(grandchild)
        precondition(dead)
    }
}
