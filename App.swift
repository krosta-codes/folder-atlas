import InterfaceStudio
import SwiftUI
import AppKit

private final class AtlasLifecycle: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) { BrowserCareEngine.shared.stop() }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap(NSImage.init(contentsOf:)) {
            NSApp.applicationIconImage = icon
        }
        // Picks up a Homebrew update that was running when the app was last closed.
        _ = BrewUpdatesModel.shared
        if Presence.monitor && Presence.openedAtLogin(NSAppleEventManager.shared().currentAppleEvent) {
            Presence.windows.forEach { $0.alphaValue = 0 }
            DispatchQueue.main.async {
                // Closed windows are reused, so restore their opacity.
                let opened = Presence.windows
                opened.forEach { $0.close(); $0.alphaValue = 1 }
                Presence.refresh()
            }
        }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification, UserDefaults.didChangeNotification] {
            // Next main-queue turn, so a closing window no longer counts as visible.
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                DispatchQueue.main.async { Presence.refresh() }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard Presence.keepsRunning(monitor: Presence.monitor, sender: Presence.quitSender()) else { return .terminateNow }
        Presence.closeToMenuBar()
        return .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !UserDefaults.standard.bool(forKey: "atlasMonitor")
    }
}

@main struct FolderAtlas: App {
    @NSApplicationDelegateAdaptor(AtlasLifecycle.self) private var lifecycle
    init() { UserDefaults.standard.register(defaults: ["atlasMonitor": true]) }
    @StateObject private var model = Model()
    @StateObject private var preferences = Preferences()
    @AppStorage("atlasMonitor") private var showMonitor = true
    var body: some Scene {
        Window("Folder Atlas", id: "main") {
            Explorer(model: model, preferences: preferences).frame(minWidth: 854, minHeight: 590)
                .studioRoot(model.tool?.rawValue ?? model.pane.rawValue)
        }.defaultSize(width: 1020, height: 694)
        .windowStyle(.hiddenTitleBar)
        .commands { AtlasCommands(preferences: preferences, model: model) }
        MenuBarExtra(isInserted: $showMonitor) {
            AtlasMonitorMenu(owner: model, preferences: preferences)
        } label: {
            // A login launch has no window, so the schedule also starts here.
            Image(systemName: "folder.fill.badge.gearshape").accessibilityLabel("Folder Atlas")
                .onAppear { Sentinel.shared.configure(model) }
        }.menuBarExtraStyle(.window)
        Settings { AtlasSettings(preferences: preferences, model: model) }
    }
}

@MainActor final class Model: ObservableObject {
    @Published var progress = ScanProgress()
    @Published var trail: [URL] = []
    @Published var result: Report?
    @Published var error: String?
    @Published var job: Task<Report, Error>?
    @Published var generation = UUID()
    @Published var pane = Pane.overview
    @Published var tool: Tool? = .smart
    @Published var smart: SmartResult?
    @Published var searchDraft = ""
    @Published var compareNext = false
    @Published var smartJob: Task<SmartResult, Error>?
    @Published var stage = "Mapping storage"

    @Published private(set) var atlas: FolderIndex?
    @Published private(set) var mapTrail: [URL] = []
    @Published private(set) var mapStale = false
    @Published private(set) var mapPending: URL?
    private var mapJob: Task<Report, Error>?

    /// Moves inside the finished scan. Only folders too small for the index are measured on demand.
    func mapOpen(_ path: [URL]) {
        guard let target = path.last, let index = atlas else { return }
        mapJob?.cancel()
        mapPending = nil
        if index.node(target) != nil { mapTrail = path; return }
        mapPending = target
        let work = Task.detached(priority: .userInitiated) { try measure(target, indexFrom: 0) }
        mapJob = work
        Task {
            let found = try? await work.value.folders
            guard mapPending == target else { return }
            mapPending = nil
            guard let found, atlas?.root == index.root else { return }
            atlas?.nodes.merge(found.nodes) { old, _ in old }
            mapTrail = path
        }
    }

    func mapScan(_ root: URL) {
        scan([root])
        tool = .bubbles
    }

    func mapChoose() {
        guard let url = pickFolder() else { return }
        if let atlas, atlas.node(url) != nil { mapOpen(atlas.trail(to: url)) } else { mapScan(url) }
    }

    /// The overview works on complete reports, so it measures the folder unless it already shows it.
    func mapList() {
        if trail.last != mapTrail.last || result == nil { scan(mapTrail) }
        tool = nil
        pane = .overview
    }

    private func adopt(_ index: FolderIndex?) {
        guard let index else { return }
        // Opening a subfolder in the overview must not replace the larger map.
        if let atlas, atlas.root != index.root, atlas.node(index.root) != nil { return }
        mapJob?.cancel()
        mapPending = nil
        let keep = atlas?.root == index.root && mapTrail.allSatisfy { index.node($0) != nil }
        atlas = index
        mapStale = false
        if !keep { mapTrail = [index.root] }
    }

    func startSmart(_ compare: Bool) {
        guard !busy else { return }
        Sentinel.shared.running?.cancel()
        compareNext = false
        smart = nil
        error = nil
        progress = ScanProgress()
        stage = "Mapping storage"
        let id = UUID()
        generation = id
        let publish: @Sendable (String, ScanProgress) -> Void = { [weak self] label, value in
            Task { @MainActor in
                guard let self, self.generation == id, self.smartJob != nil else { return }
                self.stage = label
                self.progress = value
            }
        }
        let work = Task.detached(priority: .userInitiated) {
            try smartScan(root: startupDisk, compare: compare, progress: publish)
        }
        smartJob = work
        Task {
            let response = await work.result
            guard id == generation else { return }
            smartJob = nil
            switch response {
            case .success(let value):
                stale = false
                query = ""
                trail = [startupDisk]
                diskRows = value.storage.rows.sorted { $0.allocated == $1.allocated ? $0.url.path < $1.url.path : $0.allocated > $1.allocated }
                cleanup = ReviewState()
                duplicates = ReviewState()
                cleanup.report = value.cleanup
                duplicates.report = value.duplicates
                result = value.storage
                adopt(value.storage.folders)
                smart = value
                Records().record(ActivityRecord("Startup disk", value.storage.files, value.storage.total))
            case .failure(let failure): error = failure is CancellationError ? "Scan stopped" : failure.localizedDescription
            }
        }
    }
    var largest: Bool { pane == .largest }
    @Published var allocated = UserDefaults.standard.bool(forKey: "allocated") {
        didSet { UserDefaults.standard.set(allocated, forKey: "allocated") }
    }
    var moving: Bool { cleanup.moving != nil || duplicates.moving != nil }
    var busy: Bool { moving || MaintenanceModel.shared.running != nil || duplicates.planning || PhotoReview.moves > 0 || smartJob != nil || job != nil || cleanup.job != nil || duplicates.job != nil }
    /// Installing over the app waits for everything that writes. Scans wait only for `busy`.
    var blocksInstall: Bool {
        busy || Sentinel.shared.running != nil || BrewUpdatesModel.shared.running || StartupModel.shared.running != nil
            || BrowserCleaningModel.shared.running || EmailCleanupModel.shared.running
            || BrowserCarePageModel.shared.running
    }
    @Published var query = ""
    @Published var untouchedOnly = false
    func cleanupMoved(_ urls: [URL]) {
        for url in urls { Records().learn(url, delta: 1) }
        filesMoved(urls)
    }

    /// Files went to the Trash from any page. Other results must not keep listing them.
    func filesMoved(_ urls: [URL]) {
        stale = result != nil
        mapStale = atlas != nil
        let gone = Set(urls.map(\.standardizedFileURL))
        if duplicates.isOutdated(without: gone) {
            duplicates = ReviewState()
        }
        if cleanup.moving == nil {
            cleanup.report?.items.removeAll { gone.contains($0.url.standardizedFileURL) }
            cleanup.selection.subtract(urls)
        }
    }

    @Published var stale = false
    var cleanup = ReviewState()
    var duplicates = ReviewState()
    var diskRows: [Entry] = []
    func scan(_ path: [URL]) {
        guard !moving, let root = path.last else { return }
        Sentinel.shared.running?.cancel()
        smartJob?.cancel()
        smartJob = nil
        smart = nil
        job?.cancel()
        cleanup.job?.cancel()
        duplicates.job?.cancel()
        cleanup = ReviewState()
        duplicates = ReviewState()
        let id = UUID()
        generation = id
        query = ""
        if trail != path && !trail.isEmpty { pane = .overview }
        stale = false
        diskRows = []
        trail = path
        result = nil
        error = nil
        progress = ScanProgress()
        let update: @Sendable (ScanProgress) -> Void = { [weak self] value in
            Task { @MainActor in
                guard let self, self.generation == id, self.job != nil else { return }
                self.progress = value
            }
        }
        let work = Task.detached(priority: .userInitiated) { try measure(root, indexFrom: FolderIndex.floor, progress: update) }
        job = work
        Task {
            let response = await work.result
            guard id == generation else { return }
            job = nil
            switch response {
            case .success(let report):
                diskRows = report.rows.sorted { $0.allocated == $1.allocated ? $0.url.path < $1.url.path : $0.allocated > $1.allocated }
                result = report
                adopt(report.folders)
                Records().record(ActivityRecord(root.path == "/" ? "Startup disk" : "Folder", report.files, report.total))
            case .failure(let failure): error = failure is CancellationError ? "Scan stopped" : failure.localizedDescription
            }
        }
    }

    func scanMac() {
        let selected = pane
        scan([startupDisk])
        pane = selected
    }

    func inspect(_ relative: String) {
        tool = nil
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relative, isDirectory: true)
        scan([path])
        pane = .cleanup
    }

    func choose() {
        guard let url = pickFolder() else { return }
        let selected = pane
        scan([url])
        pane = selected
    }

    private func pickFolder() -> URL? {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.prompt = "Measure"
        return picker.runModal() == .OK ? picker.url : nil
    }

}
enum Pane: String, CaseIterable {
    case overview = "Overview", largest = "Largest files", cleanup = "Cleanup", duplicates = "Duplicates"
}
struct Explorer: View {
    @ObservedObject var model: Model
    @ObservedObject var preferences: Preferences
    @AppStorage("reduceAtlasMotion") private var reduced = false
    func open(_ item: Entry) {
        if item.folder { model.scan(model.trail + [item.url]) }
        else { reveal(item) }
    }
    func reveal(_ item: Entry) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }
    func size(_ n: Int64) -> String {
        n.formatted(.byteCount(style: .file))
    }
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    var body: some View {
        let motion: Animation? = reduced || reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled ? nil : AtlasMotion.glide
        HStack(spacing: 0) {
            AtlasRail(model: model, preferences: preferences).studioElement("rail", "Sidebar").disabled(model.smartJob != nil || model.job != nil)
                .animation(motion, value: model.pane).animation(motion, value: model.tool)
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    if model.tool == nil && !model.trail.isEmpty {
                        Button { model.scan(Array(model.trail.dropLast())) } label: {
                            Image(systemName: "chevron.left").frame(width: 20)
                        }.disabled(model.trail.count < 2).keyboardShortcut("[").help("Back").accessibilityLabel("Back")
                    }
                    Image(systemName: model.tool?.icon ?? model.pane.symbol).font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(model.tool == nil ? model.pane.light : .mint).frame(width: 22)
                        .accessibilityHidden(true)
                    StudioText("title." + (model.tool?.rawValue ?? model.pane.rawValue), model.tool?.rawValue ?? model.pane.rawValue).font(.system(size: 18, weight: .semibold, design: .rounded))
                        .lineLimit(1).fixedSize()
                    Spacer()
                    if model.tool == nil && !model.trail.isEmpty {
                        Button { model.scan(model.trail) } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                            .disabled(model.job != nil).keyboardShortcut("r").studioElement("toolbar.rescan", "Rescan")
                    }
                    if model.tool == nil, let root = model.trail.last, root.path != "/" {
                        Button("Scan My Mac", action: model.scanMac).disabled(model.job != nil)
                    }
                    if model.tool == nil {
                        Button(action: model.choose) { Label("Choose Folder…", systemImage: "folder.badge.plus") }
                            .keyboardShortcut("o").studioElement("toolbar.folder", "Choose folder")
                    }
                }.controlSize(.large).padding(.horizontal, 26).frame(height: 66).studioElement("toolbar", "Toolbar")
                ZStack {
                    Group {
                        if let job = model.smartJob {
                            ScanView(pane: .overview, title: model.stage, progress: model.progress) { job.cancel() }
                        } else if let tool = model.tool, model.job == nil {
                            ToolPane(tool: tool, model: model).padding(.horizontal, 20).padding(.bottom, 20)
                        } else if let report = model.result, let root = model.trail.last {
                            dashboard(report, root)
                        } else if let job = model.job {
                            ScanView(pane: model.pane, title: model.trail.last?.path == "/" ? "Scanning your Mac" : "Measuring folder",
                                     progress: model.progress) { job.cancel() }
                        } else if model.pane == .cleanup || model.pane == .duplicates {
                            ReviewPane(root: startupDisk, duplicates: model.pane == .duplicates,
                                       state: model.pane == .duplicates ? model.duplicates : model.cleanup, moved: model.pane == .duplicates ? model.filesMoved : model.cleanupMoved).padding(24)
                        } else {
                            AtlasIntro(pane: model.pane, message: model.error, label: "Scan My Mac", action: model.scanMac)
                                .padding(.bottom, 42)
                        }
                    }.atlasPage().id(model.tool?.rawValue ?? model.pane.rawValue)
                        .studioElement("screen." + (model.tool?.rawValue ?? model.pane.rawValue), "Content area")
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background {
            ZStack { AtlasBackdrop(pane: model.pane).id(model.pane).transition(.opacity) }.animation(motion, value: model.pane)
        }
        .preferredColorScheme(.dark)
        .onAppear { Sentinel.shared.configure(model) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("atlasScheduleChanged"))) { _ in
            Sentinel.shared.configure(model)
        }
        .task {
            do {
                try await Task.sleep(for: .seconds(30))
                while !Task.isCancelled {
                    let last = UserDefaults.standard.double(forKey: "lastSuccessfulCheck")
                    if Date.now.timeIntervalSince1970 - last >= 86400 {
                        preferences.check(busy: model.busy, manual: false)
                    }
                    try await Task.sleep(for: .seconds(model.busy ? 300 : 86400))
                }
            } catch {}
        }
        .onDisappear { model.job?.cancel(); model.smartJob?.cancel() }
        #if ATLAS_FIXTURE
        .onAppear { model.tool = nil; model.scan([URL(fileURLWithPath: CommandLine.arguments[1])]) }
        #endif
    }

    @ViewBuilder func dashboard(_ report: Report, _ root: URL) -> some View {
        let disk = model.allocated && model.pane == .overview
        let rows = disk ? model.diskRows : report.rows
        let aged = model.largest && model.untouchedOnly
        let source = model.largest ? (aged ? report.untouched : report.largest) : rows
        let total = disk ? report.allocated : report.total
        let visible = source.indices.filter { model.query.isEmpty || source[$0].url.lastPathComponent.localizedStandardContains(model.query) }
        VStack(spacing: 14) {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(root.path == "/" ? "My Mac" : root.lastPathComponent).font(.title.bold()).lineLimit(1)
                    Text(root.path == "/" ? "Startup disk · accessible files" : root.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing) {
                    if model.stale { Text("Rescan for updated sizes").font(.callout) }
                    else { Text(size(total)).font(.title.monospacedDigit().bold()).atlasRoll(total) }
                    if !model.stale { Text("\(report.files) \(report.files == 1 ? "file" : "files") · \(disk ? "Space on disk" : "File sizes")").foregroundStyle(.secondary) }
                }
            }
            if model.pane == .overview && total > 0 && !model.stale {
                StorageMap(rows: rows, allocated: disk, open: open).frame(height: 60)
            }
        }.padding(18).atlasPanel().studioElement("storage.summary", "Storage summary")
        if model.stale && (model.pane == .overview || model.largest) {
            Spacer()
            Text("Files changed since the scan. Rescan to update this view.")
            Button("Rescan") { model.scan(model.trail) }
            Spacer()
        } else if model.pane == .duplicates || model.pane == .cleanup {
            ReviewPane(root: root, duplicates: model.pane == .duplicates, state: model.pane == .duplicates ? model.duplicates : model.cleanup, moved: model.pane == .duplicates ? model.filesMoved : model.cleanupMoved)
        } else {
        VStack(spacing: 0) {
            HStack {
                Text(model.largest ? (aged ? "Top 100 untouched for a year" : "Top 100 by size") : "Folder contents").font(.headline)
                Spacer()
                if model.largest {
                    Picker("Age", selection: $model.untouchedOnly) {
                        Text("All").tag(false)
                        Text("Untouched for a year").tag(true)
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                        .studioElement("largest.age", "Age filter")
                }
                if model.pane == .overview {
                    Picker("Size", selection: $model.allocated) {
                        Text("File sizes").tag(false)
                        Text("Space on disk").tag(true)
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                        .help("File sizes can add up to more than your Mac reports as used, because compressed files and copies take less space on disk.")
                }
                if model.pane == .overview || model.largest {
                    TextField("Filter names", text: $model.query).textFieldStyle(.roundedBorder).frame(width: 160)
                }
            }
            .padding(14)
            if aged {
                Text("Access dates can be inexact, because macOS does not always update them.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 12)
            }
            Divider()
        List(visible, id: \.self) { i in
            let row = source[i]
            HStack(spacing: 12) {
                Button { open(row) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: row.folder ? "folder.fill" : "doc.fill")
                            .foregroundStyle(model.largest ? model.pane.light : atlasColor(i)).frame(width: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            if model.largest {
                                Text(row.url.deletingLastPathComponent().path).lineLimit(1).truncationMode(.middle)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(size(disk ? row.allocated : row.bytes)).monospacedDigit()
                            if aged {
                                let touch = row.lastTouch
                                Text("\(touch.opened ? "Opened" : "Modified") \(Date(timeIntervalSince1970: Double(touch.seconds)).formatted(date: .abbreviated, time: .omitted))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }.fixedSize()
                        Image(systemName: row.folder ? "chevron.right" : "arrow.up.right").foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(AtlasPress()).help(row.folder ? "Explore folder" : "Reveal in Finder")
                if row.folder {
                    Button { reveal(row) } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.borderless).help("Reveal in Finder")
                } else { Spacer().frame(width: 12) }
            }.padding(.vertical, 7)
        }.scrollContentBackground(.hidden).overlay {
            if visible.isEmpty {
                Label(!model.query.isEmpty ? "No matching names" : aged ? "No files untouched for a year" : "No entries to show",
                      systemImage: "magnifyingglass").foregroundStyle(.secondary)
            }
        }
        Divider()
        VStack(alignment: .leading, spacing: 3) {
            Text("\(visible.count) shown\(model.largest ? " of top 100" : "") · Single volume · \(report.skipped) entries skipped · \(report.hardLinks) repeat hard links excluded")
            if report.unreadable > 0 {
                Text("\(report.unreadable) entries could not be read. Some folders may need additional access.")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if disk { Text("Space on disk can include shared blocks. Unknown sizes: \(report.unknownAllocated).") }
        }.font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }.atlasPanel()
        }
        }.padding(.horizontal, 24).padding(.bottom, 23)
    }
}
