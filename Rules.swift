import Foundation

private let protectedNames: Set<String> = [
    "system", "applications", "keychains", "passwords", "credentials", "secrets",
    "mail", "messages", "backups.backupdb", "mobile documents", "cloudstorage",
    "icloud drive", "icloud", "box", "nextcloud", "owncloud", "application support",
    "containers", "group containers", "preferences", "node_modules", "id_rsa", "id_ed25519"
]
private let protectedExtensions: Set<String> = [
    "app", "appex", "xpc", "bundle", "plugin", "framework", "kext", "component",
    "photoslibrary", "photolibrary", "musiclibrary", "imovielibrary", "fcpbundle",
    "sparsebundle", "backupbundle", "timemachine", "vmwarevm", "pvm", "rtfd",
    "pages", "numbers", "key", "xcodeproj", "xcworkspace", "playground",
    "pkg", "mpkg", "keychain", "keychain-db", "pem", "p12", "pfx", "kdbx", "sqlite", "db"
]
private let homeRoot = FileManager.default.homeDirectoryForCurrentUser.pathComponents
private let tempRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().pathComponents

// File candidate filter. Traversal and action code must independently enforce
// regular files, link safety and identity at the time of access.
func reviewAllowed(_ url: URL) -> Bool {
    guard url.isFileURL, !url.path.utf8.contains(0), url.query == nil, url.fragment == nil, (url.host ?? "").isEmpty else { return false }
    let parts = url.pathComponents
    guard !parts.contains(where: { $0.hasPrefix(".") }) else { return false }
    let offset: Int
    if parts.starts(with: homeRoot) { offset = homeRoot.count }
    else if parts.starts(with: ["/", "private", "tmp"]) { offset = 3 }
    else if parts.starts(with: tempRoot) { offset = tempRoot.count }
    else if parts.starts(with: ["/", "Volumes"]), parts.count > 3 {
        guard !["system","library","applications","usr","private","users","bin","sbin","etc","var","opt","dev","cores","volumes"].contains(parts[3].lowercased()) else { return false }
        let volume = URL(fileURLWithPath: "/Volumes", isDirectory: true)
            .appendingPathComponent(parts[2], isDirectory: true)
        guard (try? volume.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else { return false }
        offset = 2
    } else { return false }
    guard parts.count > offset else { return false }
    let names = parts.dropFirst(offset).map { $0.lowercased() }
    for (index, name) in names.enumerated() {
        let ext = (name as NSString).pathExtension
        if protectedNames.contains(name) { return false }
        let installer = ["pkg", "mpkg"].contains(ext) && index == names.count - 1 && !url.hasDirectoryPath
        if !installer && protectedExtensions.contains(ext) { return false }
        if ["dropbox", "onedrive", "google drive", "googledrive", "icloud drive"].contains(where: name.hasPrefix) { return false }
        if name == "library" {
            guard index + 1 < names.count, ["caches", "logs"].contains(names[index + 1]) else { return false }
        }
    }
    return true
}

func cleanupReason(_ url: URL, modified: Date, now: Date) -> String? {
    guard reviewAllowed(url), !url.hasDirectoryPath else { return nil }
    let folders = url.pathComponents.dropLast().map { $0.lowercased() }
    let ext = url.pathExtension.lowercased()
    if zip(folders, folders.dropFirst()).contains(where: { $0 == "caches" && $1 == "homebrew" }) { return nil }
    let age = now.timeIntervalSince(modified) / 86_400
    let cache = zip(folders, folders.dropFirst()).contains { $0 == "library" && $1 == "caches" }
    if age >= 14, ["tmp", "temp"].contains(ext),
       cache || folders.contains("temp") || folders.contains("temporary items") {
        return "Temporary file unchanged for at least 14 days"
    }
    if age >= 30, ext == "log", folders.contains("logs") {
        return "Log unchanged for at least 30 days"
    }
    if age >= 30, cache {
        return "Library cache file unchanged for at least 30 days"
    }
    if age >= 60, folders.last == "downloads", ["dmg", "pkg", "mpkg"].contains(ext) {
        return "Downloaded disk image or installer unchanged for at least 60 days"
    }
    return nil
}
