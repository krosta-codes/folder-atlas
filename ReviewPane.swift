import SwiftUI
import AppKit

@MainActor final class ReviewState: ObservableObject {
    @Published var report: ReviewReport?
    @Published var job: Task<ReviewReport, Error>?
    @Published var hidden = Set<URL>()
    @Published var message: String?
    @Published var pending: Finding?
    @Published var receipt: URL?
    @Published var query = ""

    func run(_ root: URL, duplicates: Bool) {
        guard job == nil else { return }
        report = nil
        message = nil
        let work = Task.detached(priority: .utility) { try review(root, duplicates: duplicates) }
        job = work
        Task {
            defer { job = nil }
            do { report = try await work.value }
            catch is CancellationError { message = "Stopped. No files moved." }
            catch { message = error.localizedDescription }
        }
    }
}

struct ReviewPane: View {
    let root: URL
    let duplicates: Bool
    let moved: () -> Void
    @StateObject private var state = ReviewState()

    var body: some View {
        VStack(spacing: 0) {
            if let report = state.report {
                findings(report)
            } else {
                Spacer()
                if let job = state.job {
                    ProgressView().padding()
                    Text(duplicates ? "Comparing local files…" : "Checking file ages and locations…")
                    Button("Stop") { job.cancel() }.keyboardShortcut(.cancelAction).padding()
                } else {
                    Image(systemName: duplicates ? "doc.on.doc" : "checklist")
                        .font(.system(size: 40)).foregroundStyle(.teal).padding()
                    Text(duplicates ? "Find identical files" : "Review older files").font(.title2.bold())
                    Text(state.message ?? (duplicates
                        ? "Compare eligible local files by content. Matches are grouped for inspection in Finder."
                        : "Look for old caches, logs, temporary files and installers. Review each file before moving it to Trash."))
                        .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 450).padding()
                    Button(duplicates ? "Compare Files" : "Find Candidates") { state.run(root, duplicates: duplicates) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
                Spacer()
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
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
                            state.message = nil
                            state.report?.items.removeAll { $0.url == item.url }
                            moved()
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
        let items = report.items.filter {
            !state.hidden.contains($0.url) && (state.query.isEmpty || $0.url.path.localizedStandardContains(state.query))
        }
        HStack {
            Text(duplicates ? "\(report.groups) matching \(report.groups == 1 ? "group" : "groups")" : "\(report.items.count) \(report.items.count == 1 ? "candidate" : "candidates")").font(.headline)
            Spacer()
            TextField("Filter paths", text: $state.query).textFieldStyle(.roundedBorder).frame(width: 180)
            Button("Refresh") { state.run(root, duplicates: duplicates) }
        }.padding(14)
        if let message = state.message { Text(message).foregroundStyle(.orange).padding(8) }
        if let receipt = state.receipt {
            HStack {
                Text("Moved to Trash · " + receipt.path).lineLimit(1).truncationMode(.middle).help(receipt.path)
                Button("Show in Trash") { NSWorkspace.shared.activateFileViewerSelecting([receipt]) }
            }.padding(8)
        }
        List(items) { item in
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.reason).font(.caption.weight(.medium)).foregroundStyle(.teal)
                    Text(item.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(item.url.deletingLastPathComponent().path).foregroundStyle(.secondary)
                        .font(.caption).lineLimit(1).truncationMode(.middle)
                }.help(item.url.path)
                Spacer()
                Text(item.bytes.formatted(.byteCount(style: .file))).monospacedDigit()
                Button("Reveal") { reveal(item) }
                if !duplicates {
                    Button("Ignore") { state.hidden.insert(item.url) }.help("Hide for this review")
                    if item.ticket != nil {
                        Button("Review…") { state.pending = item }
                    } else { Text("Protected").help("File status or location prevents moving this item") }
                }
            }.buttonStyle(.bordered).padding(.vertical, 6)
        }.overlay {
            if items.isEmpty {
                Text(report.items.isEmpty ? "No matches found among eligible files" : "No visible matches").foregroundStyle(.secondary)
            }
        }
        Divider()
        HStack {
            Text("\(items.count) shown · \(report.checked) eligible files · \(report.skipped) \(report.skipped == 1 ? "entry" : "entries") excluded")
            Spacer()
            if !state.hidden.isEmpty { Button("Show ignored (\(state.hidden.count))") { state.hidden.removeAll() } }
        }.font(.callout).foregroundStyle(.secondary).padding(12)
    }
}
