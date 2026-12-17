import SwiftUI
import AppKit

@main struct FolderAtlas: App {
    var body: some Scene {
        Window("Folder Atlas", id: "main") {
            Explorer().frame(minWidth: 620, minHeight: 440)
        }.defaultSize(width: 780, height: 560)
    }
}

@MainActor final class Model: ObservableObject {
    @Published var trail: [URL] = []
    @Published var result: Report?
    @Published var error: String?
    @Published var job: Task<Report, Error>?
    @Published var generation = UUID()
    func scan(_ path: [URL]) {
        guard let root = path.last else { return }
        job?.cancel()
        let id = UUID()
        generation = id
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
            case .success(let report): result = report
            case .failure(let failure): error = failure is CancellationError ? "Scan stopped" : failure.localizedDescription
            }
        }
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
struct Explorer: View {
    @StateObject private var model = Model()
    var body: some View {
        VStack(spacing: 0) {
            if let root = model.trail.last {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(root.lastPathComponent).font(.title.bold())
                        Text(root.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let result = model.result {
                        Text(result.total.formatted(.byteCount(style: .file))).font(.title.monospacedDigit())
                    }
                }.padding(22)
                Divider()
            }
            if let result = model.result {
                List(result.rows) { row in
                    HStack(spacing: 12) {
                        Image(systemName: row.folder ? "folder.fill" : "doc").foregroundStyle(.teal)
                        Text(row.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        ProgressView(value: Double(row.bytes), total: Double(max(1, result.total)))
                            .frame(width: 145).tint(.teal)
                        Text(row.bytes.formatted(.byteCount(style: .file))).monospacedDigit()
                            .frame(width: 96, alignment: .trailing)
                        if row.folder {
                            Button { model.scan(model.trail + [row.url]) } label: { Image(systemName: "chevron.right") }
                                .buttonStyle(.borderless).help("Explore folder")
                        } else { Spacer().frame(width: 12) }
                        Button { NSWorkspace.shared.activateFileViewerSelecting([row.url]) } label: {
                            Image(systemName: "magnifyingglass")
                        }.buttonStyle(.borderless).help("Reveal in Finder")
                    }.padding(.vertical, 7)
                }.overlay { if result.rows.isEmpty { Text("No entries to show") } }
                Divider()
                Text("\(result.files) files · \(result.skipped) links or unreadable entries skipped · Logical sizes")
                    .font(.callout).foregroundStyle(.secondary).padding(12)
            } else {
                Spacer()
                VStack(spacing: 16) {
                    if let job = model.job {
                        ProgressView()
                        Text("Measuring folder…")
                        Button("Stop") { job.cancel() }
                    } else {
                        Image(systemName: "folder.badge.gearshape").font(.system(size: 50)).foregroundStyle(.teal)
                        Text(model.error ?? "Where is the space going?").font(.title2.bold())
                        Text("Compare files and folders by size. Nothing is changed.")
                            .foregroundStyle(.secondary)
                        Button("Choose Folder…", action: model.choose).buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }.padding()
                Spacer()
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            Button { model.scan(Array(model.trail.dropLast())) } label: { Label("Back", systemImage: "chevron.left") }
                .disabled(model.trail.count < 2)
            Button { model.scan(model.trail) } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                .disabled(model.trail.isEmpty || model.job != nil)
            Button("Choose Folder…", action: model.choose).keyboardShortcut("o")
        }.onDisappear { model.job?.cancel() }
    }
}
