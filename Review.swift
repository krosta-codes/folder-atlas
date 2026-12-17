import Foundation
import Darwin

struct Finding: Identifiable, Sendable {
    let url: URL
    let bytes: Int64
    let reason: String
    let ticket: TrashTicket?
    var id: URL { url }
}
struct ReviewReport: Sendable {
    var items: [Finding] = []
    var checked = 0
    var skipped = 0
    var groups = 0
}

func review(_ root: URL, duplicates: Bool) throws -> ReviewReport {
    guard reviewAllowed(root) else { throw ReviewError.location }
    let now = Date()
    var result = ReviewReport()
    var sizes = [URL: Int64]()
    let scan = try measure(root, include: reviewAllowed, visitFile: { url, info in
        guard info.st_nlink == 1, info.st_uid == geteuid(), info.st_size > 0,
              info.st_flags & UInt32(SF_DATALESS) == 0 else {
            result.skipped += 1
            return
        }
        result.checked += 1
        if duplicates {
            sizes[url] = info.st_size
        } else {
            let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
            guard let reason = cleanupReason(url, modified: modified, now: now) else { return }
            result.items.append(Finding(url: url, bytes: info.st_size, reason: reason,
                                        ticket: TrashTicket(url: url, info: info)))
        }
    })
    result.skipped += scan.skipped + scan.hardLinks
    if duplicates {
        let groups = try findDuplicates(Array(sizes.keys)).filter { $0.count > 1 }.sorted {
            let a = sizes[$0[0], default: 0], b = sizes[$1[0], default: 0]
            return a == b ? $0[0].path < $1[0].path : a > b
        }
        for group in groups {
            try Task.checkCancellation()
            result.groups += 1
            for file in group {
                result.items.append(Finding(url: file, bytes: sizes[file, default: 0],
                    reason: "Group \(result.groups) · \(group.count) identical files", ticket: nil))
            }
        }
    } else {
        result.items.sort { $0.bytes == $1.bytes ? $0.url.path < $1.url.path : $0.bytes > $1.bytes }
    }
    try Task.checkCancellation()
    return result
}
enum ReviewError: LocalizedError {
    case location
    var errorDescription: String? {
        "This location is excluded from review. Choose a local folder like Downloads, Library/Caches or Library/Logs."
    }
}
