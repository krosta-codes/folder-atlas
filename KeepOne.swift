import Darwin
import Foundation

/// Nothing may move the last file of a group to the Trash. Plan first, then run the plan.
/// Both steps only read; the single way a file moves is `trashSelection`.

struct KeepFile: Sendable {
    let url: URL
    /// Taken at scan time. Needed to move the file. For similar photos it also shows
    /// whether a file that stays is unchanged, so pass it for every file.
    let ticket: TrashTicket?
}

enum KeepKind: Sendable {
    /// The files had equal content. A file moves only if a file that stays still has the same bytes.
    case identical
    /// The photos look alike. A file moves only if another photo of its group is still there.
    case similar
}

struct KeepRefusal: LocalizedError, Equatable, Sendable {
    let message: String
    var errorDescription: String? { message }
}

private struct FileIdentity: Hashable {
    let device: dev_t
    let file: ino_t
    init(_ info: stat) {
        device = info.st_dev
        file = info.st_ino
    }
    /// Follows symbolic links in folders, so two routes to one file give one identity.
    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        self.init(info)
    }
}

/// Only `planKeepOne` can make one.
struct KeepPlan: Sendable {
    fileprivate struct Move: Sendable {
        let url: URL
        let ticket: TrashTicket
        /// Every group that loses this file. Each one must still keep another.
        let groups: [Int]
    }
    let kind: KeepKind
    fileprivate let groups: [[KeepFile]]
    fileprivate let moves: [Move]
    fileprivate let selectedPaths: Set<Data>
    fileprivate let selectedIdentities: Set<FileIdentity>
    var sources: [URL] { moves.map(\.url) }
}

// Bytes, because String equality treats differently composed names as equal.
private func pathKey(_ url: URL) -> Data { Data(url.path.utf8) }

private func unchanged(_ ticket: TrashTicket) -> Bool {
    (try? validatedTrashMove(ticket, move: { $0 })) != nil
}

/// The identity of a file that can count as the one that stays, or nil.
private func stayingFile(_ file: KeepFile, kind: KeepKind) -> FileIdentity? {
    let url = file.url
    guard url.isFileURL, (url.host ?? "").isEmpty, !url.path.utf8.contains(0),
          !url.pathComponents.contains(where: { [".trash", ".trashes"].contains($0.lowercased()) })
    else { return nil }
    var info = stat()
    var volume = statfs()
    guard fstatat(AT_FDCWD, url.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
          info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(SF_DATALESS) == 0,
          statfs(url.path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
    if kind == .similar {
        guard info.st_size > 0 else { return nil }
        if let ticket = file.ticket {
            guard pathKey(ticket.url) == pathKey(url), unchanged(ticket) else { return nil }
        }
    }
    return FileIdentity(info)
}

func planKeepOne(groups: [[KeepFile]], selected: Set<URL>, kind: KeepKind) -> Result<KeepPlan, KeepRefusal> {
    func refuse(_ message: String) -> Result<KeepPlan, KeepRefusal> { .failure(KeepRefusal(message: message)) }
    guard !selected.isEmpty else { return refuse("Nothing is selected.") }

    let selectedPaths = Set(selected.map(pathKey))
    var tickets: [Data: TrashTicket] = [:]
    var listed = Set<Data>()
    for file in groups.joined() {
        let key = pathKey(file.url)
        listed.insert(key)
        if let ticket = file.ticket, pathKey(ticket.url) == key, tickets[key] == nil { tickets[key] = ticket }
    }
    for url in selected.sorted(by: { $0.path < $1.path }) {
        guard url.isFileURL, listed.contains(pathKey(url)) else {
            return refuse("Nothing moved: a selected file is not part of these results. Scan again.")
        }
        guard tickets[pathKey(url)] != nil else {
            return refuse("Nothing moved: a selected file is protected or cannot be moved. Unselect it.")
        }
    }

    let selectedIdentities = Set(selected.compactMap { FileIdentity($0) })
    var order: [URL] = []
    var planned = Set<Data>()
    var names: [FileIdentity: Data] = [:]
    for (index, group) in groups.enumerated() {
        var loses = false
        for file in group {
            let path = pathKey(file.url)
            let identity = FileIdentity(file.url)
            guard selectedPaths.contains(path) || identity.map(selectedIdentities.contains) == true else { continue }
            loses = true
            guard selectedPaths.contains(path) else { continue }
            // Another spelling of a file already planned is the same move.
            let name = identity.map { names[$0] ?? path } ?? path
            if let identity { names[identity] = name }
            if planned.insert(name).inserted { order.append(file.url) }
        }
        guard loses else { continue }
        let stays = group.contains { file in
            guard !selectedPaths.contains(pathKey(file.url)),
                  let identity = stayingFile(file, kind: kind) else { return false }
            return !selectedIdentities.contains(identity)
        }
        guard stays else {
            return refuse("Nothing moved: group \(index + 1) would have no other \(kind == .identical ? "copy" : "similar photo") left. Keep at least one file in it.")
        }
    }
    // A second pass, so a move knows every group that holds its file under any name.
    let moves = order.map { url -> KeepPlan.Move in
        let identity = FileIdentity(url)
        let holding = groups.indices.filter { index in
            groups[index].contains { file in
                pathKey(file.url) == pathKey(url) || (identity != nil && FileIdentity(file.url) == identity)
            }
        }
        return KeepPlan.Move(url: url, ticket: tickets[pathKey(url)]!, groups: holding)
    }
    return .success(KeepPlan(kind: kind, groups: groups, moves: moves,
                             selectedPaths: selectedPaths, selectedIdentities: selectedIdentities))
}

private let stoppedBeforeMove = KeepRefusal(message: "Not moved: stopped before this file.")

/// Looks at the disk again. Throws unless every group of this file still keeps another one.
private func confirm(_ move: KeepPlan.Move, of plan: KeepPlan) throws {
    try Task.checkCancellation()
    guard unchanged(move.ticket) else {
        try Task.checkCancellation()
        throw KeepRefusal(message: "Kept: this file changed since the scan or is protected.")
    }
    var taken = plan.selectedIdentities
    for other in plan.moves {
        if let identity = FileIdentity(other.url) { taken.insert(identity) }
    }
    let similar = plan.kind == .similar
    for index in move.groups {
        var found = false
        var differs = false
        for file in plan.groups[index] where !plan.selectedPaths.contains(pathKey(file.url)) {
            try Task.checkCancellation()
            guard let identity = stayingFile(file, kind: plan.kind), !taken.contains(identity) else { continue }
            if !similar, try !sameContent(file.url, move.url) {
                differs = true
                continue
            }
            found = true
            break
        }
        guard found else {
            try Task.checkCancellation()
            if similar { throw KeepRefusal(message: "Kept: no other similar photo is left unchanged.") }
            throw KeepRefusal(message: differs ? "Kept: the other copy no longer matches this file."
                                               : "Kept: no other copy is left.")
        }
    }
}

/// Moves the planned files one at a time, checking again directly before each move.
/// Blocking: run it off the main thread. Cancelling the task stops before the next move.
func moveKeepingOne(_ plan: KeepPlan, perform: (TrashTicket) throws -> URL = sendToTrash) -> [TrashOutcome] {
    func refused(_ url: URL, _ refusal: KeepRefusal) -> TrashOutcome {
        TrashOutcome(source: url, destination: nil, failure: refusal.message)
    }
    do {
        return try withoutMaterializing {
            plan.moves.flatMap { move -> [TrashOutcome] in
                if Task.isCancelled { return [refused(move.url, stoppedBeforeMove)] }
                return trashSelection([move.ticket]) { ticket in
                    do {
                        try confirm(move, of: plan)
                        return try perform(ticket)
                    } catch is CancellationError {
                        throw stoppedBeforeMove
                    }
                }
            }
        }
    } catch {
        let refusal = KeepRefusal(message: "Kept: the files could not be checked safely.")
        return plan.moves.map { refused($0.url, refusal) }
    }
}

struct DatedFile: Sendable {
    let url: URL
    let date: Date?
}

enum KeepChoice: Sendable { case newest, oldest }

/// For the "Select all but newest" and "all but oldest" buttons. In each group one dated file
/// stays: the newest or oldest, and among equal dates the one whose path sorts first. A file
/// without a date is never selected, so a group without any date selects nothing.
func selectAllBut(_ keep: KeepChoice, in groups: [[DatedFile]]) -> Set<URL> {
    var selected: [Data: URL] = [:]
    var kept = Set<Data>()
    for group in groups {
        let dated = group.compactMap { file in file.date.map { (url: file.url, date: $0) } }
        let best = dated.min { a, b in
            if a.date != b.date { return keep == .newest ? a.date > b.date : a.date < b.date }
            return pathKey(a.url).lexicographicallyPrecedes(pathKey(b.url))
        }
        guard let best else { continue }
        kept.insert(pathKey(best.url))
        for file in dated { selected[pathKey(file.url)] = file.url }
    }
    // Removed last: a file that stays in one group is not selected through another.
    for key in kept { selected[key] = nil }
    return Set(selected.values)
}

let cloneSpaceNotice = "APFS clones share storage, so you may get back less space than shown."
