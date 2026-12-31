import InterfaceStudio
import SwiftUI

@MainActor private final class SearchSession: ObservableObject {
    @Published var text = ""
    @Published var status = ""
    @Published var results = [Entry]()
    @Published var job: Task<[Entry], Error>?
    func run() {
        guard job == nil, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let query = FileRequest(text)
        let roots = reviewLocations(home: FileManager.default.homeDirectoryForCurrentUser, duplicates: true)
        results = []
        status = "Searching local filenames and sizes…"
        let task = Task.detached(priority: .utility) { try query.search(roots) }
        job = task
        Task {
            defer { job = nil }
            do {
                results = try await task.value
                status = "\(results.count) results · Up to 100 largest accessible matches · Click to reveal in Finder"
            } catch { status = error is CancellationError ? "Stopped" : error.localizedDescription }
        }
    }
}

struct SearchPane: View {
    @Binding var draft: String
    @StateObject private var session = SearchSession()
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Find on this Mac", systemImage: "magnifyingglass").font(.title.bold()).studioElement("search.title", "Search heading")
            Text("Search Desktop, Documents, Downloads, Pictures, Music and Movies locally. Skips hidden, protected and known cloud locations. No question or filename leaves this Mac.").foregroundStyle(.secondary)
            HStack {
                TextField("Videos over 500 MB older than 90 days", text: $session.text).textFieldStyle(.roundedBorder).studioElement("search.field", "Search field")
                    .disabled(session.job != nil).onSubmit { session.run() }
                if let job = session.job { Button("Stop") { job.cancel() } }
                else { Button("Find") { session.run() }.buttonStyle(.borderedProminent) }
            }
            HStack {
                ForEach(["Large videos","PDFs older than 60 days","Audio over 20 MB","Files named mix"], id: \.self) { example in
                    Button(example) { session.text = example }.studioElement("search.example.\(example)", "\(example)")
                }
            }.disabled(session.job != nil)
            Text(session.status).font(.caption)
            List(session.results) { item in
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(item.url.lastPathComponent).lineLimit(1)
                            Text(item.url.deletingLastPathComponent().path).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(item.bytes.formatted(.byteCount(style: .file)))
                    }.contentShape(Rectangle())
                }.buttonStyle(AtlasPress())
            }.scrollContentBackground(.hidden)
        }.padding(20).atlasPanel().onAppear {
            if !draft.isEmpty { session.text = draft; draft = "" }
        }.onDisappear { session.job?.cancel() }
    }
}
