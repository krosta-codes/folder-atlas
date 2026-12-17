import SwiftUI
import AppKit

@MainActor final class ReviewState: ObservableObject {
    @Published var progress = ScanProgress()
    @Published var report: ReviewReport?
    @Published var job: Task<ReviewReport, Error>?
    @Published var hidden = Records().ignored
    @Published var message: String?
    @Published var pending: Finding?
    @Published var receipt: URL?
    @Published var query = ""

    func run(_ root: URL, duplicates: Bool) {
        guard job == nil else { return }
        report = nil
        message = nil
        progress = ScanProgress()
        let update: @Sendable (ScanProgress) -> Void = { [weak self] value in
            Task { @MainActor in self?.progress = value }
        }
        let work = Task.detached(priority: .utility) { try review(root, duplicates: duplicates, progress: update) }
        job = work
        Task {
            defer { job = nil }
            do {
                let found = try await work.value
                report = found
                Records().record(ActivityRecord(duplicates ? "Duplicate matches" : "Cleanup candidates", found.items.count, found.items.reduce(0) { $0 + $1.bytes }))
            }
            catch is CancellationError { message = "Stopped. No files moved." }
            catch { message = error.localizedDescription }
        }
    }
}

struct ReviewPane: View {
    let root: URL
    let duplicates: Bool
    @ObservedObject var state: ReviewState
    let moved: (URL) -> Void

    private var scopeDescription: String? {
        guard root.path == "/" else { return nil }
        return duplicates ? "Compare local files in Desktop, Documents, Downloads, Pictures, Movies and Music."
            : "Review older files in your caches, logs and Downloads. You choose what goes to Trash."
    }
    var body: some View {
        VStack(spacing: 0) {
            if let report = state.report {
                VStack(spacing: 0) { findings(report) }.atlasPanel()
            } else {
                Spacer()
                if let job = state.job {
                    ScanView(pane: duplicates ? .duplicates : .cleanup,
                             title: duplicates ? "Finding duplicates" : "Checking older files",
                             progress: state.progress) { job.cancel() }
                } else {
                    AtlasIntro(pane: duplicates ? .duplicates : .cleanup, message: state.message ?? scopeDescription,
                               label: duplicates ? "Compare Files" : "Find Candidates") {
                        state.run(root, duplicates: duplicates)
                    }
                }
                Spacer()
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { state.hidden = Records().ignored }
        .onDisappear { state.job?.cancel() }
        .sheet(item: $state.pending) { item in
            VStack(alignment: .leading, spacing: 15) {
                Label("Move this file to Trash?", systemImage: "trash").font(.title2.bold())
                Text(item.url.lastPathComponent).font(.headline).textSelection(.enabled)
                ScrollView { Text(item.url.path).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 75)
                Text(item.reason + " · " + item.bytes.formatted(.byteCount(style: .file)))
                Text("Check the path first. A file may still be needed. Use Finder to put it back before emptying Trash.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Reveal in Finder") { reveal(item) }
                    Spacer()
                    Button("Cancel") { state.pending = nil }.keyboardShortcut(.cancelAction)
                    Button("Move to Trash", role: .destructive) {
                        state.pending = nil
                        guard let ticket = item.ticket else { return }
                        do {
                            state.receipt = try sendToTrash(ticket)
                            Records().record(ActivityRecord("Moved to Trash", 1, item.bytes))
                            state.message = nil
                            state.report?.items.removeAll { $0.url == item.url }
                            moved(item.url)
                        } catch { state.message = error.localizedDescription }
                    }
                }
            }.frame(width: 460).padding(25)
        }
    }

    private func reveal(_ item: Finding) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    @ViewBuilder private func findings(_ report: ReviewReport) -> some View {
        let visible = report.visibleItems(ignoring: duplicates ? [] : state.hidden)
        let items = visible.filter { state.query.isEmpty || $0.url.path.localizedStandardContains(state.query) }
        HStack {
            Text(duplicates ? "\(report.groups) matching \(report.groups == 1 ? "group" : "groups")" : "\(visible.count) \(visible.count == 1 ? "candidate" : "candidates")").font(.headline)
            Spacer()
            TextField("Filter paths", text: $state.query).textFieldStyle(.roundedBorder).frame(width: 180)
            Button("Refresh") { state.run(root, duplicates: duplicates) }
        }.padding(14)
        if let message = state.message { Text(message).foregroundStyle(.orange).padding(8) }
        if let receipt = state.receipt {
            HStack {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.mint).symbolEffect(.bounce, value: receipt)
                Text("Moved to Trash · " + receipt.path).lineLimit(1).truncationMode(.middle).help(receipt.path)
                Button("Show in Trash") { NSWorkspace.shared.activateFileViewerSelecting([receipt]) }
            }.padding(8)
        }
        List(items) { item in
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.reason).font(.caption.weight(.medium)).foregroundStyle(duplicates ? Pane.duplicates.light : Pane.cleanup.light)
                    Text(item.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(item.url.deletingLastPathComponent().path).foregroundStyle(.secondary)
                        .font(.caption).lineLimit(1).truncationMode(.middle)
                }.help(item.url.path)
                Spacer()
                Text(item.bytes.formatted(.byteCount(style: .file))).monospacedDigit()
                Button("Reveal") { reveal(item) }
                if !duplicates {
                    Button("Ignore") { Records().ignore(item.url); state.hidden = Records().ignored }.help("Ignore this path in future cleanup reviews")
                    if item.ticket != nil {
                        Button("Review…") { state.pending = item }
                    } else { Text("Protected").help("File status or location prevents moving this item") }
                }
            }.buttonStyle(.bordered).padding(.vertical, 6)
        }.scrollContentBackground(.hidden).overlay {
            if items.isEmpty {
                Text(report.items.isEmpty ? "No matches found among eligible files" : "No visible matches").foregroundStyle(.secondary)
            }
        }
        Divider()
        HStack {
            Text("\(items.count) shown · \(report.checked) eligible files · \(report.skipped) \(report.skipped == 1 ? "entry" : "entries") excluded")
            Spacer()
            if !duplicates && !state.hidden.isEmpty { Button("Reset ignored (\(state.hidden.count))") { Records().resetIgnored(); state.hidden.removeAll() } }
        }.font(.callout).foregroundStyle(.secondary).padding(12)
    }
}
