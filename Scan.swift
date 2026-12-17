import Foundation
import Darwin

struct Entry: Identifiable, Sendable {
    let url: URL
    let folder: Bool
    var bytes: Int64 = 0
    var allocated: Int64 = 0
    var id: URL { url }
}

struct Report: Sendable {
    var rows: [Entry] = []
    var skipped = 0
    var files = 0
    var hardLinks = 0
    var unknownAllocated = 0
    var largest: [Entry] = []
    var total: Int64 { rows.reduce(0) { $0 + $1.bytes } }
    var allocated: Int64 { rows.reduce(0) { $0 + $1.allocated } }
}

private struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t
}

private func precedes(_ a: Entry, _ b: Entry) -> Bool {
    a.bytes == b.bytes ? a.url.path < b.url.path : a.bytes > b.bytes
}

// Open each directory relative to its parent without following replacement links.
private func openDirectory(_ parent: Int32, _ name: String) throws -> UnsafeMutablePointer<DIR> {
    let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    guard let directory = fdopendir(descriptor) else {
        let error = errno
        close(descriptor)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
    }
    return directory
}

struct DirectoryScope {
    private var device: dev_t?
    private var seen = Set<FileIdentity>()
    mutating func enter(device: dev_t, inode: ino_t) -> Bool {
        if self.device == nil { self.device = device }
        return self.device == device && seen.insert(FileIdentity(device: device, inode: inode)).inserted
    }
}

func measure(_ root: URL, include: ((URL) -> Bool)? = nil,
             visitFile: ((URL, stat) throws -> Void)? = nil, didMeasure: ((Int) -> Void)? = nil) throws -> Report {
    var scope = DirectoryScope()
    try Task.checkCancellation()
    guard root.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
    var report = Report()
    var linked = Set<FileIdentity>()

    func visit(_ directory: UnsafeMutablePointer<DIR>, at url: URL, rowIndex: Int?) throws {
        defer { closedir(directory) }
        let fd = dirfd(directory)
        var current = stat()
        guard fstat(fd, &current) == 0 else {
            if rowIndex == nil { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            report.skipped += 1
            return
        }
        guard scope.enter(device: current.st_dev, inode: current.st_ino) else {
            report.skipped += 1
            return
        }
        var names: [String] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(directory) else {
                if errno != 0 { report.skipped += 1 }
                break
            }
            let name = withUnsafeBytes(of: item.pointee.d_name) {
                String(validating: $0.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
            }
            guard let name else { report.skipped += 1; continue }
            if name != "." && name != ".." { names.append(name) }
        }

        // Stable traversal assigns shared inodes to the same row on every scan.
        for name in names.sorted() {
            try Task.checkCancellation()
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                report.skipped += 1
                continue
            }
            let kind = info.st_mode & S_IFMT
            let folder = kind == S_IFDIR
            guard folder || kind == S_IFREG else { report.skipped += 1; continue }
            let child = url.appendingPathComponent(name, isDirectory: folder)
            if let include, !include(child) {
                report.skipped += 1
                continue
            }
            let index = rowIndex ?? report.rows.count
            if rowIndex == nil { report.rows.append(Entry(url: child, folder: folder)) }
            if folder {
                guard let next = try? openDirectory(fd, name) else {
                    report.skipped += 1
                    continue
                }
                try visit(next, at: child, rowIndex: index)
                continue
            }
            if info.st_nlink > 1 {
                let key = FileIdentity(device: info.st_dev, inode: info.st_ino)
                guard linked.insert(key).inserted else { report.hardLinks += 1; continue }
            }
            let bytes = Int64(info.st_size)
            // Block accounting is an estimate on shared and compressed volumes.
            let blocks = Int64(info.st_blocks)
            let allocated = blocks >= 0 ? blocks * 512 : 0
            if blocks < 0 { report.unknownAllocated += 1 }
            report.rows[index].bytes += bytes
            report.rows[index].allocated += allocated
            report.files += 1
            try visitFile?(child, info)
            didMeasure?(report.files)
            let file = Entry(url: child, folder: false, bytes: bytes, allocated: allocated)
            if report.largest.count == 100, let last = report.largest.last {
                if !precedes(file, last) { continue }
                report.largest.removeLast()
            }
            let position = report.largest.firstIndex { precedes(file, $0) } ?? report.largest.count
            report.largest.insert(file, at: position)
        }
    }

    try visit(openDirectory(AT_FDCWD, root.path), at: root, rowIndex: nil)
    report.rows.sort(by: precedes)
    try Task.checkCancellation()
    return report
}
