import SwiftUI
import Darwin

struct LocalUpdateButton: View {
    let source: URL
    let version: String
    let busy: () -> Bool
    final class Status: ObservableObject {
        @Published var confirm = false
        @Published var failed = false
    }
    @StateObject private var status = Status()
    var body: some View {
        Button("Rebuild and reopen…") { status.confirm = true }
            .disabled(busy())
            .confirmationDialog("Quit and build " + version + " from your local checkout?", isPresented: $status.confirm) {
                Button("Quit and rebuild") {
                    guard !busy(), launch() else { status.failed = true; return }
                    NSApp.terminate(nil)
                }
            } message: {
                Text("Runs the local build and test scripts in " + source.path + ". Continue only if you trust the checkout. See .build/update.log for errors.")
            }
        if status.failed { Text("Unable to start. Check the local checkout and finish active scans.") }
    }
    private func launch() -> Bool {
        let inApplications = Bundle.main.bundleURL.path == "/Applications/Folder Atlas.app"
        guard inApplications || Bundle.main.bundleURL.resolvingSymlinksInPath().path == source.appendingPathComponent("Folder Atlas.app", isDirectory: true).resolvingSymlinksInPath().path,
              let installed = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
              UpdateResult.check(installed: installed, checkout: source, busy: false) == .newer(version) else { return false }
        for file in [source, source.appendingPathComponent("build.sh"), source.appendingPathComponent("update.sh")] {
            var info = stat()
            guard fstatat(AT_FDCWD, file.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { return false }
        }
        let process = Process()
        process.currentDirectoryURL = source
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", """
            attempt=0
            while [ "$attempt" -lt 30 ]; do
                attempt=$((attempt + 1))
                if ! kill -0 "$1" 2>/dev/null; then
                    mkdir -p .build || exit 1
                    exec /bin/sh ./update.sh "$2" > .build/update.log 2>&1
                fi
                sleep 1
            done
            """, "atlas-update", String(getpid()), inApplications ? "--installed" : "--checkout"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run(); return true } catch { return false }
    }
}
