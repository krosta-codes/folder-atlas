import InterfaceStudio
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
    @Published var query = "" { didSet { selection.removeAll() } }
    @Published var selection = Set<URL>()
    @Published var batch = [Finding]()
    @Published var showBatch = false
    @Published var outcomes = [TrashOutcome]()
    @Published var moving: Task<[TrashOutcome], Never>?
    let limit = 100
    func resetSelection() {
        selection.removeAll()
        batch.removeAll()
        outcomes.removeAll()
        receipt = nil
    }


    func run(_ root: URL, duplicates: Bool) {
        guard job == nil, moving == nil else { return }
        resetSelection()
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
        .sheet(isPresented: $state.showBatch) {
            batchReview.interactiveDismissDisabled(state.moving != nil)
        }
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
                            state.selection.remove(item.url)
                            state.outcomes.removeAll()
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
            Button("Refresh") { state.run(root, duplicates: duplicates) }.studioElement("review.refresh", "Refresh results")
        }.padding(14)
        if let message = state.message { Text(message).foregroundStyle(.orange).padding(8) }
        if let receipt = state.receipt {
            HStack {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.mint).symbolEffect(.bounce, value: receipt)
                Text("Moved to Trash · " + receipt.path).lineLimit(1).truncationMode(.middle).help(receipt.path)
                Button("Show in Trash") { NSWorkspace.shared.activateFileViewerSelecting([receipt]) }
            }.padding(8)
        }
        if !duplicates {
            selectionBar(items)
        }
        List(items) { item in
            HStack(spacing: 12) {
                if !duplicates, item.ticket != nil {
                    Toggle("Select " + item.url.lastPathComponent, isOn: Binding(
                        get: { state.selection.contains(item.url) },
                        set: { selected in
                            if selected && state.selection.count < state.limit { state.selection.insert(item.url) }
                            if !selected { state.selection.remove(item.url) }
                        }
                    )).toggleStyle(.checkbox).labelsHidden()
                    .disabled(state.selection.count >= state.limit && !state.selection.contains(item.url))
                }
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
                    Button("Ignore") { state.selection.remove(item.url); Records().ignore(item.url); state.hidden = Records().ignored }.help("Ignore this path in future cleanup reviews")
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

private extension ReviewPane {
    func selectionBar(_ items: [Finding]) -> some View {
        let eligible = items.filter { $0.ticket != nil }
        let selected = eligible.filter { state.selection.contains($0.url) }
        return HStack {
            if !state.outcomes.isEmpty {
                Button("Last receipt") { state.showBatch = true }
            }
            Spacer()
            Button(eligible.count > state.limit ? "Select first 100" : "Select eligible") {
                state.selection = Set(eligible.prefix(state.limit).map(\.url))
            }.disabled(eligible.isEmpty)
            Button("Clear") { state.selection.removeAll() }.disabled(selected.isEmpty).studioElement("review.clear", "Clear selection")
            Button("Review selected (\(selected.count))") {
                state.batch = selected
                state.outcomes.removeAll()
                state.showBatch = true
            }.disabled(selected.isEmpty).buttonStyle(.borderedProminent)
        }.padding(.horizontal, 12).padding(.bottom, 8)
    }

    var batchReview: some View {
        let complete = !state.outcomes.isEmpty
        let moving = state.moving != nil
        let count = state.outcomes.compactMap(\.destination).count
        return VStack(alignment: .leading, spacing: 12) {
            Text(complete ? "Moved \(count) of \(state.outcomes.count) to Trash" : "Review \(state.batch.count) selected files")
                .font(.title2.bold())
            if complete {
                List(state.outcomes) { result in
                    VStack(alignment: .leading) {
                        Text(result.source.path).textSelection(.enabled)
                        if let url = result.destination {
                            Button("Show in Trash") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        } else { Text(result.failure ?? "Check Trash").foregroundStyle(.orange) }
                    }
                }
            } else {
                Text("Check every file. Restore files in Finder before emptying Trash. Stopping leaves completed moves in place.")
                List(state.batch) { item in
                    VStack(alignment: .leading) {
                        Text(item.url.path).textSelection(.enabled)
                        Text(item.reason + " · " + item.bytes.formatted(.byteCount(style: .file))).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                if moving {
                    ProgressView().controlSize(.small)
                    Button("Stop after current file") { state.moving?.cancel() }
                } else {
                    Button(complete ? "Done" : "Cancel") { state.showBatch = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if !complete {
                        Text(state.batch.reduce(Int64.zero) { $0 + $1.bytes }.formatted(.byteCount(style: .file)))
                        Button("Move selected to Trash", role: .destructive) { confirmBatch() }
                    }
                }
            }
        }.frame(width: 520, height: 420).padding(24)
    }

    func confirmBatch() {
        guard state.moving == nil, !duplicates, !state.batch.isEmpty, state.batch.count <= state.limit else { return }
        let tickets = state.batch.compactMap(\.ticket)
        guard tickets.count == state.batch.count else { return }
        let work = Task.detached(priority: .userInitiated) { trashSelection(tickets) }
        state.moving = work
        Task { @MainActor in
            let results = await work.value
            let done = Set(results.filter { $0.destination != nil }.map(\.source))
            let bytes = state.batch.filter { done.contains($0.url) }.reduce(Int64.zero) { $0 + $1.bytes }
            state.outcomes = results
            state.selection.removeAll()
            state.receipt = nil
            state.report?.items.removeAll { done.contains($0.url) }
            state.message = done.count == results.count ? nil : "Some moves failed or stopped. See the last receipt."
            if !done.isEmpty {
                Records().record(ActivityRecord("Moved to Trash", done.count, bytes))
                for url in done { moved(url) }
            }
            state.moving = nil
        }
    }
}
