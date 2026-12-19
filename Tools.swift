import InterfaceStudio
import SwiftUI
import AppKit

enum Tool: String, CaseIterable, Identifiable {
    case smart = "Smart Scan", bubbles = "Space Map", similar = "Similar Photos"
    case apps = "Applications", performance = "Performance", protection = "Protection"
    case browser = "Browser Privacy", mail = "Mail Attachments", models = "AI Models", cloud = "Cloud Storage"
    case automation = "Automation", developer = "Developer", search = "Find Files"
    case activity = "Activity", assistant = "Assistant"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .automation: "calendar.badge.clock"
        case .developer: "hammer.fill"
        case .search: "magnifyingglass"
        case .smart: "sparkle.magnifyingglass"
        case .bubbles: "circle.hexagongrid.fill"
        case .similar: "photo.on.rectangle.angled"
        case .apps: "square.grid.2x2.fill"
        case .performance: "gauge.with.dots.needle.67percent"
        case .protection: "shield.lefthalf.filled"
        case .browser: "globe"
        case .mail: "envelope.fill"
        case .models: "cpu"
        case .cloud: "icloud.fill"
        case .activity: "clock.arrow.circlepath"
        case .assistant: "bubble.left.and.text.bubble.right.fill"
        }
    }
}

struct ToolPane: View {
    let tool: Tool
    @ObservedObject var model: Model
    @ViewBuilder var body: some View {
        switch tool {
        case .automation: AutomationPane(model: model)
        case .search: SearchPane(draft: $model.searchDraft)
        case .developer: DeveloperPane(reviewCaches: { url in
            model.tool = nil
            model.scan([url])
            model.pane = .cleanup
        })
        case .smart: SmartPane(model: model)
        case .apps: ApplicationsPane()
        case .performance: PerformancePane()
        case .similar: SimilarPane()
        case .protection: ProtectionPane()
        case .activity: ActivityPane()
        case .assistant: AssistantPane(model: model)
        case .bubbles:
            if model.stale {
                Button("Rescan to refresh map") { model.mapGo(model.trail) }
            } else if let report = model.result, let root = model.trail.last {
                VStack(spacing: 10) {
                    HStack {
                        Button { model.mapGo(Array(model.trail.dropLast())) } label: { Label("Back", systemImage: "chevron.left") }
                            .disabled(model.trail.count < 2)
                        Text(root.path == "/" ? "My Mac" : root.lastPathComponent).font(.headline).lineLimit(1)
                        Spacer()
                        Button("Choose Folder…") { model.choose() }
                        Button("List") { model.tool = nil; model.pane = .overview }
                    }
                    AtlasBubbles(rows: report.rows, allocated: model.allocated) { entry in
                        if entry.folder { model.mapGo(model.trail + [entry.url]) }
                        else { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
                    }
                }.padding(16).atlasPanel()
            } else {
                VStack {
                    AtlasIntro(pane: .overview, message: model.error ?? "See your largest folders as circles. Select one to explore inside.", label: "Scan My Mac") { model.mapGo([startupDisk]) }
                    Button("Choose Folder…") { model.choose() }.padding(.top)
                }
            }
        case .browser: LibraryReviewPane(kind: "browser")
        case .cloud: LibraryReviewPane(kind: "cloud")
        case .mail: LibraryReviewPane(kind: "mail")
        case .models: LibraryReviewPane(kind: "models")
        }
    }
}

struct SmartPane: View {
    @ObservedObject var model: Model
    var body: some View {
        if let scan = model.smart {
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    if model.stale { Text("Files have changed. Storage and duplicate totals reflect the last scan.").foregroundStyle(.orange) }
                    Label("Scan complete", systemImage: "checkmark.circle.fill").font(.title.bold()).foregroundStyle(.mint)
                    Text("\(scan.storage.files.formatted()) files measured · \(scan.storage.unreadable) unreadable entries").foregroundStyle(.secondary)
                    if let suggestion = Records().recommend(model.cleanup.report) {
                        Button { model.tool = nil; model.pane = .cleanup } label: {
                            Label(suggestion, systemImage: "lightbulb.fill").foregroundStyle(.yellow)
                        }.buttonStyle(.plain)
                    }
                    row("Storage", "internaldrive", scan.storage.total.formatted(.byteCount(style: .file))) { model.tool = nil; model.pane = .overview }
                    row("Largest files", "chart.bar.fill", "\(scan.storage.largest.count) ranked") { model.tool = nil; model.pane = .largest }
                    row("Cleanup", "sparkles", model.cleanup.report.map { let count = $0.visibleItems(ignoring: Records().ignored).count; return "\(count) \(count == 1 ? "candidate" : "candidates")" } ?? "Review unavailable") { model.tool = nil; model.pane = .cleanup }
                    row("Duplicates", "square.on.square", model.duplicates.report.map { "\($0.groups) \($0.groups == 1 ? "group" : "groups")" } ?? (scan.compared ? "Review unavailable" : "Skipped")) { model.tool = nil; model.pane = .duplicates }
                    Text("Review the results before taking action. Smart Scan only inspects files.").foregroundStyle(.secondary)
                    controls
                }.padding(18)
            }.atlasPanel()
        } else {
            VStack(spacing: 17) {
                AtlasArt(pane: .overview).studioElement("smart.art", "Scan artwork")
                StudioText("smart.title", "Smart Scan").font(.largeTitle.bold())
                Group {
                    if let error = model.error { Text(error) }
                    else { StudioText("smart.description", "Map your startup disk and review caches, logs and downloads in one pass.") }
                }.frame(maxWidth: 410).multilineTextAlignment(.center)
                controls
            }
        }
    }
    private var controls: some View {
        VStack(spacing: 12) {
            Toggle("Compare files for duplicates this time", isOn: $model.compareNext).studioElement("smart.compare", "Duplicate comparison")
            if model.compareNext {
                Text("Reads eligible files in Desktop, Documents, Downloads, Pictures, Movies and Music.")
                    .multilineTextAlignment(.center).font(.caption).foregroundStyle(.secondary)
            }
            Button { model.startSmart(model.compareNext) } label: { StudioText("smart.button.title", "Run Smart Scan") }
                .buttonStyle(AtlasAction(pane: .overview)).studioElement("smart.button", "Scan button")
        }.frame(maxWidth: .infinity)
    }
    func row(_ title: String, _ symbol: String, _ detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: symbol).font(.headline)
                Spacer()
                Text(detail).foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
            }.padding(17).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain).studioElement("smart.row." + title, title)
    }
}

struct ActivityPane: View {
    @AppStorage("activity") private var data = Data()
    @AppStorage("saveActivity") private var save = true
    @ObservedObject private var memory = ActivityMemory.shared
    var body: some View {
        let records = (try? JSONDecoder().decode([ActivityRecord].self, from: data)) ?? []
        VStack(alignment: .leading, spacing: 15) {
            Toggle("Keep the last 100 activity summaries on this Mac", isOn: $save).studioElement("activity.save", "Activity preference")
            Text("Saves dates, counts, sizes and cleanup category preferences. Clear history resets recommendations.").foregroundStyle(.secondary)
            let disks = records.filter { $0.kind == "Startup disk" }
            if disks.count >= 2 {
                DiskTrend(records: disks).studioElement("activity.chart", "Storage chart")
                let delta = disks[0].bytes - disks[1].bytes
                Text("Since previous disk scan  " + (delta >= 0 ? "+" : "") + delta.formatted(.byteCount(style: .file))).font(.headline)
            }
            List(records) { record in
                HStack {
                    VStack(alignment: .leading) {
                        Text(record.kind).fontWeight(.semibold)
                        Text(record.time.formatted()).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(record.files.formatted()) files")
                    Text(record.bytes.formatted(.byteCount(style: .file))).frame(width: 105, alignment: .trailing)
                }.padding(.vertical, 6)
            }.scrollContentBackground(.hidden).overlay { if records.isEmpty { Text("Completed scans will appear here.") } }
            HStack {
                Button("Reset ignored files (\(Records().ignored.count))") { Records().resetIgnored(); memory.objectWillChange.send() }
                Spacer()
                Button("Clear history", role: .destructive) { Records().clear() }.disabled(records.isEmpty)
            }
        }.padding(18).atlasPanel()
    }
}
@MainActor final class ActivityMemory: ObservableObject { static let shared = ActivityMemory() }

@MainActor final class GuideState: ObservableObject {
    @Published var prompt = ""
    @Published var response = ""
    @Published var running = false
    func ask(_ facts: String) {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !running else { return }
        running = true
        Task {
            defer { running = false }
            response = await Guide.answer(question: String(text.prefix(800)), facts: facts)
        }
    }
}

struct AssistantPane: View {
    @ObservedObject var model: Model
    @StateObject private var guide = GuideState()
    var body: some View {
        let facts = model.result.map { "\($0.files) files · \($0.total.formatted(.byteCount(style: .file))) · \($0.unreadable) unreadable entries." } ?? "No storage scan yet."
        VStack(alignment: .leading, spacing: 16) {
            Label("Storage assistant", systemImage: "sparkles").studioElement("assistant.title", "Assistant heading").font(.title.bold())
            Text("Provider: \(Guide.providerLabel). Ask shares your question and scan totals with this provider. The assistant cannot change files.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(facts).font(.headline)
            ScrollView {
                Text(guide.response.isEmpty ? "Ask about your storage, or open a tool below." : guide.response)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            HStack {
                TextField("How can I review large files?", text: $guide.prompt).studioElement("assistant.prompt", "Question field").textFieldStyle(.roundedBorder)
                    .onSubmit { guide.ask(facts) }
                Button(guide.running ? "Thinking…" : "Ask") { guide.ask(facts) }.disabled(guide.running || guide.prompt.isEmpty)
            }
            HStack {
                Button("Find files locally") {
                    model.searchDraft = guide.prompt
                    model.tool = .search
                }.help("Use your question as a local file search without sending it to the assistant provider")
                Button("Smart Scan") { model.tool = .smart }
                Button("Largest files") { model.tool = nil; model.pane = .largest }
                Button("Cleanup") { model.tool = nil; model.pane = .cleanup }
            }
        }.padding(24).atlasPanel()
    }
}
