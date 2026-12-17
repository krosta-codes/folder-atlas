import SwiftUI
import Darwin

private enum TargetIssue: LocalizedError {
    case unsafe, receipt
    var errorDescription: String? {
        switch self {
        case .unsafe: return "Location protected or changed. Close this review and rescan."
        case .receipt: return "Move completed without a destination. Check Trash and rescan."
        }
    }
}

private struct TargetIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
}

private func targetStat(_ url: URL, folder: Bool) -> stat? {
    var info = stat()
    let blocked = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | SF_DATALESS)
    guard fstatat(AT_FDCWD, url.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
          info.st_uid == geteuid(), info.st_flags & blocked == 0,
          info.st_mode & S_IFMT == (folder ? S_IFDIR : S_IFREG) else { return nil }
    if !folder && (info.st_nlink != 1 || info.st_flags & UInt32(UF_HIDDEN) != 0 ||
                   info.st_mode & 0o7111 != 0 || info.st_size <= 0) { return nil }
    return info
}

private func permittedRoots(_ kind: String) -> [String] {
    switch kind {
    case "browser":
        return ["com.apple.Safari", "Google/Chrome", "Microsoft Edge", "Firefox",
                "BraveSoftware/Brave-Browser", "company.thebrowser.Browser", "Chromium"]
            .map { "Library/Caches/" + $0 }
    case "mail": return ["Library/Containers/com.apple.mail/Data/Library/Mail Downloads", "Library/Mail Downloads"]
    case "models": return [".lmstudio/models", ".cache/lm-studio/models"]
    default: return []
    }
}

struct TargetScope: Sendable {
    let kind: String
    let root: URL
    private let home: URL
    private let chain: [TargetIdentity]

    init?(kind: String, root: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        guard root.isFileURL, (root.host ?? "").isEmpty, root.query == nil, root.fragment == nil,
              root.hasDirectoryPath, !root.path.utf8.contains(0),
              let approved = permittedRoots(kind).first(where: {
                  home.appendingPathComponent($0, isDirectory: true).path.utf8.elementsEqual(root.path.utf8)
              }), let first = targetStat(home, folder: true) else { return nil }
        var volume = statfs()
        guard statfs(home.path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        var path = home
        var ids = [TargetIdentity(first)]
        for segment in approved.split(separator: "/") {
            path.appendPathComponent(String(segment), isDirectory: true)
            guard let s = targetStat(path, folder: true), s.st_dev == first.st_dev else { return nil }
            ids.append(TargetIdentity(s))
        }
        self.kind = kind
        self.root = path
        self.home = home
        self.chain = ids
    }

    fileprivate func current() -> Bool { TargetScope(kind: kind, root: root, home: home)?.chain == chain }

    fileprivate func permits(_ url: URL) -> Bool {
        guard url.isFileURL, url.path.utf8.starts(with: (root.path+"/").utf8),
              !url.path.utf8.contains(0), url.query == nil, url.fragment == nil else { return false }
        let relative = url.pathComponents.dropFirst(root.pathComponents.count)
        guard !relative.isEmpty else { return false }
        for part in relative {
            let name = part.lowercased()
            let ext = (name as NSString).pathExtension
            if name.hasPrefix(".") || ["app","framework","bundle","appex","plugin","photoslibrary","photolibrary",
                "mailbox","mbox","emlx","emlxpart","keychain","keychain-db","sqlite","db","icloud","pkg","dmg","command","sh"].contains(ext) { return false }
            if ["cloudstorage","mobile documents","dropbox","onedrive","icloud drive","google drive"].contains(where: name.hasPrefix) { return false }
            if kind == "browser" && ["cookies","network","history","login data","web data","local storage",
                "indexeddb","session storage","sessions","bookmarks","preferences","passwords","extensions",
                "website data","webstorage","databases","keychains","service worker"].contains(where: name.hasPrefix) { return false }
        }
        if !url.hasDirectoryPath && kind == "models" {
            let name = url.lastPathComponent.lowercased()
            guard name.hasSuffix(".gguf"), !name.contains("-of-"), !name.contains("mmproj"),
                  !name.contains(".part") else { return false }
        }
        guard let s = targetStat(url, folder: url.hasDirectoryPath), s.st_dev == chain[0].device else { return false }
        return !FileManager.default.isUbiquitousItem(at: url)
    }
}

func allowsTargetedReview(kind: String, root: URL) -> Bool {
    TargetScope(kind: kind, root: root) != nil
}

struct TargetFile: Identifiable, Sendable {
    let url: URL
    var id: URL { url }
    var bytes: Int64 { info.st_size }
    fileprivate let scope: TargetScope
    fileprivate let info: stat
    fileprivate let parents: [TargetIdentity]

    fileprivate static func parentIDs(_ url: URL, scope: TargetScope) -> [TargetIdentity]? {
        var path = scope.root
        var ids = [TargetIdentity]()
        for component in url.pathComponents.dropFirst(path.pathComponents.count).dropLast() {
            path.appendPathComponent(component, isDirectory: true)
            guard let item = targetStat(path, folder: true), scope.permits(path) else { return nil }
            ids.append(TargetIdentity(item))
        }
        return ids
    }

    fileprivate func matches(_ s: stat) -> Bool {
        func equal(_ a: timespec, _ b: timespec) -> Bool {
            a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec
        }
        return TargetIdentity(info) == TargetIdentity(s) && s.st_size == info.st_size &&
            s.st_mode == info.st_mode && s.st_uid == info.st_uid && s.st_nlink == 1 &&
            s.st_flags == info.st_flags && equal(info.st_mtimespec, s.st_mtimespec) &&
            equal(info.st_ctimespec, s.st_ctimespec) && equal(info.st_birthtimespec, s.st_birthtimespec)
    }
}

func targetedFiles(_ scope: TargetScope) throws -> [TargetFile] {
    guard scope.current() else { throw TargetIssue.unsafe }
    var files = [TargetFile]()
    _ = try measure(scope.root, include: scope.permits, visitFile: { url, info in
        if files.count == 100, info.st_size <= files.last!.bytes { return }
        guard let parents = TargetFile.parentIDs(url, scope: scope) else { return }
        let ticket = TargetFile(url: url, scope: scope, info: info, parents: parents)
        guard let current = targetStat(url, folder: false), ticket.matches(current) else { return }
        let index = files.firstIndex { $0.bytes < ticket.bytes } ?? files.endIndex
        files.insert(ticket, at: index)
        if files.count > 100 { files.removeLast() }
    })
    guard scope.current() else { throw TargetIssue.unsafe }
    return files
}

// All file actions pass through the same gate. FileManager's path-based Trash
// operation still cannot exclude a rename during the system call itself.
func withTargetFile(_ ticket: TargetFile, action: (URL) throws -> Void) throws {
    try Task.checkCancellation()
    let scope = ticket.scope
    guard scope.current(), scope.permits(ticket.url),
          TargetFile.parentIDs(ticket.url, scope: scope) == ticket.parents else { throw TargetIssue.unsafe }
    let fd = open(ticket.url.path, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw TargetIssue.unsafe }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, ticket.matches(info),
          let current = targetStat(ticket.url, folder: false), ticket.matches(current) else { throw TargetIssue.unsafe }
    try action(ticket.url)
}

@MainActor private final class TargetReview: ObservableObject {
    @Published var task: Task<[TargetFile], Error>?
    @Published var files: [TargetFile] = []
    @Published var status = ""
    func load(_ kind: String, root: URL) {
        guard task == nil else { return }
        guard let scope = TargetScope(kind: kind, root: root) else {
            status = TargetIssue.unsafe.localizedDescription
            return
        }
        let work = Task.detached(priority: .userInitiated) { try targetedFiles(scope) }
        task = work
        Task {
            defer { task = nil }
            do { files = try await work.value }
            catch { status = error.localizedDescription }
        }
    }
    func reveal(_ ticket: TargetFile) {
        do { try withTargetFile(ticket) { NSWorkspace.shared.activateFileViewerSelecting([$0]) } }
        catch { status = error.localizedDescription }
    }
    func confirm(_ ticket: TargetFile) {
        guard allowsTargetedReview(kind: ticket.scope.kind, root: ticket.scope.root) else {
            status = TargetIssue.unsafe.localizedDescription
            return
        }
        let prompt = NSAlert()
        prompt.messageText = "Move this one file to Trash?"
        prompt.informativeText = ticket.url.path + "\n\n" + ticket.bytes.formatted(.byteCount(style: .file)) +
            "\nUse Put Back in Finder to restore it if available."
        prompt.alertStyle = .warning
        prompt.addButton(withTitle: "Cancel")
        prompt.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        guard prompt.runModal() == .alertSecondButtonReturn else { return }
        do {
            try withTargetFile(ticket) { url in
                var destination: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
                guard destination != nil else { throw TargetIssue.receipt }
            }
            files.removeAll { $0.id == ticket.id }
            status = "Moved one file to Trash."
        } catch { status = error.localizedDescription }
    }
}

struct TargetedPane: View {
    let kind: String
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var review = TargetReview()
    private var title: String {
        switch kind {
        case "browser": return "Browser cache"
        case "models": return "LM Studio models"
        default: return "Mail downloads"
        }
    }
    private var guidance: String {
        switch kind {
        case "browser": return "Quit the browser first. It may recreate cache files on the next launch."
        case "models": return "Unload models first. Removing weights may require downloading them again."
        default: return "Check for local edits before moving a downloaded copy. Mailbox originals stay in place."
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.title2.bold())
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(guidance).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            if review.task != nil {
                Spacer()
                ProgressView("Checking eligible files…").frame(maxWidth: .infinity)
                Spacer()
            } else if review.files.isEmpty {
                Spacer()
                Text("No eligible files to display.").frame(maxWidth: .infinity)
                Spacer()
            } else {
                List(review.files) { file in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading) {
                            Text(file.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                            Text(file.url.deletingLastPathComponent().path).font(.caption).lineLimit(1)
                                .truncationMode(.middle).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(file.bytes.formatted(.byteCount(style: .file))).monospacedDigit()
                        Button { review.reveal(file) } label: { Image(systemName: "magnifyingglass") }
                            .help("Reveal in Finder")
                        Button("Trash…", role: .destructive) { review.confirm(file) }
                    }.buttonStyle(.borderless).padding(.vertical, 6)
                }.listStyle(.plain)
            }
            Text(review.status.isEmpty ? "Up to 100 largest eligible files · Logical sizes · Each move requires confirmation" : review.status)
                .font(.callout).foregroundStyle(.secondary)
        }.padding(20).frame(width: 650, height: 450)
            .onAppear { review.load(kind, root: root) }
            .onDisappear { review.task?.cancel() }
    }
}
