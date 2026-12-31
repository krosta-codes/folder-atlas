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
    /// Seconds since 1970 from the scan's stat. 0 means unknown.
    var modified = 0
    var accessed = 0
    var id: URL { url }
    /// The later of the two dates, which the age filter judges by.
    var lastTouch: (opened: Bool, seconds: Int) { (accessed > modified, max(accessed, modified)) }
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

struct FolderRow: Sendable {
    let name: String
    let folder: Bool
    let bytes: Int64
    let allocated: Int64
}

struct FolderNode: Sendable {
    let bytes: Int64
    let allocated: Int64
    let files: Int
    /// Items with measured bytes, including those too small to keep in rows.
    let items: Int
    let rows: [FolderRow]

    init(_ sum: FolderSum, _ children: [FolderRow]) {
        bytes = sum.bytes
        allocated = sum.allocated
        files = sum.files
        items = children.count
        // The map draws the largest items. Leaving out the rest keeps a full disk small in memory.
        rows = Array(children.filter { $0.bytes >= sum.bytes / 1000 || $0.allocated >= sum.allocated / 1000 }
            .sorted { max($0.bytes, $0.allocated) == max($1.bytes, $1.allocated) ? $0.name < $1.name : max($0.bytes, $0.allocated) > max($1.bytes, $1.allocated) }
            .prefix(40))
    }

    func entries(in folder: URL) -> [Entry] {
        rows.map { Entry(url: folder.appendingPathComponent($0.name, isDirectory: $0.folder), folder: $0.folder, bytes: $0.bytes, allocated: $0.allocated) }
    }
}

struct FolderSum {
    var bytes: Int64 = 0
    var allocated: Int64 = 0
    var files = 0
}

/// Folder sizes from one scan, kept in memory so the map can move between levels without scanning again.
struct FolderIndex: Sendable {
    static let floor: Int64 = 10_000_000
    let root: URL
    var nodes: [String: FolderNode] = [:]
    func node(_ url: URL) -> FolderNode? { nodes[url.path] }

    /// Folders from the scanned root down to the given one.
    func trail(to url: URL) -> [URL] {
        var path = [url]
        while let first = path.first, first.path != root.path, first.path != "/" {
            path.insert(first.deletingLastPathComponent(), at: 0)
        }
        return path.first?.path == root.path ? path : [root]
    }
}

struct Report: Sendable {
    var folders: FolderIndex?
    var unreadable = 0
    var rows: [Entry] = []
    var skipped = 0
    var files = 0
    var hardLinks = 0
    var unknownAllocated = 0
    var largest: [Entry] = []
    /// The largest files neither modified nor opened for a year. Kept apart: most are too small for `largest`.
    var untouched: [Entry] = []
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

private func keepLargest(_ file: Entry, in list: inout [Entry]) {
    if list.count == 100, let last = list.last {
        if !precedes(file, last) { return }
        list.removeLast()
    }
    let position = list.firstIndex { precedes(file, $0) } ?? list.count
    list.insert(file, at: position)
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

func measure(_ root: URL, systemScan: Bool = false, indexFrom: Int64? = nil,
             progress: ((ScanProgress) -> Void)? = nil, include: ((URL) -> Bool)? = nil,
             visitFile: ((URL, stat) throws -> Void)? = nil, didMeasure: ((Int) -> Void)? = nil,
             now: Date = Date()) throws -> Report {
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
    let yearAgo = Int(now.timeIntervalSince1970) - 365 * 86_400

    var folders = FolderIndex(root: root)

    @discardableResult
    func visit(_ directory: UnsafeMutablePointer<DIR>, at url: URL, rowIndex: Int?) throws -> FolderSum {
        defer { closedir(directory) }
        var sum = FolderSum()
        var children: [FolderRow] = []
        let fd = dirfd(directory)
        var current = stat()
        guard fstat(fd, &current) == 0 else {
            report.unreadable += 1
            if rowIndex == nil { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            report.skipped += 1
            return sum
        }
        guard scope.enter(device: current.st_dev, inode: current.st_ino) else {
            report.skipped += 1
            return sum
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
            if rowIndex == nil {
                report.rows.append(Entry(url: child, folder: folder, modified: folder ? 0 : info.st_mtimespec.tv_sec,
                                         accessed: folder ? 0 : info.st_atimespec.tv_sec))
            }
            if folder {
                guard let next = try? openDirectory(fd, name) else {
                    report.unreadable += 1
                    report.skipped += 1
                    continue
                }
                let inner = try visit(next, at: child, rowIndex: index)
                sum.bytes += inner.bytes
                sum.allocated += inner.allocated
                sum.files += inner.files
                if indexFrom != nil && (inner.bytes > 0 || inner.allocated > 0) {
                    children.append(FolderRow(name: name, folder: true, bytes: inner.bytes, allocated: inner.allocated))
                }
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
            sum.bytes += bytes
            sum.allocated += allocated
            sum.files += 1
            if indexFrom != nil && (bytes > 0 || allocated > 0) {
                children.append(FolderRow(name: name, folder: false, bytes: bytes, allocated: allocated))
            }
            report.files += 1
            live.files += 1
            live.bytes += bytes
            if live.files == 1 || live.files % 64 == 0 { publish(url) }
            try visitFile?(child, info)
            didMeasure?(report.files)
            let modified = info.st_mtimespec.tv_sec, accessed = info.st_atimespec.tv_sec
            let file = Entry(url: child, folder: false, bytes: bytes, allocated: allocated, modified: modified, accessed: accessed)
            keepLargest(file, in: &report.largest)
            // A missing or future date is no proof of age.
            if modified > 0 && accessed > 0 && modified <= yearAgo && accessed <= yearAgo {
                keepLargest(file, in: &report.untouched)
            }
        }
        if let indexFrom, rowIndex == nil || max(sum.bytes, sum.allocated) >= indexFrom {
            folders.nodes[url.path] = FolderNode(sum, children)
        }
        return sum
    }

    try visit(openDirectory(AT_FDCWD, root.path), at: root, rowIndex: nil)
    if indexFrom != nil { report.folders = folders }
    report.rows.sort(by: precedes)
    try Task.checkCancellation()
    publish(root, force: true)
    return report
}
