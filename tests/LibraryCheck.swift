// sources: Scan.swift Cloud.swift Targeted.swift LibraryReview.swift BrowserCleaning.swift BrowserData.swift AtlasPanel.swift
import Foundation
import Darwin

@main struct LibraryCheck {
    static func main() async throws {
        let home = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }
        func fixture(_ path: String, _ count: Int) throws -> Int64 {
            let item = home.appendingPathComponent(path)
            try fm.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 65, count: count).write(to: item)
            var info = stat()
            precondition(lstat(item.path, &info) == 0)
            return Int64(info.st_blocks) * 512
        }
        let cache = try fixture("Library/Caches/Google/Chrome/Default/Cache/blob", 45056)
        let history = try fixture("Library/Application Support/Google/Chrome/Default/History", 1024)
        _ = try fixture("Library/Application Support/Google/Chrome/Default/Login Data", 50000)
        let browser = try reviewLibrary(kind: "browser", home: home)
        precondition(browser.areas.count == 2 && browser.total == cache + history)
        precondition(browser.areas[0].bytes >= browser.areas[1].bytes)
        let mail = try fixture("Library/Mail/V10/Inbox.mbox/Data/Attachments/01/file", 999)
        let downloads = try fixture("Library/Containers/com.apple.mail/Data/Library/Mail Downloads/item", 1024)
        _ = try fixture("Library/Mail/V10/Inbox.mbox/Data/Messages/message.emlx", 65536)
        let messages = try reviewLibrary(kind: "mail", home: home)
        precondition(messages.areas.count == 2 && messages.total == mail + downloads)
        let model = try fixture(".ollama/models/blobs/model", 33500)
        try fm.createSymbolicLink(at: home.appendingPathComponent(".ollama/models/loop"), withDestinationURL: home)
        let ai = try reviewLibrary(kind: "models", home: home)
        precondition(ai.total == model && ai.areas.first?.files == 1)
        let local = try fixture("Library/CloudStorage/Drive-test/folder/item", 2048)
        let apple = try fixture("Library/Mobile Documents/com~apple~CloudDocs/notes", 33000)
        try fm.createSymbolicLink(at: home.appendingPathComponent("Library/CloudStorage/Other"), withDestinationURL: home)
        let cloud = try reviewLibrary(kind: "cloud", home: home)
        precondition(cloud.total == local + apple && cloud.areas.count == 2)
        precondition(cloud.areas.contains { $0.title == "Drive" })
        let provider = "Library/CloudStorage/GoogleDrive-fixture/"
        let big = try fixture(provider + "folder/movie", 256000)
        for i in 0..<102 { _ = try fixture(provider + "small\(i)", 8192) }
        _ = try fixture(provider + "empty", 0)
        _ = try fixture("Library/CloudStorage/Dropbox-fixture/nested/photo", 64000)
        let providers = try reviewLibrary(kind: "cloud", home: home)
        let top = providers.areas.first { $0.title == "Google Drive" }!.largest
        precondition(top.count == 100 && top[0].bytes == big && top[0].url.lastPathComponent == "movie")
        precondition(top.allSatisfy { $0.isLocal && $0.bytes > 0 })
        precondition(providers.areas.first { $0.title == "Dropbox" }?.largest.first?.url.lastPathComponent == "photo")
        try fm.moveItem(at: top[0].url, to: home.appendingPathComponent("moved"))
        try fm.createSymbolicLink(at: top[0].url, withDestinationURL: top[1].url)
        precondition(!top[0].isLocal)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try reviewLibrary(kind: "cloud", home: home)
        }
        do { _ = try await task.value; fatalError("Expected cancellation") } catch is CancellationError {}
        print("PASS browser, mail, model and cloud metadata, sorting, ignored paths, symlink skipping and cancellation")
    }
}
