import InterfaceStudio
import SwiftUI
import AppKit
import Darwin

struct DeveloperStore: Identifiable, Sendable {
    let name: String
    let url: URL
    let advice: String
    let allocated: Int64?
    let unreadable: Int
    let canReview: Bool
    var id: URL { url }
}

func developerStores(home: URL) throws -> [DeveloperStore] {
    let roots = [
        ("Xcode caches", "Library/Caches/com.apple.dt.Xcode", "Quit Xcode before reviewing older cache files.", true),
        ("Xcode derived data", "Library/Developer/Xcode/DerivedData", "Inspect builds in Xcode Settings under Locations. Rebuilding takes time.", false),
        ("npm", ".npm/_cacache", "Run npm cache verify in Terminal to check integrity and collect unused data.", false),
        ("Homebrew", "Library/Caches/Homebrew", "Preview unused downloads in Terminal with brew cleanup --dry-run.", false),
        ("Docker Desktop", "Library/Containers/com.docker.docker/Data/vms", "Includes active volumes, images and containers. Review usage with docker system df.", false)
    ]
    return try roots.map { name, path, advice, canReview in
        try Task.checkCancellation()
        let url = home.appendingPathComponent(path, isDirectory: true)
        var info = stat()
        var scan: Report?
        if fstatat(AT_FDCWD, url.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
           info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
           info.st_flags & UInt32(SF_DATALESS) == 0 {
            scan = try? measure(url)
        }
        try Task.checkCancellation()
        return DeveloperStore(name: name, url: url, advice: advice, allocated: scan?.allocated,
                              unreadable: scan?.unreadable ?? 0, canReview: canReview)
    }
}

@MainActor private final class DeveloperModel: ObservableObject {
    @Published var stores = [DeveloperStore]()
    @Published var job: Task<[DeveloperStore], Error>?
    @Published var confirm = false
    @Published var active: DeveloperCommand?
    @Published var feedback: String?
    @Published var commandJob: Task<Void, Never>?

    func perform(_ command: DeveloperCommand, confirmed: Bool = false) {
        guard commandJob == nil, job == nil else { return }
        if command == .npm && !confirmed { confirm = true; return }
        active = command
        feedback = nil
        commandJob = Task {
            feedback = await command.execute(confirmed: confirmed)
            commandJob = nil
        }
    }

    func run() {
        guard job == nil, commandJob == nil else { return }
        active = nil
        let work = Task.detached(priority: .utility) {
            try developerStores(home: FileManager.default.homeDirectoryForCurrentUser)
        }
        job = work
        Task {
            defer { job = nil }
            if let result = try? await work.value { stores = result }
        }
    }
}

struct DeveloperPane: View {
    @StateObject private var model = DeveloperModel()
    var reviewCaches: ((URL) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Developer storage", systemImage: "hammer.fill").font(.title2.bold()).studioElement("developer.title", "Developer storage")
                Spacer()
                if let job = model.job {
                    ProgressView().controlSize(.small)
                    Button("Stop") { job.cancel() }
                } else if let task = model.commandJob {
                    ProgressView().controlSize(.small)
                    Button("Stop") { task.cancel() }
                } else {
                    Button("Measure storage") { model.run() }.buttonStyle(.borderedProminent).studioElement("developer.measure", "Measure storage")
                }
            }
            Text("Check Xcode, npm, Homebrew and Docker Desktop in their default locations. Allocated space includes active data. Use each tool to manage its own stores.").foregroundStyle(.secondary).studioElement("developer.help", "Store guidance")
            ScrollView {
                ForEach(model.stores) { store in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(store.name).font(.headline)
                            Spacer()
                            if let bytes = store.allocated {
                                Text(bytes.formatted(.byteCount(style: .file))).monospacedDigit()
                                Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([store.url]) }
                                if store.canReview, let reviewCaches {
                                    Button("Review caches") { reviewCaches(store.url) }
                                }
                            } else { Text("Missing or unavailable").foregroundStyle(.secondary) }
                        }
                        if store.unreadable > 0 { Text("\(store.unreadable) unreadable entries").foregroundStyle(.orange) }
                        if let command = DeveloperCommand(rawValue: store.name), store.allocated != nil {
                            Button(command.title) { model.perform(command) }.disabled(model.commandJob != nil || model.job != nil)
                            if model.active == command, let text = model.feedback {
                                ScrollView { Text(text).font(.caption.monospaced()).textSelection(.enabled) }.frame(maxHeight: 140)
                            }
                        }
                        Text(store.advice).textSelection(.enabled)
                        Text(store.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }.padding(16).background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
                }
            }
        }.padding(20).onDisappear { model.job?.cancel(); model.commandJob?.cancel() }
        .alert("Allow npm to modify its cache?", isPresented: $model.confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Verify and clean", role: .destructive) { model.perform(.npm, confirmed: true) }
        } message: {
            Text("npm cache verify runs offline and can rewrite indexes and permanently remove unused or corrupt entries in ~/.npm. These changes bypass Trash.")
        }
    }
}

enum DeveloperCommand: String {
    case brew = "Homebrew", npm = "npm", docker = "Docker Desktop"

    var title: String {
        switch self {
        case .brew: return "Preview unused downloads"
        case .npm: return "Verify cache…"
        case .docker: return "Inspect disk usage"
        }
    }

    func arguments(home: URL) -> [String] {
        switch self {
        case .brew: return ["cleanup", "--dry-run"]
        case .npm: return ["cache", "verify", "--offline", "--ignore-scripts", "--cache", home.appendingPathComponent(".npm").path]
        case .docker: return ["--host", "unix://" + home.appendingPathComponent(".docker/run/docker.sock").path, "system", "df"]
        }
    }

    func environment(home: URL) -> [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home.path, "LC_ALL": "C",
         "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ANALYTICS": "1",
         "HOMEBREW_NO_ENV_HINTS": "1", "NPM_CONFIG_UPDATE_NOTIFIER": "false",
         "NPM_CONFIG_USERCONFIG": "/dev/null", "NPM_CONFIG_GLOBALCONFIG": "/var/empty/atlas-npmrc"]
    }

    static func trusted(_ path: String, allowed: (String) -> Bool) -> URL? {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var info = stat()
        guard allowed(url.path), lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_uid == 0 || info.st_uid == geteuid(),
              info.st_mode & 0o6022 == 0, access(url.path, X_OK) == 0 else { return nil }
        return url
    }

    func invocation(home: URL, confirmed: Bool) -> (URL, [String])? {
        let args = arguments(home: home)
        if self == .docker {
            let path = "/Applications/Docker.app/Contents/Resources/bin/docker"
            guard let docker = Self.trusted(path, allowed: { $0 == path }) else { return nil }
            return (docker, args)
        }
        for base in ["/opt/homebrew", "/usr/local"] {
            if self == .brew {
                if let brew = Self.trusted(base + "/bin/brew", allowed: {
                    $0 == base + "/bin/brew" || $0 == base + "/Homebrew/bin/brew"
                }) { return (brew, args) }
            } else if confirmed {
                var info = stat()
                let cache = home.appendingPathComponent(".npm/_cacache")
                guard fstatat(AT_FDCWD, cache.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                      info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { return nil }
                guard let node = Self.trusted(base + "/bin/node", allowed: {
                    $0 == base + "/bin/node" || ($0.hasPrefix(base + "/Cellar/node/") && $0.hasSuffix("/bin/node"))
                }), let cli = Self.trusted(base + "/bin/npm", allowed: {
                    $0 == base + "/lib/node_modules/npm/bin/npm-cli.js" ||
                        ($0.hasPrefix(base + "/Cellar/node/") && $0.hasSuffix("/node_modules/npm/bin/npm-cli.js"))
                }) else { continue }
                return (node, [cli.path] + args)
            }
        }
        return nil
    }

    func execute(confirmed: Bool) async -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let (tool, args) = invocation(home: home, confirmed: confirmed), !Task.isCancelled else {
            return "Cannot verify the tool or its local cache in a supported location."
        }
        let process = Process()
        process.executableURL = tool
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.environment = environment(home: home)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return "Output unavailable." }
        do { try process.run() } catch { return "Could not launch the tool." }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        func drain() {
            for _ in 0..<32 {
                let count = read(fd, &buffer, buffer.count)
                guard count > 0 else { break }
                output.append(contentsOf: buffer.prefix(min(count, 65536 - output.count)))
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while process.isRunning {
            drain()
            if Task.isCancelled || ContinuousClock.now >= deadline {
                if process.isRunning { process.terminate() }
                return "Stopped or exceeded 90 seconds. Any completed cache changes remain."
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        drain()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            return "Tool failed. Check your local installation and permissions. Docker Desktop must be running for disk inspection."
        }
        let result = String(decoding: output, as: UTF8.self)
        return "Completed. Measure storage again for updated sizes.\n" + result + (output.count >= 65536 ? "\nOutput truncated." : "")
    }
}
