import Foundation
import Darwin

struct CloudCopy {
    let url: URL
    private let snapshot: stat
    static func canOffload(ubiquitous: Bool, uploaded: Bool, current: Bool, busy: Bool, conflicts: Bool) -> Bool {
        ubiquitous && uploaded && current && !busy && !conflicts
    }
    init?(_ file: URL) {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        guard file.isFileURL, file.standardizedFileURL.pathComponents.starts(with: root.pathComponents),
              !file.pathComponents.contains(".."), !file.pathComponents.contains(where: { $0.hasPrefix(".") }),
              !file.hasDirectoryPath else { return nil }
        var info = stat()
        guard fstatat(AT_FDCWD, file.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0 else { return nil }
        do {
            var url = file
            url.removeAllCachedResourceValues()
            let state = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey,
                .ubiquitousItemIsUploadingKey, .ubiquitousItemIsDownloadingKey,
                .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemDownloadingStatusKey])
            guard Self.canOffload(ubiquitous: state.isUbiquitousItem == true,
                uploaded: state.ubiquitousItemIsUploaded == true,
                current: state.ubiquitousItemDownloadingStatus == .current,
                busy: state.ubiquitousItemIsUploading != false || state.ubiquitousItemIsDownloading != false,
                conflicts: state.ubiquitousItemHasUnresolvedConflicts != false) else { return nil }
        } catch { return nil }
        self.url = file
        snapshot = info
    }
    func offload() throws {
        guard let fresh = CloudCopy(url), fresh.snapshot.st_dev == snapshot.st_dev,
              fresh.snapshot.st_ino == snapshot.st_ino, fresh.snapshot.st_size == snapshot.st_size,
              fresh.snapshot.st_ctimespec.tv_sec == snapshot.st_ctimespec.tv_sec,
              fresh.snapshot.st_ctimespec.tv_nsec == snapshot.st_ctimespec.tv_nsec
        else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.evictUbiquitousItem(at: url)
    }
}
