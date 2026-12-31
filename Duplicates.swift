import Foundation
import Darwin
import CryptoKit

private let comparedHashes: NSCache<NSString, NSData> = {
    let cache = NSCache<NSString, NSData>()
    cache.countLimit = 50000
    return cache
}()

private struct Candidate {
    let url: URL
    let snapshot: stat

    init?(_ url: URL) {
        guard url.isFileURL, (url.host ?? "").isEmpty, !url.path.utf8.contains(0) else { return nil }
        var info = stat()
        var volume = statfs()
        guard fstatat(AT_FDCWD, url.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(SF_DATALESS) == 0,
              statfs(url.path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        self.url = url
        snapshot = info
    }

    func matches(_ s: stat) -> Bool {
        s.st_dev == snapshot.st_dev && s.st_ino == snapshot.st_ino &&
        s.st_size == snapshot.st_size && s.st_flags & UInt32(SF_DATALESS) == 0 &&
        s.st_mtimespec.tv_sec == snapshot.st_mtimespec.tv_sec &&
        s.st_mtimespec.tv_nsec == snapshot.st_mtimespec.tv_nsec &&
        s.st_ctimespec.tv_sec == snapshot.st_ctimespec.tv_sec &&
        s.st_ctimespec.tv_nsec == snapshot.st_ctimespec.tv_nsec
    }

    func current() -> Bool {
        var info = stat()
        return fstatat(AT_FDCWD, url.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 && matches(info)
    }

    func checked<T>(_ body: (Int32) throws -> T?) throws -> T? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, matches(info) else { return nil }
        let value = try body(fd)
        guard fstat(fd, &info) == 0, matches(info), current() else { return nil }
        return value
    }

    func digest(onHit: () -> Void) throws -> Data? {
        let s = snapshot
        let key = "\(s.st_dev):\(s.st_ino):\(s.st_size):\(s.st_mtimespec.tv_sec):\(s.st_mtimespec.tv_nsec):\(s.st_ctimespec.tv_sec):\(s.st_ctimespec.tv_nsec):\(s.st_gen)" as NSString
        return try checked { fd in
            if let cached = comparedHashes.object(forKey: key) {
                onHit()
                return cached as Data
            }
            var hasher = SHA256()
            var bytes = [UInt8](repeating: 0, count: 131072)
            var remaining = snapshot.st_size
            while remaining > 0 {
                try Task.checkCancellation()
                let n = read(fd, &bytes, min(bytes.count, Int(remaining)))
                guard n > 0 else { return nil }
                bytes.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<n])) }
                remaining -= off_t(n)
            }
            let result = Data(hasher.finalize())
            if current() { comparedHashes.setObject(result as NSData, forKey: key) }
            return result
        }
    }

    func equal(to other: Candidate) throws -> Bool {
        let result: Bool? = try checked { lhs in
            try other.checked { rhs in
                var a = [UInt8](repeating: 0, count: 131072)
                var b = a
                var remaining = snapshot.st_size
                while remaining > 0 {
                    try Task.checkCancellation()
                    let n = min(a.count, Int(remaining))
                    guard read(lhs, &a, n) == n, read(rhs, &b, n) == n,
                          a[..<n].elementsEqual(b[..<n]) else { return false }
                    remaining -= off_t(n)
                }
                return true
            }
        }
        return result == true
    }
}

// Synchronous so the no-materialization policy stays on this thread throughout.
func withoutMaterializing<T>(_ body: () throws -> T) throws -> T {
    let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
    let old = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
    guard old >= 0, setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
    else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, old) }
    return try body()
}

/// Reads both files completely, never from the hash cache. False when either one is not a
/// readable local file, or changes while it is read. Two names of one file also compare equal.
func sameContent(_ first: URL, _ second: URL) throws -> Bool {
    try withoutMaterializing {
        try Task.checkCancellation()
        guard let a = Candidate(first), let b = Candidate(second),
              a.snapshot.st_size == b.snapshot.st_size else { return false }
        return try a.equal(to: b)
    }
}

func findDuplicates(_ files: [URL], onHit: () -> Void = {}) throws -> [[URL]] {
    try withoutMaterializing { try duplicateGroups(files, onHit: onHit) }
}

private func duplicateGroups(_ files: [URL], onHit: () -> Void) throws -> [[URL]] {
    try Task.checkCancellation()
    var sizes: [off_t: [Candidate]] = [:]
    var identities = Set<String>()
    for url in files {
        try Task.checkCancellation()
        guard let item = Candidate(url),
              identities.insert("\(item.snapshot.st_dev):\(item.snapshot.st_ino)").inserted else { continue }
        sizes[item.snapshot.st_size, default: []].append(item)
    }
    var groups: [[URL]] = []
    for size in sizes.keys.sorted(by: >) {
        guard let bucket = sizes[size], bucket.count > 1 else { continue }
        var digests: [Data: [Candidate]] = [:]
        for item in bucket {
            try Task.checkCancellation()
            if let key = try item.digest(onHit: onHit) { digests[key, default: []].append(item) }
        }
        var matches: [[URL]] = []
        for items in digests.values where items.count > 1 {
            var verified: [[Candidate]] = []
            for item in items {
                try Task.checkCancellation()
                if let index = try verified.firstIndex(where: { try item.equal(to: $0[0]) }) {
                    verified[index].append(item)
                } else if item.current() {
                    verified.append([item])
                }
            }
            for group in verified where group.count > 1 {
                let paths = try group.compactMap { item -> URL? in
                    try Task.checkCancellation()
                    return item.current() ? item.url : nil
                }
                if paths.count > 1 { matches.append(paths.sorted { $0.path < $1.path }) }
            }
        }
        groups += matches.sorted { $0[0].path < $1[0].path }
    }
    try Task.checkCancellation()
    return groups
}
