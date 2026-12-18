import Foundation
import Darwin

struct FileRequest: Sendable {
    let extensions: Set<String>
    let minimum: Int64
    let age: Int
    let name: String
    init(_ input: String) {
        let q = String(input.prefix(200)).lowercased()
        let kinds: [(String, Set<String>)] = [
            ("video", ["mov","mp4","mkv","avi","m4v","webm"]),
            ("photo", ["jpg","jpeg","png","heic","raw","tiff","webp"]),
            ("image", ["jpg","jpeg","png","heic","raw","tiff","webp"]),
            ("audio", ["wav","mp3","aiff","aif","flac","m4a"]),
            ("music", ["wav","mp3","aiff","aif","flac","m4a"]),
            ("pdf", ["pdf"]), ("archive", ["zip","tar","gz","rar","7z"]),
            ("installer", ["dmg","pkg","mpkg"])]
        extensions = kinds.first { q.contains($0.0) }?.1 ?? []
        let size = q.firstMatch(of: #/(\d{1,6})\s*(gb|mb|kb)\b/#)
        minimum = size.map { (Int64($0.1) ?? 0) * ($0.2 == "gb" ? 1_000_000_000 : $0.2 == "mb" ? 1_000_000 : 1000) } ?? (q.contains("large") ? 100_000_000 : 0)
        age = q.firstMatch(of: #/older than (\d{1,5}) days?/#).flatMap { Int($0.1) } ?? (q.contains("old ") ? 90 : 0)
        name = q.components(separatedBy: "named ").dropFirst().first?.trimmingCharacters(in: .whitespaces) ?? (extensions.isEmpty && minimum == 0 && age == 0 ? q : "")
    }
    func search(_ roots: [URL], now: Date = Date()) throws -> [Entry] {
        var items = [Entry]()
        var accessible = false
        for root in roots {
            try Task.checkCancellation()
            do {
                _ = try measure(root, include: { reviewAllowed($0) }, visitFile: { url, info in
                    guard info.st_uid == geteuid(), info.st_flags & UInt32(SF_DATALESS) == 0,
                          info.st_size >= minimum, extensions.isEmpty || extensions.contains(url.pathExtension.lowercased()),
                          age == 0 || Double(info.st_mtimespec.tv_sec) <= now.timeIntervalSince1970 - Double(age * 86400),
                          name.isEmpty || url.lastPathComponent.localizedCaseInsensitiveContains(name) else { return }
                    let row = Entry(url: url, folder: false, bytes: info.st_size)
                    if items.count == 100 && row.bytes <= items.last!.bytes { return }
                    items.insert(row, at: items.firstIndex(where: { $0.bytes < row.bytes }) ?? items.count)
                    if items.count > 100 { items.removeLast() }
                })
                accessible = true
            } catch is CancellationError { throw CancellationError() } catch { continue }
        }
        guard accessible else { throw CocoaError(.fileReadNoPermission) }
        return items
    }
}

struct SchedulePolicy {
    static func due(hours: Int, last: Double, now: Double) -> Bool {
        [24,168].contains(hours) && now - last >= Double(hours * 3600)
    }
    static func warn(free: Int64, threshold: Int, last: Double, now: Double) -> Bool {
        threshold > 0 && free >= 0 && free < Int64(threshold) * 1_000_000_000 && due(hours: 24, last: last, now: now)
    }
}
