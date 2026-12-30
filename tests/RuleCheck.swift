// sources: Rules.swift
import Foundation

@main struct RuleCheck {
    static func main() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let root = URL(fileURLWithPath: "/private/tmp/atlas-synthetic", isDirectory: true)
        func file(_ path: String) -> URL { root.appendingPathComponent(path, isDirectory: false) }
        func reason(_ path: String, _ days: Double) -> String? {
            cleanupReason(file(path), modified: now.addingTimeInterval(-86_400 * days), now: now)
        }
        for (path, threshold) in [("Library/Caches/Example/data.bin", 30.0),
                                  ("Library/Logs/Example/app.LOG", 30),
                                  ("Downloads/Setup.DMG", 60), ("Downloads/Setup.pkg", 60),
                                  ("Temp/example.tmp", 14), ("Library/Caches/a.temp", 14)] {
            precondition(reason(path, threshold) != nil, path)
            precondition(reason(path, threshold - 0.001) == nil)
            precondition(reason(path, -1) == nil)
        }
        for path in ["Library/Keychains/test", "Library/Mobile Documents/logs/x.log", ".ssh/x",
                     "Library/CloudStorage/Downloads/a.dmg", "My.App/Contents/file",
                     "photos.photoslibrary/library", "Library/Caches/q.sqlite", "Dropbox (Work)/a",
                     "OneDrive - Work/b", "Google Drive/logs/test.log", "Documents/certificate.pem",
                     "Library/Caches/.hidden", "example.bundle/a", "x/.git/config", "System/example"] {
            precondition(!reviewAllowed(file(path)), path)
            precondition(reason(path, 365) == nil)
        }
        for path in ["/System/Library/Caches/a", "/Library/Logs/a.log", "/etc/hosts", "/usr/bin/file"] {
            precondition(!reviewAllowed(URL(fileURLWithPath: path, isDirectory: false)))
        }
        precondition(!reviewAllowed(URL(string: "https://example.invalid/a")!))
        for path in ["Documents/photos.jpg", "Documents/x.log", "Downloads/keep.zip",
                     "Library/Caches/Homebrew/downloads/bottle", "Archive/image.dmg", "Downloads/keep/backup.dmg", "Documents/test.tmp"] {
            precondition(reviewAllowed(file(path)), path)
            precondition(reason(path, 365) == nil)
        }
        print("PASS review exclusions, age boundaries and cleanup categories")
    }
}
