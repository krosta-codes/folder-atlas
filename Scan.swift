import Foundation

struct Entry: Identifiable, Sendable {
    let url: URL
    let folder: Bool
    var bytes: Int64 = 0
    var id: URL { url }
}
struct Report: Sendable {
    var rows: [Entry] = []
    var skipped = 0
    var files = 0
    var total: Int64 { rows.reduce(0) { $0 + $1.bytes } }
}

func measure(_ root: URL) throws -> Report {
    let fm = FileManager.default
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
    let children = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
    var report = Report()
    func add(_ url: URL, to row: inout Entry) throws {
        try Task.checkCancellation()
        guard let info = try? url.resourceValues(forKeys: keys) else {
            report.skipped += 1
            return
        }
        if info.isSymbolicLink == true { report.skipped += 1; return }
        if info.isRegularFile == true, let size = info.fileSize {
            row.bytes += Int64(size)
            report.files += 1
        }
    }
    for child in children {
        try Task.checkCancellation()
        guard let info = try? child.resourceValues(forKeys: keys),
              info.isSymbolicLink == false else { report.skipped += 1; continue }
        var row = Entry(url: child, folder: info.isDirectory == true)
        if row.folder {
            guard let walk = fm.enumerator(at: child, includingPropertiesForKeys: Array(keys),
                                            errorHandler: { _, _ in report.skipped += 1; return true })
            else { report.skipped += 1; continue }
            for case let file as URL in walk { try add(file, to: &row) }
        } else { try add(child, to: &row) }
        report.rows.append(row)
    }
    report.rows.sort { $0.bytes == $1.bytes ? $0.url.path < $1.url.path : $0.bytes > $1.bytes }
    return report
}
