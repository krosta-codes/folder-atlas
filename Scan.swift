import Foundation
import Darwin

// Reuse sorted directory listings with subsecond timestamps. Always reopen directories and
// restat each child, since a file edit need not touch the parent timestamp.
private let recentNames: NSCache<NSString, NSArray> = {
    let cache = NSCache<NSString, NSArray>()
    cache.totalCostLimit = 24000000
    cache.countLimit = 24000
    return cache
}()

struct Entry: Identifiable, Sendable {
    let url: URL
    let folder: Bool
    var bytes: Int64 = 0
    var allocated: Int64 = 0
    var id: URL { url }
}

struct ScanProgress: Sendable {
    var files = 0
    var bytes: Int64 = 0
    var location = "Preparing…"
    var unreadable = 0
}

let startupDisk = URL(fileURLWithPath: "/", isDirectory: true)

// Mount trees, virtual devices and the second view of APFS data are outside this scan.
func skipSystemBranch(parent: String, name: String) -> Bool {
    switch parent {
    case "/": return ["Volumes", "dev", "net", "home", "Network", ".vol", "cores"].contains(name)
    case "/System": return name == "Volumes"
    case "/private/var": return name == "vm"
    default: return false
    }
}

struct Report: Sendable {
    var unreadable = 0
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

func measure(_ root: URL, systemScan: Bool = false,
             progress: ((ScanProgress) -> Void)? = nil, include: ((URL) -> Bool)? = nil,
             visitFile: ((URL, stat) throws -> Void)? = nil, didMeasure: ((Int) -> Void)? = nil) throws -> Report {
    var scope = DirectoryScope()
    try Task.checkCancellation()
    guard root.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
    var report = Report()
    let system = systemScan || ["/", "/System", "/private", "/private/var"].contains(root.path)
    var live = ScanProgress()
    var next = ContinuousClock.now
    func publish(_ url: URL, force: Bool = false) {
        guard let progress, force || ContinuousClock.now >= next else { return }
        next = ContinuousClock.now.advanced(by: .milliseconds(160))
        live.location = url.path == "/" ? "Startup disk" : url.lastPathComponent
        live.unreadable = report.unreadable
        progress(live)
    }
    var linked = Set<FileIdentity>()

    func visit(_ directory: UnsafeMutablePointer<DIR>, at url: URL, rowIndex: Int?) throws {
        defer { closedir(directory) }
        let fd = dirfd(directory)
        var current = stat()
        guard fstat(fd, &current) == 0 else {
            report.unreadable += 1
            if rowIndex == nil { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            report.skipped += 1
            return
        }
        guard scope.enter(device: current.st_dev, inode: current.st_ino) else {
            report.skipped += 1
            return
        }
        let branch = system ? String(url.path.dropFirst(systemScan ? root.path.count : 0)) : ""
        let parent = branch.isEmpty ? "/" : branch
        var names: [String] = []
        let key = "\(current.st_dev):\(current.st_ino):\(current.st_gen):\(current.st_mtimespec.tv_sec):\(current.st_mtimespec.tv_nsec):\(current.st_ctimespec.tv_sec):\(current.st_ctimespec.tv_nsec)" as NSString
        let cacheable = include == nil && visitFile == nil && current.st_mtimespec.tv_nsec != 0 && current.st_ctimespec.tv_nsec != 0
        if cacheable, let cached = recentNames.object(forKey: key) as? [String] {
            names = cached
        } else {
            let failures = report.skipped
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let item = readdir(directory) else {
                    if errno != 0 { report.skipped += 1; report.unreadable += 1 }
                    break
                }
                let name = withUnsafeBytes(of: item.pointee.d_name) {
                    String(validating: $0.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
                }
                guard let name else { report.skipped += 1; continue }
                if name != "." && name != ".." { names.append(name) }
            }

            names.sort()
            if cacheable && report.skipped == failures && names.count > 6 && names.count < 8192 {
                recentNames.setObject(names as NSArray, forKey: key, cost: names.reduce(0) { $0 + 80 + $1.utf8.count })
            }
        }

        // Stable traversal assigns shared inodes to the same row on every scan.
        for name in names {
            try Task.checkCancellation()
            if system && skipSystemBranch(parent: parent, name: name) {
                report.skipped += 1
                continue
            }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                report.unreadable += 1
                report.skipped += 1
                continue
            }
            let kind = info.st_mode & S_IFMT
            let folder = kind == S_IFDIR
            guard folder || kind == S_IFREG else { report.skipped += 1; continue }
            if folder && (info.st_dev != current.st_dev || (system && info.st_flags & UInt32(SF_DATALESS) != 0)) {
                report.skipped += 1
                continue
            }
            let child = url.appendingPathComponent(name, isDirectory: folder)
            if let include, !include(child) {
                report.skipped += 1
                continue
            }
            let index = rowIndex ?? report.rows.count
            if rowIndex == nil { report.rows.append(Entry(url: child, folder: folder)) }
            if folder {
                guard let next = try? openDirectory(fd, name) else {
                    report.unreadable += 1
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
            live.files += 1
            live.bytes += bytes
            if live.files == 1 || live.files % 64 == 0 { publish(url) }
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
    publish(root, force: true)
    return report
}
