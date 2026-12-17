import SwiftUI
import AppKit

@main struct FolderAtlas: App {
    var body: some Scene {
        Window("Folder Atlas", id: "main") {
            Explorer().frame(minWidth: 760, minHeight: 550)
        }.defaultSize(width: 920, height: 660)
    }
}

@MainActor final class Model: ObservableObject {
    @Published var trail: [URL] = []
    @Published var result: Report?
    @Published var error: String?
    @Published var job: Task<Report, Error>?
    @Published var generation = UUID()
    @Published var pane = Pane.overview
    var largest: Bool { pane == .largest }
    @Published var allocated = false
    @Published var query = ""
    @Published var stale = false
    var diskRows: [Entry] = []
    func scan(_ path: [URL]) {
        guard let root = path.last else { return }
        job?.cancel()
        let id = UUID()
        generation = id
        query = ""
        if trail != path { pane = .overview }
        stale = false
        diskRows = []
        trail = path
        result = nil
        error = nil
        let work = Task.detached(priority: .userInitiated) { try measure(root) }
        job = work
        Task {
            let response = await work.result
            guard id == generation else { return }
            job = nil
            switch response {
            case .success(let report):
                diskRows = report.rows.sorted { $0.allocated == $1.allocated ? $0.url.path < $1.url.path : $0.allocated > $1.allocated }
                result = report
            case .failure(let failure): error = failure is CancellationError ? "Scan stopped" : failure.localizedDescription
            }
        }
    }

    func inspect(_ relative: String) {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relative, isDirectory: true)
        scan([path])
        pane = .cleanup
    }

    func choose() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.prompt = "Measure"
        if picker.runModal() == .OK, let url = picker.url { scan([url]) }
    }

}
enum Pane: String, CaseIterable {
    case overview = "Overview", largest = "Largest files", cleanup = "Cleanup", duplicates = "Duplicates"
}
struct Explorer: View {
    @StateObject private var model = Model()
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
    var body: some View {
        VStack(spacing: 0) {
            if let report = model.result, let root = model.trail.last {
                dashboard(report, root)
            } else {
                VStack(spacing: 18) {
                    if let job = model.job {
                        ProgressView()
                        Text(model.trail.last?.lastPathComponent ?? "").font(.title2.bold())
                        Text("Measuring files and folders…").foregroundStyle(.secondary)
                        Button("Stop") { job.cancel() }.keyboardShortcut(.cancelAction)
                    } else {
                        Image(systemName: "folder.fill.badge.plus")
                            .font(.system(size: 56)).foregroundStyle(.teal)
                        Text(model.error ?? "Where is the space going?").font(.title.bold())
                        Text("Explore folder sizes and find your largest files. Scans stay on this Mac.")
                            .foregroundStyle(.secondary)
                        Button("Choose Folder…", action: model.choose).buttonStyle(.borderedProminent).controlSize(.large)
                        if model.error == nil {
                            Divider().frame(width: 350).padding(.vertical, 8)
                            Text("Review a common cleanup location").font(.headline)
                            HStack {
                                Button("Caches") { model.inspect("Library/Caches") }
                                Button("Logs") { model.inspect("Library/Logs") }
                                Button("Downloads") { model.inspect("Downloads") }
                            }
                        }
                    }
                }.padding(36)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            Button { model.scan(Array(model.trail.dropLast())) } label: { Label("Back", systemImage: "chevron.left") }
                .disabled(model.trail.count < 2).keyboardShortcut("[")
            Button { model.scan(model.trail) } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                .disabled(model.trail.isEmpty || model.job != nil).keyboardShortcut("r")
            Menu {
                Button("Caches") { model.inspect("Library/Caches") }
                Button("Logs") { model.inspect("Library/Logs") }
                Button("Downloads") { model.inspect("Downloads") }
            } label: { Label("Locations", systemImage: "folder.badge.gearshape") }
            Button("Choose Folder…", action: model.choose).keyboardShortcut("o")
        }
        .onChange(of: model.pane) { _, _ in
            if model.stale { model.scan(model.trail) }
        }
        .onDisappear { model.job?.cancel() }
        #if ATLAS_FIXTURE
        .onAppear { model.scan([URL(fileURLWithPath: CommandLine.arguments[1])]) }
        #endif
    }

    @ViewBuilder func dashboard(_ report: Report, _ root: URL) -> some View {
        let disk = model.allocated && model.pane == .overview
        let rows = disk ? model.diskRows : report.rows
        let source = model.largest ? report.largest : rows
        let total = disk ? report.allocated : report.total
        let visible = source.indices.filter { model.query.isEmpty || source[$0].url.lastPathComponent.localizedStandardContains(model.query) }
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(root.lastPathComponent).font(.title.bold()).lineLimit(1)
                    Text(root.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing) {
                    if model.stale { Text("Rescan for updated sizes").font(.callout) }
                    else { Text(size(total)).font(.title.monospacedDigit().bold()) }
                    if !model.stale { Text("\(report.files) \(report.files == 1 ? "file" : "files") · \(disk ? "Allocated" : "Logical")").foregroundStyle(.secondary) }
                }
            }
            if model.pane == .overview && total > 0 {
                StorageMap(rows: rows, allocated: disk, open: open).frame(height: 60)
            }
            HStack {
                Picker("View", selection: $model.pane) {
                    ForEach(Pane.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 398)
                Spacer()
                if model.pane == .overview {
                    Picker("Size", selection: $model.allocated) {
                        Text("Logical").tag(false)
                        Text("Allocated").tag(true)
                    }.labelsHidden().pickerStyle(.menu).frame(width: 110)
                }
                if model.pane == .overview || model.largest {
                    TextField("Filter names", text: $model.query).textFieldStyle(.roundedBorder).frame(width: 160)
                }
            }
        }.padding(22)
        Divider()
        if model.pane == .duplicates || model.pane == .cleanup {
            ReviewPane(root: root, duplicates: model.pane == .duplicates) {
                model.stale = true
            }.id(model.pane)
        } else {
        List(visible, id: \.self) { i in
            let row = source[i]
            HStack(spacing: 12) {
                Button { open(row) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: row.folder ? "folder.fill" : "doc.fill")
                            .foregroundStyle(model.largest ? Color.teal : atlasColor(i)).frame(width: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            if model.largest {
                                Text(row.url.deletingLastPathComponent().path).lineLimit(1).truncationMode(.middle)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Text(size(disk ? row.allocated : row.bytes)).monospacedDigit()
                        Image(systemName: row.folder ? "chevron.right" : "arrow.up.right").foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(row.folder ? "Explore folder" : "Reveal in Finder")
                if row.folder {
                    Button { reveal(row) } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.borderless).help("Reveal in Finder")
                } else { Spacer().frame(width: 12) }
            }.padding(.vertical, 7)
        }.overlay {
            if visible.isEmpty { Text(model.query.isEmpty ? "No entries to show" : "No matching names").foregroundStyle(.secondary) }
        }
        Divider()
        VStack(alignment: .leading, spacing: 3) {
            Text("\(visible.count) shown\(model.largest ? " of top 100" : "") · Single volume · \(report.skipped) entries skipped · \(report.hardLinks) repeat hard links excluded")
            if disk { Text("Allocated sizes can include shared blocks. Unknown sizes: \(report.unknownAllocated).") }
        }.font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(12)
    }
    }
}
