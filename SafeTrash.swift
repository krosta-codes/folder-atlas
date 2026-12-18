import Darwin
import Foundation

private enum TrashError: LocalizedError {
    case unsafe, missingReceipt
    var errorDescription: String? {
        switch self {
        case .unsafe: return "File changed or is protected. Rescan before trying again."
        case .missingReceipt: return "The move completed without a destination. Check Trash and rescan."
        }
    }
}

struct TrashTicket: Sendable {
    let url: URL
    private let snapshot: stat
    init?(url: URL, info: stat) {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | UF_HIDDEN | SF_DATALESS) == 0,
              !url.hasDirectoryPath, reviewAllowed(url) else { return nil }
        self.url = url
        snapshot = info
    }

    fileprivate func matches(_ now: stat) -> Bool {
        guard TrashTicket(url: url, info: now) != nil else { return false }
        func equal(_ a: timespec, _ b: timespec) -> Bool {
            a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec
        }
        return now.st_dev == snapshot.st_dev && now.st_ino == snapshot.st_ino &&
            now.st_size == snapshot.st_size && now.st_mode == snapshot.st_mode &&
            now.st_flags == snapshot.st_flags && now.st_uid == snapshot.st_uid &&
            equal(now.st_mtimespec, snapshot.st_mtimespec) &&
            equal(now.st_ctimespec, snapshot.st_ctimespec) &&
            equal(now.st_birthtimespec, snapshot.st_birthtimespec)
    }
}

// Recheck the whole path immediately before handing it to the path-based Trash API.
// This cannot make a concurrent rename during FileManager's operation atomic.
func validatedTrashMove(_ ticket: TrashTicket, move: (URL) throws -> URL) throws -> URL {
    try Task.checkCancellation()
    let fd = open(ticket.url.path, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw TrashError.unsafe }
    defer { close(fd) }
    var now = stat()
    guard fstat(fd, &now) == 0, ticket.matches(now) else { throw TrashError.unsafe }
    return try move(ticket.url)
}

func sendToTrash(_ ticket: TrashTicket) throws -> URL {
    try validatedTrashMove(ticket) { source in
        var receipt: NSURL?
        try FileManager.default.trashItem(at: source, resultingItemURL: &receipt)
        guard let receipt else { throw TrashError.missingReceipt }
        return receipt as URL
    }
}

struct TrashOutcome: Identifiable, Sendable {
    let source: URL
    let destination: URL?
    let failure: String?
    var id: URL { source }
}

func trashSelection(_ tickets: [TrashTicket], perform: (TrashTicket) throws -> URL = sendToTrash) -> [TrashOutcome] {
    var seen = Set<URL>()
    return tickets.compactMap { ticket in
        guard seen.insert(ticket.url).inserted else { return nil }
        do {
            try Task.checkCancellation()
            return TrashOutcome(source: ticket.url, destination: try perform(ticket), failure: nil)
        } catch {
            return TrashOutcome(source: ticket.url, destination: nil, failure: error.localizedDescription)
        }
    }
}
