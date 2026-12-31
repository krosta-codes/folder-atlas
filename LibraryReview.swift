import InterfaceStudio
import SwiftUI
import Darwin

struct ProviderFile: Identifiable, Sendable {
    let url: URL
    let bytes: Int64
    let device: dev_t
    let inode: ino_t
    var id: URL { url }
    var isLocal: Bool {
        guard let current = localMetadata(url) else { return false }
        return current.st_dev == device && current.st_ino == inode &&
            current.st_mode & S_IFMT == S_IFREG && current.st_blocks > 0
    }
}

struct LibraryArea: Identifiable, Sendable {
    let title: String
    let url: URL
    var files = 0
    var bytes: Int64 = 0
    var largest: [ProviderFile] = []

    mutating func recordLocal(_ file: URL, _ info: stat) {
        let size = max(0, Int64(info.st_blocks)) * 512
        guard size > 0, largest.count < 100 || size >= largest[99].bytes else { return }
        let entry = ProviderFile(url: file, bytes: size, device: info.st_dev, inode: info.st_ino)
        var low = 0, high = largest.count
        while low < high {
            let mid = (low + high) / 2
            let other = largest[mid]
            if other.bytes > size || (other.bytes == size && other.url.path < file.path) { low = mid + 1 }
            else { high = mid }
        }
        largest.insert(entry, at: low)
        if largest.count > 100 { largest.removeLast() }
    }
    var id: URL { url }
}

struct LibrarySummary: Sendable {
    var areas: [LibraryArea] = []
    var skipped = 0
    var total: Int64 { areas.reduce(0) { $0 + $1.bytes } }
}

// Stat only. Never inspect a database, open a message or read file contents.
private func localMetadata(_ url: URL) -> stat? {
    var s = stat()
    guard fstatat(AT_FDCWD, url.path, &s, AT_SYMLINK_NOFOLLOW_ANY) == 0,
          s.st_flags & UInt32(SF_DATALESS) == 0,
          s.st_mode & S_IFMT == S_IFREG || s.st_mode & S_IFMT == S_IFDIR else { return nil }
    return s
}

func reviewLibrary(kind: String, home: URL) throws -> LibrarySummary {
    try Task.checkCancellation()
    var result = LibrarySummary()
    func directory(_ path: String) -> URL { home.appendingPathComponent(path, isDirectory: true) }
    func accessible(_ url: URL) -> Bool {
        var fs = statfs()
        guard let s = localMetadata(url), s.st_mode & S_IFMT == S_IFDIR,
              statfs(url.path, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else {
            if errno != ENOENT { result.skipped += 1 }
            return false
        }
        return true
    }
    func folders(_ path: String) throws -> [URL] {
        let root = directory(path)
        guard accessible(root) else { return [] }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { result.skipped += 1; return [] }
        guard let dir = fdopendir(fd) else { close(fd); result.skipped += 1; return [] }
        defer { closedir(dir) }
        var values: [URL] = []
        while let p = readdir(dir) {
            try Task.checkCancellation()
            let name = withUnsafeBytes(of: p.pointee.d_name) {
                String(validating: $0.prefix(Int(p.pointee.d_namlen)), as: UTF8.self)
            }
            guard let name, !name.hasPrefix(".") else { continue }
            let child = root.appendingPathComponent(name, isDirectory: true)
            if let info = localMetadata(child), info.st_mode & S_IFMT == S_IFDIR { values.append(child) }
        }
        return values
    }
    func collect(_ title: String, _ url: URL, attachments: Bool = false) throws {
        try Task.checkCancellation()
        guard accessible(url) else { return }
        var area = LibraryArea(title: title, url: url)
        do {
            let scanned = try measure(url, include: { child in
                guard localMetadata(child) != nil else { return false }
                if attachments {
                    if child.hasDirectoryPath { return !["Messages","MailData"].contains(child.lastPathComponent) }
                    return child.pathComponents.dropLast().contains("Attachments")
                }
                return true
            }, visitFile: { file, info in
                if kind == "cloud" { area.recordLocal(file, info) }
                area.bytes += max(0, Int64(info.st_blocks)) * 512
                area.files += 1
            })
            result.skipped += scanned.unreadable
            if !attachments || area.files > 0 { result.areas.append(area) }
        } catch is CancellationError { throw CancellationError() }
        catch { result.skipped += 1 }
    }
    switch kind {
    case "browser":
        let browsers = [
            ("Safari", "com.apple.Safari"), ("Chrome","Google/Chrome"),
            ("Edge","Microsoft Edge"), ("Firefox","Firefox"), ("Brave","BraveSoftware/Brave-Browser"),
            ("Arc","company.thebrowser.Browser"), ("Chromium","Chromium")
        ]
        for (name, path) in browsers {
            try collect(name+" cache", directory("Library/Caches/"+path))
        }
        try collect("Safari website data", directory("Library/Containers/com.apple.Safari/Data/Library/WebKit"))
        try collect("Safari cache", directory("Library/Containers/com.apple.Safari/Data/Library/Caches/com.apple.Safari"))
        // Count only named metadata stores. Never show profile names or read records.
        func privacy(_ title: String, _ folder: URL, _ files: [String]) {
            guard accessible(folder) else { return }
            var area = LibraryArea(title: title+" privacy stores", url: folder)
            for name in files {
                let url = folder.appendingPathComponent(name, isDirectory: false)
                if let info = localMetadata(url), info.st_mode & S_IFMT == S_IFREG {
                    area.bytes += max(0, Int64(info.st_blocks)) * 512
                    area.files += 1
                }
            }
            if area.files > 0 { result.areas.append(area) }
        }
        privacy("Safari", directory("Library/Safari"), ["History.db","History.db-wal","LastSession.plist"])
        for (name, path) in browsers where name != "Safari" {
            let profiles = name == "Firefox" ? "Firefox/Profiles" : path
            for profile in try folders("Library/Application Support/"+profiles) {
                guard name == "Firefox" || profile.lastPathComponent == "Default" || profile.lastPathComponent.hasPrefix("Profile ") else { continue }
                privacy(name, profile, name == "Firefox" ? ["cookies.sqlite","places.sqlite"] : ["History","Cookies","Network/Cookies","Web Data"])
            }
        }
    case "mail":
        try collect("Mail downloads", directory("Library/Containers/com.apple.mail/Data/Library/Mail Downloads"))
        try collect("Legacy downloads", directory("Library/Mail Downloads"))
        for version in try folders("Library/Mail") where version.lastPathComponent.hasPrefix("V") {
            try collect("Mail attachments · "+version.lastPathComponent, version, attachments: true)
        }
    case "models":
        for (name, path) in [
            ("Ollama", ".ollama/models"), ("LM Studio", ".lmstudio/models"),
            ("LM Studio legacy", ".cache/lm-studio/models"), ("Hugging Face", ".cache/huggingface/hub"),
            ("PyTorch", ".cache/torch/hub"), ("GPT4All", "Library/Application Support/nomic.ai/GPT4All"),
            ("Whisper", ".cache/whisper"), ("Jan", "Library/Application Support/Jan/data/models")
        ] { try collect(name, directory(path)) }
    case "cloud":
        try collect("iCloud Drive", directory("Library/Mobile Documents/com~apple~CloudDocs"))
        for provider in try folders("Library/CloudStorage") {
            let name = provider.lastPathComponent.prefix { $0 != "-" && $0 != "@" }
            let title = name == "GoogleDrive" ? "Google Drive" : name.isEmpty ? "Cloud provider" : String(name)
            try collect(title, provider)
        }
    default: throw CocoaError(.fileReadUnsupportedScheme)
    }
    result.areas.sort { $0.bytes == $1.bytes ? $0.url.path < $1.url.path : $0.bytes > $1.bytes }
    return result
}

@MainActor private final class LibraryState: ObservableObject {
    @Published var task: Task<LibrarySummary, Error>?
    @Published var cloud: LibraryArea?
    @Published var selected: LibraryArea?
    @Published var feedback: String?
    func chooseCloudCopy() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        picker.prompt = "Review Local Copy"
        guard picker.runModal() == .OK, let url = picker.url else { return }
        guard let copy = CloudCopy(url) else {
            feedback = "Choose a fully uploaded, downloaded iCloud Drive file with no pending transfers or conflicts."
            return
        }
        let alert = NSAlert()
        alert.messageText = "Remove this local download?"
        alert.informativeText = url.path + "\n\nThe file stays in iCloud Drive. You may need a connection to download it again."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove Download")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            try copy.offload()
            feedback = "Requested local removal. Rescan to update totals."
        } catch { feedback = "Could not remove the download. Check iCloud status in Finder." }
    }
    @Published var summary: LibrarySummary?
    @Published var issue: String?
    func scan(_ kind: String) {
        guard task == nil else { return }
        summary = nil
        issue = nil
        let home = FileManager.default.homeDirectoryForCurrentUser
        let work = Task.detached(priority: .userInitiated) { try reviewLibrary(kind: kind, home: home) }
        task = work
        Task {
            defer { task = nil }
            do { summary = try await work.value }
            catch is CancellationError { issue = "Scan stopped" }
            catch { issue = "Unable to inspect this location." }
        }
    }
}

struct LibraryReviewPane: View {
    let kind: String
    var body: some View {
        if kind == "browser" { BrowserPane() } else { LibraryContent(kind: kind).id(kind) }
    }
}

/// Two tabs, because the measured folders and the site list each scroll on their own.
struct BrowserPane: View {
    final class Tab: ObservableObject { @Published var sites = false }
    @StateObject private var tab: Tab
    private let cleaning: BrowserCleaningModel

    init(tab: Tab = Tab(), cleaning: BrowserCleaningModel? = nil) {
        _tab = StateObject(wrappedValue: tab)
        self.cleaning = cleaning ?? .shared
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("Section", selection: $tab.sites) {
                Text("Storage").tag(false)
                Text("Cookies and history").tag(true)
            }.pickerStyle(.segmented).labelsHidden().fixedSize().padding([.horizontal, .top], 24)
                .studioElement("library.browser.tabs", "Browser tabs")
            if tab.sites {
                ScrollView { BrowserCleaningSection(model: cleaning).padding(24) }
            } else {
                LibraryContent(kind: "browser")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct LibraryContent: View {
    let kind: String
    @StateObject private var model = LibraryState()
    private var style: (String, String, String, Color) {
        switch kind {
        case "browser": return ("Browser data", "safari.fill", "Compare the size of browser caches, history and cookie stores.", .blue)
        case "mail": return ("Mail attachments", "envelope.fill", "Measure Apple Mail downloads and local attachment folders. Manage attachments in Mail.", .indigo)
        case "models": return ("Local AI models", "cpu.fill", "Find model weights in common local stores. Use each model manager to remove unused downloads.", .purple)
        default: return ("Cloud storage", "icloud.fill", "Compare local storage in iCloud Drive and CloudStorage folders. Online-only placeholders are skipped.", .teal)
        }
    }
    private func areaRow(_ area: LibraryArea, total: Int64) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "folder.fill").foregroundStyle(style.3).font(.title2)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(area.title).font(.headline).lineLimit(1)
                    Spacer()
                    Text(area.bytes.formatted(.byteCount(style: .file))).monospacedDigit()
                }
                ProgressView(value: Double(area.bytes), total: Double(max(1,total))).tint(style.3)
                Text("\(area.files.formatted()) files").font(.caption).foregroundStyle(.secondary)
            }
            if kind == "cloud" {
                Button("Largest Files…") { model.cloud = area }.disabled(area.largest.isEmpty)
            } else if allowsTargetedReview(kind: kind, root: area.url) {
                Button("Review…") { model.selected = area }
            }
            Button {
                guard localMetadata(area.url) != nil else { return }
                NSWorkspace.shared.activateFileViewerSelecting([area.url])
            } label: { Image(systemName: "magnifyingglass") }
            .help("Reveal folder in Finder").accessibilityLabel("Reveal \(area.title) in Finder")
        }.padding(.vertical, 7)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 14) {
                Image(systemName: style.1).font(.system(size: 30)).foregroundStyle(style.3)
                    .frame(width: 56, height: 56).background(style.3.opacity(0.13), in: RoundedRectangle(cornerRadius: 16))
                Text(style.0).font(.largeTitle.bold()).studioElement("library.\(kind).title", "\(style.0)")
                Spacer()
                if let task = model.task {
                    Button("Stop") { task.cancel() }
                } else {
                    Button(model.summary == nil ? "Scan" : "Rescan") { model.scan(kind) }
                        .buttonStyle(.borderedProminent).controlSize(.large).tint(style.3).studioElement("library.\(kind).scan", "Scan button")
                }
            }
            Text(style.2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if kind == "cloud" {
                Button("Review iCloud Download…") { model.chooseCloudCopy() }.disabled(model.task != nil).studioElement("cloud.review", "Review local copy")
                if let feedback = model.feedback { Text(feedback).foregroundStyle(.secondary) }
            }
            Divider()
            if let report = model.summary {
                HStack {
                    Text(report.total.formatted(.byteCount(style: .file))).font(.title.bold())
                    Text("allocated locally").foregroundStyle(.secondary)
                    Spacer()
                    if report.skipped > 0 { Text("\(report.skipped) unavailable").foregroundStyle(.secondary) }
                }
                if report.areas.isEmpty {
                    Spacer()
                    Text("No accessible stores found in the default locations.").frame(maxWidth: .infinity)
                    Spacer()
                } else {
                    List(report.areas) { area in areaRow(area, total: report.total) }.listStyle(.plain)
                }
            } else {
                Spacer()
                VStack(spacing: 12) {
                    if model.task != nil { ProgressView() }
                    else { Image(systemName: "folder.badge.questionmark").font(.largeTitle).foregroundStyle(style.3) }
                    Text(model.issue ?? (model.task == nil ? "Scan default locations" : "Measuring local files…")).font(.headline)
                }.frame(maxWidth: .infinity)
                Spacer()
            }
            Label("Scans use metadata only. Review actions require confirmation.", systemImage: "lock.shield")
                .font(.callout).foregroundStyle(.secondary)
        }.padding(24).onDisappear { model.task?.cancel() }
        .sheet(item: $model.cloud) { ProviderDrilldown(area: $0) }
        .sheet(item: $model.selected, onDismiss: { model.scan(kind) }) { area in
            TargetedPane(kind: kind, root: area.url)
        }
    }
}

private struct ProviderDrilldown: View {
    let area: LibraryArea
    @Environment(\.dismiss) private var dismiss
    @StateObject private var state = ProviderNotice()

    private final class ProviderNotice: ObservableObject {
        @Published var changed = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(area.title).font(.title.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Up to 100 largest files by local allocation. In Finder, wait for sync to finish and use the provider’s online-only or remove download option if available. Moving a file to Trash can delete it across devices.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if state.changed { Text("File unavailable or replaced. Rescan to refresh.").foregroundStyle(.orange) }
            List(area.largest) { file in
                HStack {
                    VStack(alignment: .leading) {
                        Text(file.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Text(String(file.url.path.dropFirst(area.url.path.count + 1)))
                            .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(file.bytes.formatted(.byteCount(style: .file))).monospacedDigit()
                    Button("Reveal in Finder") {
                        guard file.isLocal else { state.changed = true; return }
                        NSWorkspace.shared.activateFileViewerSelecting([file.url])
                    }.buttonStyle(.bordered)
                }.padding(.vertical, 4)
            }.listStyle(.plain)
        }.padding(24).frame(width: 650, height: 450)
    }
}
