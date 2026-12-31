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
    @Published var plan: KeepPlan?
    @Published var planning = false
    @Published var movedCount = 0
    let limit = 100
    var records = Records()
    var perform: @Sendable (TrashTicket) throws -> URL = { try sendToTrash($0) }
    func resetSelection() {
        plan = nil
        movedCount = 0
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
                records.record(ActivityRecord(duplicates ? "Duplicate matches" : "Cleanup candidates", found.items.count, found.items.reduce(0) { $0 + $1.bytes }))
            }
            catch is CancellationError { message = "Stopped. No files moved." }
            catch { message = error.localizedDescription }
        }
    }
}

// Duplicate selection and moves. Nothing here selects on its own.
extension ReviewState {
    /// Whole groups, so a selection never reaches a file that is not on screen.
    func duplicateGroups() -> [[Finding]] {
        var groups: [[Finding]] = []
        for item in report?.items ?? [] {
            if groups.last?.first?.group == item.group { groups[groups.count - 1].append(item) }
            else { groups.append([item]) }
        }
        guard !query.isEmpty else { return groups }
        return groups.filter { group in group.contains { $0.url.path.localizedStandardContains(query) } }
    }

    func canSelect(_ item: Finding, in group: [Finding]) -> Bool {
        item.ticket != nil && group.contains { $0.url != item.url && !selection.contains($0.url) }
    }

    func setSelected(_ item: Finding, _ on: Bool, in group: [Finding]) {
        guard moving == nil else { return }
        message = nil
        if !on { selection.remove(item.url) }
        else if canSelect(item, in: group) { selection.insert(item.url) }
    }

    /// Replaces the selection, within the groups on screen.
    func selectAll(but keep: KeepChoice) {
        guard moving == nil else { return }
        message = nil
        let groups = duplicateGroups()
        let blocked = Set(groups.joined().filter { $0.ticket == nil }.map(\.url))
        selection = selectAllBut(keep, in: groups.map { $0.map { DatedFile(url: $0.url, date: $0.modified) } })
            .subtracting(blocked)
    }

    /// Checks the selection against the disk, then asks. Nothing moves here.
    func prepareMove() {
        guard moving == nil, !planning, let report, !selection.isEmpty else { return }
        let chosen = selection
        var groups: [Int: [KeepFile]] = [:]
        for item in report.items { groups[item.group, default: []].append(KeepFile(url: item.url, ticket: item.ticket)) }
        let files = groups.sorted { $0.key < $1.key }.map(\.value)
        planning = true
        message = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                planKeepOne(groups: files, selected: chosen, kind: .identical)
            }.value
            planning = false
            guard chosen == selection, job == nil else { return }
            switch result {
            case .success(let value):
                plan = value
                outcomes.removeAll()
                movedCount = 0
                showBatch = true
            case .failure(let refusal): message = refusal.message
            }
        }
    }

    func moveDuplicates(moved: @escaping ([URL]) -> Void) {
        guard moving == nil, let plan else { return }
        let perform = perform
        let progress: @Sendable () -> Void = { [weak self] in Task { @MainActor in self?.movedCount += 1 } }
        // The handle is the task that runs the move, so Stop cancels the move itself.
        let work = Task.detached(priority: .userInitiated) {
            moveKeepingOne(plan) { ticket in
                let destination = try perform(ticket)
                progress()
                return destination
            }
        }
        moving = work
        Task {
            let results = await work.value
            let done = Set(results.filter { $0.destination != nil }.map(\.source))
            let bytes = (report?.items ?? []).filter { done.contains($0.url) }.reduce(Int64.zero) { $0 + $1.bytes }
            outcomes = results
            self.plan = nil
            selection.removeAll()
            forget(done)
            message = done.count == results.count ? nil : "Some files were kept. See the last receipt."
            if !done.isEmpty {
                records.record(ActivityRecord("Moved to Trash", done.count, bytes))
                // After forget, so the owner no longer finds these files in these results.
                moved(Array(done))
            }
            moving = nil
        }
    }

    /// True when files moved elsewhere are listed here, so the comparison has to start again.
    /// A running move keeps its results, its Stop button and `busy`: it drops vanished files itself when it ends.
    func isOutdated(without gone: Set<URL>) -> Bool {
        moving == nil && report?.items.contains { gone.contains($0.url.standardizedFileURL) } == true
    }

    /// Drops moved and vanished files, and groups that no longer hold two.
    private func forget(_ done: Set<URL>) {
        guard var next = report else { return }
        next.items.removeAll { item in
            var info = stat()
            return done.contains(item.url) || (lstat(item.url.path, &info) != 0 && errno == ENOENT)
        }
        let counts = next.items.reduce(into: [Int: Int]()) { $0[$1.group, default: 0] += 1 }
        next.items.removeAll { counts[$0.group, default: 0] < 2 }
        next.groups = counts.values.filter { $0 > 1 }.count
        report = next
    }
}

struct ReviewPane: View {
    let root: URL
    let duplicates: Bool
    @ObservedObject var state: ReviewState
    let moved: ([URL]) -> Void

    private var scopeDescription: String? {
        guard root.path == "/" else { return nil }
        return duplicates ? "Compare local files in Desktop, Documents, Downloads, Pictures, Movies and Music."
            : "Review older files in your caches, logs and Downloads. You choose what goes to Trash."
    }
    var body: some View {
        VStack(spacing: 0) {
            if let report = state.report {
                VStack(spacing: 0) {
                    if duplicates { DuplicateResults(root: root, report: report, state: state) }
                    else { findings(report) }
                }.atlasPanel()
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
        .sheet(isPresented: $state.showBatch, onDismiss: { state.plan = nil }) {
            Group {
                if duplicates { DuplicateReview(state: state, moved: moved) }
                else { batchReview }
            }.interactiveDismissDisabled(state.moving != nil)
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
                            moved([item.url])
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
        let visible = report.visibleItems(ignoring: state.hidden)
        let items = visible.filter { state.query.isEmpty || $0.url.path.localizedStandardContains(state.query) }
        HStack {
            Text("\(visible.count) \(visible.count == 1 ? "candidate" : "candidates")").font(.headline)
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
        selectionBar(items)
        List(items) { item in
            HStack(spacing: 12) {
                if item.ticket != nil {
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
                    Text(item.reason).font(.caption.weight(.medium)).foregroundStyle(Pane.cleanup.light)
                    Text(item.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(item.url.deletingLastPathComponent().path).foregroundStyle(.secondary)
                        .font(.caption).lineLimit(1).truncationMode(.middle)
                }.help(item.url.path)
                Spacer()
                Text(item.bytes.formatted(.byteCount(style: .file))).monospacedDigit()
                Button("Reveal") { reveal(item) }
                Button("Ignore") { state.selection.remove(item.url); Records().ignore(item.url); state.hidden = Records().ignored }.help("Ignore this path in future cleanup reviews")
                if item.ticket != nil {
                    Button("Review…") { state.pending = item }
                } else { Text("Protected").help("File status or location prevents moving this item") }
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
            if !state.hidden.isEmpty { Button("Reset ignored (\(state.hidden.count))") { Records().resetIgnored(); state.hidden.removeAll() } }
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
                moved(Array(done))
            }
            state.moving = nil
        }
    }
}

private func byteText(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
private func fileCount(_ count: Int) -> String { "\(count.formatted()) \(count == 1 ? "file" : "files")" }
private func folderText(_ url: URL) -> String { (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath }

private enum DuplicateRow: Identifiable {
    case header(group: Int, files: Int, bytes: Int64, selected: Int)
    case file(Finding, group: [Finding], last: Bool)
    var id: AnyHashable {
        switch self {
        case .header(let group, _, _, _): AnyHashable(group)
        case .file(let item, _, _): AnyHashable(item.url)
        }
    }
}

struct DuplicateResults: View {
    let root: URL
    let report: ReviewReport
    @ObservedObject var state: ReviewState

    var body: some View {
        let groups = state.duplicateGroups()
        // One flat lazy list, so a group with thousands of copies stays as cheap as many small ones.
        let rows = groups.flatMap { group -> [DuplicateRow] in
            [.header(group: group[0].group, files: group.count, bytes: group[0].bytes,
                     selected: group.filter { state.selection.contains($0.url) }.count)]
                + group.enumerated().map { .file($0.element, group: group, last: $0.offset == group.count - 1) }
        }
        let chosen = report.items.filter { state.selection.contains($0.url) }
        let busy = state.moving != nil || state.planning
        HStack {
            Text("\(report.groups.formatted()) matching \(report.groups == 1 ? "group" : "groups")").font(.headline)
            Spacer()
            TextField("Filter paths", text: $state.query).textFieldStyle(.roundedBorder).frame(width: 180)
                .help("Shows every file of a group with a matching path")
            Button("Refresh") { state.run(root, duplicates: true) }.disabled(busy).studioElement("review.refresh", "Refresh results")
        }.padding(14)
        if let message = state.message {
            Text(message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 8)
        }
        HStack {
            Button("Select all but newest") { state.selectAll(but: .newest) }
                .disabled(groups.isEmpty || busy).studioElement("duplicates.newest", "Select all but newest")
            Button("Select all but oldest") { state.selectAll(but: .oldest) }
                .disabled(groups.isEmpty || busy).studioElement("duplicates.oldest", "Select all but oldest")
            Button("Clear selection") { state.selection.removeAll(); state.message = nil }
                .disabled(state.selection.isEmpty || busy).studioElement("review.clear", "Clear selection")
            Spacer()
            if !state.outcomes.isEmpty { Button("Last receipt") { state.showBatch = true } }
        }.padding(.horizontal, 14).padding(.bottom, 10)
        Divider()
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(rows) { row in
                    switch row {
                    case .header(_, let files, let bytes, let selected): header(files, bytes, selected)
                    case .file(let item, let group, let last): file(item, group, last: last)
                    }
                }
            }.padding(.horizontal, 14).padding(.bottom, 14)
        }.frame(maxHeight: .infinity).overlay {
            if groups.isEmpty {
                Text(report.items.isEmpty ? "No matches found among eligible files" : "No visible matches").foregroundStyle(.secondary)
            }
        }
        Divider()
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(chosen.isEmpty ? "Nothing selected" : "\(fileCount(chosen.count)) selected, \(byteText(chosen.reduce(0) { $0 + $1.bytes }))")
                    .font(.callout.weight(.medium)).monospacedDigit()
                Text("\(groups.count.formatted()) shown · \(report.checked.formatted()) eligible files · \(report.skipped.formatted()) \(report.skipped == 1 ? "entry" : "entries") excluded")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if state.planning { ProgressView().controlSize(.small).accessibilityLabel("Checking the selection") }
            Button(chosen.isEmpty ? "Move to Trash" : "Move \(fileCount(chosen.count)) to Trash") { state.prepareMove() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.delete, modifiers: .command)
                .disabled(chosen.isEmpty || busy).studioElement("duplicates.move", "Move selected duplicates")
        }.padding(12)
    }

    private func header(_ files: Int, _ bytes: Int64, _ selected: Int) -> some View {
        HStack {
            Text("\(files.formatted()) identical files, \(byteText(bytes)) each").font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if selected > 0 { Text("\(selected.formatted()) selected").font(.caption).foregroundStyle(Pane.duplicates.light) }
        }.padding(.horizontal, 12).padding(.vertical, 9)
            .background(.white.opacity(0.11), in: UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12))
            .padding(.top, 14)
    }

    private func file(_ item: Finding, _ group: [Finding], last: Bool) -> some View {
        let selected = state.selection.contains(item.url)
        let allowed = selected || state.canSelect(item, in: group)
        let note = item.blocked ?? (allowed ? nil : "Stays: last copy")
        let name = item.url.lastPathComponent
        let folder = folderText(item.url)
        let date = item.modified?.formatted(date: .abbreviated, time: .shortened) ?? "Date not available"
        return HStack(spacing: 12) {
            Group {
                if item.ticket == nil {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityLabel(item.blocked ?? "Stays in place")
                } else {
                    Toggle("Select \(name) in \(folder), changed \(date)", isOn: Binding(
                        get: { state.selection.contains(item.url) },
                        set: { state.setSelected(item, $0, in: group) }
                    )).toggleStyle(.checkbox).labelsHidden().disabled(!allowed || state.moving != nil)
                        .accessibilityHint(note ?? "")
                }
            }.frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(folder).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.help(item.url.path)
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text(date).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                if let note { Text(note).font(.caption.weight(.semibold)) }
            }.lineLimit(1).fixedSize()
            Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                .accessibilityLabel("Reveal \(name) in Finder")
        }.buttonStyle(.bordered).padding(.horizontal, 12).padding(.vertical, 9)
            .background(selected ? Pane.duplicates.light.opacity(0.14) : .white.opacity(0.045),
                        in: UnevenRoundedRectangle(bottomLeadingRadius: last ? 12 : 0, bottomTrailingRadius: last ? 12 : 0))
            .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.07)).frame(height: 1) }
    }
}

/// Confirmation, progress and receipt of a duplicate move.
struct DuplicateReview: View {
    @ObservedObject var state: ReviewState
    let moved: ([URL]) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if state.moving != nil { progress }
            else if let plan = state.plan { confirmation(plan) }
            else { receipt }
        }.frame(width: 520, height: 440, alignment: .topLeading).padding(24)
    }

    private func row(_ url: URL, detail: String?, warning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            Text(folderText(url)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if let detail { Text(detail).font(.callout).foregroundStyle(warning ? .orange : .secondary).fixedSize(horizontal: false, vertical: true) }
        }.help(url.path).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func list<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView { LazyVStack(alignment: .leading, spacing: 12) { content() }.padding(12) }
            .frame(maxHeight: .infinity).background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private func confirmation(_ plan: KeepPlan) -> some View {
        let sources = plan.sources
        let going = Set(sources)
        let bytes = (state.report?.items ?? []).filter { going.contains($0.url) }.reduce(Int64.zero) { $0 + $1.bytes }
        Text("Move \(fileCount(sources.count)) to Trash?").font(.title2.bold())
        Text("\(byteText(bytes)) in total. At least one copy of each group stays where it is.")
        Text(cloneSpaceNotice + " You can put files back in Finder until you empty the Trash.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        list { ForEach(sources, id: \.self) { row($0, detail: nil) } }
        HStack {
            Button("Cancel") { state.showBatch = false }.keyboardShortcut(.cancelAction)
            Spacer()
            Button("Move \(fileCount(sources.count)) to Trash", role: .destructive) { state.moveDuplicates(moved: moved) }
        }
    }

    @ViewBuilder private var progress: some View {
        let total = state.plan?.sources.count ?? 0
        Text("Moving to Trash").font(.title2.bold())
        ProgressView(value: Double(min(state.movedCount, total)), total: Double(max(total, 1)))
        Text("\(state.movedCount.formatted()) of \(total.formatted()) moved. Each file is checked against the copy that stays.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Spacer()
        Button("Stop after current file") { state.moving?.cancel() }.keyboardShortcut(.cancelAction)
    }

    @ViewBuilder private var receipt: some View {
        let kept = state.outcomes.filter { $0.destination == nil }
        let gone = state.outcomes.filter { $0.destination != nil }
        Text("Moved \(gone.count.formatted()) of \(state.outcomes.count.formatted()) to Trash").font(.title2.bold())
        list {
            if !kept.isEmpty {
                Text("Not moved (\(kept.count.formatted()))").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(kept) { row($0.source, detail: $0.failure ?? "Check Trash", warning: true) }
            }
            if !gone.isEmpty {
                Text("In the Trash (\(gone.count.formatted()))").font(.headline).accessibilityAddTraits(.isHeader)
                    .padding(.top, kept.isEmpty ? 0 : 8)
                ForEach(gone) { result in
                    HStack {
                        row(result.source, detail: nil)
                        if let url = result.destination {
                            Button("Show in Trash") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        }
                    }
                }
            }
        }
        Button("Done") { state.showBatch = false }.keyboardShortcut(.cancelAction)
    }
}
