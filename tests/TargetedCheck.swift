// sources: Scan.swift Targeted.swift
import Foundation

@main struct TargetedCheck {
    static func reject(_ item: TargetFile) {
        do {
            try withTargetFile(item) { _ in fatalError("Unsafe action") }
            fatalError("Expected refusal")
        } catch { }
    }
    static func main() throws {
        let home = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }
        func folder(_ path: String) throws -> URL {
            let value = home.appendingPathComponent(path, isDirectory: true)
            try fm.createDirectory(at: value, withIntermediateDirectories: true)
            return value
        }
        func put(_ path: String, _ size: Int = 123) throws {
            let file = home.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: size).write(to: file)
        }
        for (kind, path) in [("browser","Library/Application Support/Google/Chrome"),
                            ("mail","Library/Mail/V10/Inbox/Attachments"),
                            ("models",".ollama/models"), ("cloud","Library/CloudStorage/Drive"),
                            ("browser","Library/Caches"), ("mail","Library/Mail Downloads/extra")] {
            let bad = try folder(path)
            precondition(TargetScope(kind: kind, root: bad, home: home) == nil)
        }
        let browser = "Library/Caches/Google/Chrome"
        let root = try folder(browser)
        let scope = TargetScope(kind: "browser", root: root, home: home)!
        precondition(!allowsTargetedReview(kind: "browser", root: root))
        try put(browser+"/Default/Cache/data", 555)
        try put(browser+"/Default/Cache/second", 111)
        for excluded in ["History","Network/Cookies","Login Data","Local Storage/cache",
                         ".hidden","a.app/Contents/foo","file.db","ignored.sh"] {
            try put(browser+"/Default/"+excluded)
        }
        try fm.createSymbolicLink(at: root.appendingPathComponent("loop"), withDestinationURL: home)
        let candidates = try targetedFiles(scope)
        precondition(candidates.map(\.bytes) == [555,111])
        var calls = 0
        try withTargetFile(candidates[0]) { url in
            precondition(url.lastPathComponent == "data")
            calls += 1
        }
        precondition(calls == 1 && fm.fileExists(atPath: candidates[0].url.path))
        try Data(count: 555).write(to: candidates[0].url, options: .atomic)
        reject(candidates[0])
        try fm.linkItem(at: candidates[1].url, to: root.appendingPathComponent("hard"))
        reject(candidates[1])
        let fresh = try targetedFiles(scope)
        precondition(fresh.count == 1)
        let replacement = home.appendingPathComponent("renamed", isDirectory: true)
        try fm.moveItem(at: root, to: replacement)
        try fm.createSymbolicLink(at: root, withDestinationURL: replacement)
        reject(fresh[0])
        precondition(TargetScope(kind: "browser", root: root, home: home) == nil)
        let mail = "Library/Containers/com.apple.mail/Data/Library/Mail Downloads"
        let mailRoot = try folder(mail)
        try put(mail+"/id/document.pdf")
        try put(mail+"/id/mail.emlx")
        let downloads = try targetedFiles(TargetScope(kind: "mail", root: mailRoot, home: home)!)
        precondition(downloads.map { $0.url.lastPathComponent } == ["document.pdf"])
        let models = ".lmstudio/models"
        let modelsRoot = try folder(models)
        for name in ["model.gguf","model-00001-of-00002.gguf","mmproj.gguf","weights.bin","model.gguf.part"] {
            try put(models+"/author/repo/"+name)
        }
        let weights = try targetedFiles(TargetScope(kind: "models", root: modelsRoot, home: home)!)
        precondition(weights.map { $0.url.lastPathComponent } == ["model.gguf"])
        try Data(count: 222).write(to: weights[0].url)
        reject(weights[0])
        print("PASS targeted allowlists, ranking, simulated action, changed files, links and replacement roots")
    }
}
