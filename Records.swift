import Foundation
import CryptoKit

struct ActivityRecord: Identifiable, Codable, Equatable {
    let id: UUID
    let time: Date
    let kind: String
    let files: Int
    let bytes: Int64
    init(_ kind: String, _ files: Int, _ bytes: Int64) {
        id = UUID()
        time = Date()
        self.kind = kind
        self.files = files
        self.bytes = bytes
    }
}

struct Records {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }
    var history: [ActivityRecord] {
        guard let data = defaults.data(forKey: "activity"),
              let items = try? JSONDecoder().decode([ActivityRecord].self, from: data) else { return [] }
        return items
    }
    func record(_ item: ActivityRecord) {
        guard defaults.object(forKey: "saveActivity") as? Bool != false else { return }
        let items = [item] + history.prefix(99)
        defaults.set(try? JSONEncoder().encode(items), forKey: "activity")
    }
    func clear() {
        defaults.removeObject(forKey: "activity")
        defaults.removeObject(forKey: "categoryVotes")
    }
    static func fingerprint(_ url: URL) -> String {
        Data(SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))).base64EncodedString()
    }
    var ignored: Set<String> { Set(defaults.stringArray(forKey: "ignoredFiles") ?? []) }
    func ignore(_ url: URL) {
        learn(url, delta: -1)
        defaults.set(Array(ignored.union([Self.fingerprint(url)])), forKey: "ignoredFiles")
    }
    func resetIgnored() { defaults.removeObject(forKey: "ignoredFiles") }
}

struct SmartResult: Sendable {
    let storage: Report
    let cleanup: ReviewReport?
    let duplicates: ReviewReport?
    let compared: Bool
}

func smartScan(root: URL, compare: Bool, progress: @escaping @Sendable (String, ScanProgress) -> Void) throws -> SmartResult {
    let storage = try measure(root, indexFrom: FolderIndex.floor, progress: { progress("Mapping storage", $0) })
    func phase(_ duplicates: Bool) throws -> ReviewReport? {
        try Task.checkCancellation()
        let title = duplicates ? "Checking duplicates" : "Finding old files"
        progress(title, ScanProgress())
        do { return try review(root, duplicates: duplicates, progress: { progress(title, $0) }) }
        catch is CancellationError { throw CancellationError() }
        catch { return nil }
    }
    let cleanup = try phase(false)
    let duplicates = compare ? try phase(true) : nil
    try Task.checkCancellation()
    return SmartResult(storage: storage, cleanup: cleanup, duplicates: duplicates, compared: compare)
}

extension ReviewReport {
    func visibleItems(ignoring hashes: Set<String>) -> [Finding] {
        hashes.isEmpty ? items : items.filter { !hashes.contains(Records.fingerprint($0.url)) }
    }
}

extension Records {
    func category(_ url: URL) -> String {
        if url.pathExtension.lowercased() == "log" { return "logs" }
        if url.deletingLastPathComponent().lastPathComponent.lowercased() == "downloads" { return "installers" }
        return "temporary and cache files"
    }
    func learn(_ url: URL, delta: Int) {
        guard defaults.object(forKey: "saveActivity") as? Bool != false else { return }
        var votes = defaults.dictionary(forKey: "categoryVotes") as? [String:Int] ?? [:]
        let label = category(url)
        votes[label] = min(20, max(-20, votes[label, default: 0] + delta))
        defaults.set(votes, forKey: "categoryVotes")
    }
    func recommend(_ report: ReviewReport?) -> String? {
        guard let report else { return nil }
        let votes = defaults.object(forKey: "saveActivity") as? Bool == false ? [:] : defaults.dictionary(forKey: "categoryVotes") as? [String:Int] ?? [:]
        let groups = Dictionary(grouping: report.visibleItems(ignoring: ignored), by: { category($0.url) })
        let candidates = groups.map { (name: $0.key, bytes: $0.value.reduce(Int64.zero) { $0 + $1.bytes }, score: votes[$0.key] ?? 0) }
        guard let best = candidates.filter({ $0.score >= 0 }).max(by: {
            $0.score == $1.score ? $0.bytes < $1.bytes : $0.score < $1.score
        }) else { return nil }
        return "Review \(best.name) · \(best.bytes.formatted(.byteCount(style: .file)))" + (best.score > 0 ? " · Based on past choices" : "")
    }
}
