import SwiftUI
import Security
import UniformTypeIdentifiers
import Darwin

struct ProtectionResult: Sendable {
    let title: String
    let detail: String
    var warning = false
}

enum LocalProtection {
    static func engine() -> URL? {
        // Never consult PATH or the selected folder for a scanner.
        for prefix in ["/opt/homebrew", "/usr/local", "/opt/local"] {
            let path = URL(fileURLWithPath: prefix + "/bin/clamscan").resolvingSymlinksInPath()
            guard path.lastPathComponent == "clamscan",
                  path.path == prefix + "/bin/clamscan" ||
                    (path.path.hasPrefix(prefix + "/Cellar/clamav/") && path.path.hasSuffix("/bin/clamscan")),
                  FileManager.default.isExecutableFile(atPath: path.path) else { continue }
            var info = stat()
            guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == 0 || info.st_uid == geteuid(),
                  info.st_mode & 0o6022 == 0 else { continue }
            return path
        }
        return nil
    }

    static func arguments(_ target: URL) -> [String] {
        ["--recursive=yes", "--follow-dir-symlinks=0", "--follow-file-symlinks=0",
         "--cross-fs=no", "--infected", "--stdout", "--", target.path]
    }

    static func outcome(_ code: Int32, findings: String = "") -> ProtectionResult {
        switch code {
        case 0:
            return ProtectionResult(title: "No detections reported", detail: "ClamAV returned zero. Skipped, encrypted or oversized files may remain unchecked.")
        case 1:
            return ProtectionResult(title: "ClamAV reported a detection", detail: findings.isEmpty ? "Nothing was quarantined or removed." : findings, warning: true)
        default:
            return ProtectionResult(title: "Scan incomplete", detail: "ClamAV returned code \(code). Check its local databases and access to the selected location.", warning: true)
        }
    }

    static func checkSignature(_ url: URL) -> ProtectionResult {
        var code: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard created == errSecSuccess, let code else {
            return ProtectionResult(title: "Cannot read app signature", detail: "Security framework status \(created).", warning: true)
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let result = SecStaticCodeCheckValidity(code, flags, nil)
        guard result == errSecSuccess else {
            return ProtectionResult(title: result == errSecCSUnsigned ? "App is unsigned" : "Could not verify signature",
                                    detail: (SecCopyErrorMessageString(result, nil) as String?) ?? "Security status \(result)", warning: true)
        }
        var values: CFDictionary?
        SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &values)
        let info = values as? [String: Any]
        let team = info?[kSecCodeInfoTeamIdentifier as String] as? String ?? "No team identifier"
        let identifier = info?[kSecCodeInfoIdentifier as String] as? String ?? "No identifier"
        return ProtectionResult(title: "Signature integrity verified", detail: "\(identifier) · \(team)\nThis check can pass for ad hoc signatures. It does not establish safety or notarization.")
    }

    static func scan(_ target: URL, tool: URL) async -> ProtectionResult {
        guard !Task.isCancelled, engine() == tool else {
            return ProtectionResult(title: "Scanner unavailable", detail: "Check the local ClamAV installation.", warning: true)
        }
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments(target)
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            return ProtectionResult(title: "Cannot capture scanner output", detail: "Scan did not start.", warning: true)
        }
        do { try process.run() } catch {
            return ProtectionResult(title: "Cannot start ClamAV", detail: error.localizedDescription, warning: true)
        }
        let start = ContinuousClock.now
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        func drain() {
            for _ in 0..<32 {
                let count = read(fd, &buffer, buffer.count)
                guard count > 0 else { break }
                output.append(contentsOf: buffer.prefix(min(count, 65536 - output.count)))
            }
        }
        while process.isRunning {
            drain()
            if Task.isCancelled || start.duration(to: .now) >= .seconds(900) {
                if process.isRunning { process.terminate() }
                return ProtectionResult(title: Task.isCancelled ? "Scan stopped" : "Scan timed out", detail: "Incomplete after cancellation or the 15-minute limit.", warning: true)
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        drain()
        guard process.terminationReason == .exit else {
            return ProtectionResult(title: "ClamAV was interrupted", detail: "The result is incomplete.", warning: true)
        }
        let findings = String(decoding: output, as: UTF8.self).split(separator: "\n")
            .filter { $0.hasSuffix(" FOUND") }.prefix(10).joined(separator: "\n")
        return outcome(process.terminationStatus, findings: findings.isEmpty ? "" : "Up to 10 reports from scanner output\n" + findings)
    }
}

@MainActor private final class ProtectionModel: ObservableObject {
    @Published var tool = LocalProtection.engine()
    @Published var last: ProtectionResult?
    @Published var name = ""
    @Published var job: Task<Void, Never>?
    private var generation = UUID()

    func choose(signature: Bool) {
        guard job == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = !signature
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        if signature { panel.allowedContentTypes = [.applicationBundle] }
        panel.prompt = signature ? "Verify Signature" : "Scan Locally"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        name = url.lastPathComponent
        guard url.isFileURL,
              let info = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .isUbiquitousItemKey]),
              info.volumeIsLocal == true, info.isSymbolicLink == false, info.isUbiquitousItem != true,
              info.isDirectory == true || info.isRegularFile == true else {
            last = ProtectionResult(title: "Choose a local file or folder", detail: "Network volumes, symbolic links and iCloud items are excluded.", warning: true)
            return
        }
        last = nil
        let token = UUID()
        generation = token
        if signature {
            job = Task {
                // Security.framework is synchronous. Ignore stale results if the pane closes.
                let timeout = Task {
                    do { try await Task.sleep(for: .seconds(120)) } catch { return }
                    if generation == token && job != nil {
                        stop()
                        last = ProtectionResult(title: "Signature check timed out", detail: "macOS may finish the check in the background.", warning: true)
                    }
                }
                defer { timeout.cancel() }
                let result = await Task.detached(priority: .utility) { LocalProtection.checkSignature(url) }.value
                if token == generation { last = result; job = nil }
            }
        } else if let tool {
            job = Task {
                let result = await LocalProtection.scan(url, tool: tool)
                if token == generation { last = result; job = nil }
            }
        }
    }

    func stop() {
        guard let job else { return }
        generation = UUID()
        job.cancel()
        self.job = nil
        last = ProtectionResult(title: "Review stopped", detail: "No complete result. A signature check already in progress may finish in the background.", warning: true)
    }
}

struct ProtectionPane: View {
    @StateObject private var model = ProtectionModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label("Protection", systemImage: "shield.lefthalf.filled").font(.largeTitle.bold())
                Text("Choose what to check. Folder Atlas never quarantines or removes files during these checks.")
                    .foregroundStyle(.secondary)
                card("App signature", symbol: "checkmark.seal", color: .mint,
                     explanation: "Check a Mac app’s signature, sealed resources and nested code using macOS. A valid signature does not rule out malware.") {
                    Button("Choose App…") { model.choose(signature: true) }
                }
                card("Local malware scan", symbol: "doc.text.magnifyingglass", color: .cyan,
                     explanation: "Scan a downloaded file or folder with your installed ClamAV and local definitions. Use only fully downloaded folders. Cloud providers may retrieve placeholders when read.") {
                    if let tool = model.tool {
                        Text(tool.path).font(.caption).textSelection(.enabled)
                        Button("Choose File or Folder…") { model.choose(signature: false) }
                    } else {
                        Text("No eligible ClamAV installation found. A local clamscan executable and definitions are required.")
                            .foregroundStyle(.secondary)
                        Button("Check Again") { model.tool = LocalProtection.engine() }
                    }
                }
                if model.job != nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Checking \(model.name)…").lineLimit(1)
                        Spacer()
                        Button("Stop") { model.stop() }
                    }
                } else if let result = model.last {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.name).foregroundStyle(.secondary)
                        Label(result.title, systemImage: result.warning ? "exclamationmark.triangle" : "info.circle")
                            .font(.headline).foregroundStyle(result.warning ? Color.orange : Color.mint)
                        Text(result.detail).textSelection(.enabled)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
        }.onDisappear { model.stop() }
    }

    private func card<Actions: View>(_ title: String, symbol: String, color: Color, explanation: String,
                                     @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol).font(.title3.bold()).foregroundStyle(color)
            Text(explanation).fixedSize(horizontal: false, vertical: true)
            actions().disabled(model.job != nil)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
    }
}
