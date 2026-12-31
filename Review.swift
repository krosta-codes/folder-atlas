import Foundation
import Darwin

struct Finding: Identifiable, Sendable {
    let url: URL
    let bytes: Int64
    let reason: String
    /// Nil when the file may not be moved.
    let ticket: TrashTicket?
    /// Set for duplicate matches only: which group, when the file was last changed, why it cannot move.
    var group = 0
    var modified: Date? = nil
    var blocked: String? = nil
    var id: URL { url }
}
struct ReviewReport: Sendable {
    var items: [Finding] = []
    var checked = 0
    var skipped = 0
    var groups = 0
}

func reviewLocations(home: URL, duplicates: Bool) -> [URL] {
    let names = duplicates ? ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music"]
                           : ["Library/Caches", "Library/Logs", "Downloads"]
    return names.map { home.appendingPathComponent($0, isDirectory: true) }
}

func review(_ root: URL, duplicates: Bool, progress: ((ScanProgress) -> Void)? = nil) throws -> ReviewReport {
    let roots = root.path == "/" ? reviewLocations(home: FileManager.default.homeDirectoryForCurrentUser, duplicates: duplicates) : [root]
    return try reviewFolders(roots, duplicates: duplicates, progress: progress)
}

func reviewFolders(_ roots: [URL], duplicates: Bool, progress: ((ScanProgress) -> Void)? = nil) throws -> ReviewReport {
    var bytes: Int64 = 0
    var next = ContinuousClock.now
    var completed = 0
    let now = Date()
    var result = ReviewReport()
    var found: [URL: stat] = [:]
    for root in roots {
        guard reviewAllowed(root) else { throw ReviewError.location }
        try Task.checkCancellation()
        var info = stat()
        guard fstatat(AT_FDCWD, root.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0 else {
            result.skipped += 1
            continue
        }
        do {
            let scan = try measure(root, include: reviewAllowed, visitFile: { url, info in
                // A hard linked duplicate is listed, so it can count as the copy that stays.
                guard duplicates || info.st_nlink == 1, info.st_uid == geteuid(), info.st_size > 0,
                      info.st_flags & UInt32(SF_DATALESS) == 0 else {
                    result.skipped += 1
                    return
                }
                result.checked += 1
                bytes += info.st_size
                if let progress, ContinuousClock.now >= next {
                    next = ContinuousClock.now.advanced(by: .milliseconds(160))
                    progress(ScanProgress(files: result.checked, bytes: bytes, location: root.lastPathComponent))
                }
                if duplicates {
                    found[url] = info
                } else {
                    let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
                    guard let reason = cleanupReason(url, modified: modified, now: now) else { return }
                    result.items.append(Finding(url: url, bytes: info.st_size, reason: reason,
                                                ticket: TrashTicket(url: url, info: info)))
                }
            })
            result.skipped += scan.skipped + scan.hardLinks
            completed += 1
        } catch is CancellationError { throw CancellationError() }
        catch { result.skipped += 1 }
    }
    guard completed > 0 else { throw ReviewError.location }
    progress?(ScanProgress(files: result.checked, bytes: bytes, location: duplicates ? "Comparing file contents" : "Sorting candidates"))
    if duplicates {
        func size(_ url: URL) -> Int64 { found[url].map { Int64($0.st_size) } ?? 0 }
        let groups = try findDuplicates(Array(found.keys)).filter { $0.count > 1 }.sorted {
            let a = size($0[0]), b = size($1[0])
            return a == b ? $0[0].path < $1[0].path : a > b
        }
        for group in groups {
            try Task.checkCancellation()
            result.groups += 1
            for file in group {
                guard let info = found[file] else { continue }
                // From the scan's own stat, so any later change refuses the move.
                let ticket = TrashTicket(url: file, info: info)
                result.items.append(Finding(url: file, bytes: size(file),
                    reason: "Group \(result.groups) · \(group.count) identical files", ticket: ticket,
                    group: result.groups, modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                        + Double(info.st_mtimespec.tv_nsec) / 1e9),
                    blocked: ticket != nil ? nil : info.st_nlink > 1 ? "Hard linked, stays in place" : "Protected, stays in place"))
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
