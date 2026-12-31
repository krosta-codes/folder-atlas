import InterfaceStudio
import SwiftUI

/// Where the zoom starts or ends. Set right before the folder changes, read by both transitions.
private final class MapCamera: ObservableObject {
    private(set) var inward = true
    private(set) var scale: CGFloat = 0.35
    private(set) var offset = CGSize.zero
    var size = CGSize.zero

    func aim(_ disk: AtlasDisk?, inward: Bool) {
        self.inward = inward
        guard let disk, size.width > 0, size.height > 0 else { scale = 0.35; offset = .zero; return }
        scale = min(0.9, max(0.14, disk.radius * 2 / min(size.width, size.height)))
        offset = CGSize(width: disk.x - size.width / 2, height: disk.y - size.height / 2)
    }
}

private struct MapZoom: Transition {
    let camera: MapCamera
    func body(content: Content, phase: TransitionPhase) -> some View {
        // The inner folder shrinks into its circle, the outer one grows until that circle fills the view.
        let inner = (phase == .willAppear) == camera.inward
        let scale = phase.isIdentity ? 1 : inner ? camera.scale : 1 / camera.scale
        let shift = phase.isIdentity ? 0 : inner ? 1 : -1 / camera.scale
        content.scaleEffect(scale)
            .offset(x: camera.offset.width * shift, y: camera.offset.height * shift)
            .opacity(phase.isIdentity ? 1 : 0)
    }
}

struct SpaceMapPane: View {
    @ObservedObject var model: Model
    @StateObject private var camera = MapCamera()
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("reduceAtlasMotion") private var reducePreference = false

    private var motion: Animation? {
        reduced || reducePreference || ProcessInfo.processInfo.isLowPowerModeEnabled ? nil : .smooth(duration: 0.38)
    }
    private func name(_ url: URL) -> String { url.path == "/" ? "My Mac" : url.lastPathComponent }

    private func back(to index: Int, _ atlas: FolderIndex) {
        let trail = model.mapTrail
        guard index < trail.count - 1 else { return }
        let parent = trail[index], child = trail[index + 1]
        let rows = atlas.node(parent)?.entries(in: parent) ?? []
        camera.aim(packedDisks(rows, allocated: model.allocated, size: camera.size).first { $0.entry.url.path == child.path }, inward: false)
        model.mapOpen(Array(trail.prefix(index + 1)))
    }

    var body: some View {
        if let atlas = model.atlas, let folder = model.mapTrail.last, let node = atlas.node(folder) {
            VStack(spacing: 10) {
                header(atlas)
                GeometryReader { proxy in
                    ZStack {
                        AtlasBubbles(rows: node.entries(in: folder), allocated: model.allocated) { disk, size in
                            guard disk.entry.folder else {
                                NSWorkspace.shared.activateFileViewerSelecting([disk.entry.url])
                                return
                            }
                            camera.size = size
                            camera.aim(disk, inward: true)
                            model.mapOpen(model.mapTrail + [disk.entry.url])
                        }
                        .id(folder)
                        .transition(MapZoom(camera: camera))
                    }
                    .animation(motion, value: folder)
                    .onAppear { camera.size = proxy.size }
                    .onChange(of: proxy.size) { _, size in camera.size = size }
                }
                .padding(9)
                .background(.quaternary.opacity(0.35))
                .clipShape(RoundedRectangle(cornerRadius: 18))
                footer(node)
            }.padding(16).atlasPanel()
        } else {
            VStack {
                AtlasIntro(pane: .overview, message: model.error ?? "Scan once, then explore your folders as circles without waiting.", label: "Scan My Mac") { model.mapScan(startupDisk) }
                Button("Choose Folder…") { model.mapChoose() }.padding(.top)
            }
        }
    }

    private func header(_ atlas: FolderIndex) -> some View {
        HStack(spacing: 8) {
            Button { back(to: model.mapTrail.count - 2, atlas) } label: { Label("Back", systemImage: "chevron.left") }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(model.mapTrail.count < 2)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(Array(model.mapTrail.enumerated()), id: \.element) { index, url in
                        if index > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                        Button(name(url)) { back(to: index, atlas) }
                            .buttonStyle(AtlasPress()).lineLimit(1)
                            .fontWeight(index == model.mapTrail.count - 1 ? .semibold : .regular)
                            .foregroundStyle(index == model.mapTrail.count - 1 ? .primary : .secondary)
                    }
                }
            }.defaultScrollAnchor(.trailing).defaultScrollAnchor(.leading, for: .alignment)
            if model.mapPending != nil { ProgressView().controlSize(.small) }
            Button("Rescan") { model.mapScan(atlas.root) }
            Button("Choose Folder…") { model.mapChoose() }
            Button("List") { model.mapList() }
        }
    }

    private func footer(_ node: FolderNode) -> some View {
        let shown = min(14, node.rows.filter { (model.allocated ? $0.allocated : $0.bytes) > 0 }.count)
        return HStack {
            Text((model.allocated ? node.allocated : node.bytes).formatted(.byteCount(style: .file)) + " in \(node.files.formatted()) \(node.files == 1 ? "file" : "files")")
            if node.items > shown { Text("· \((node.items - shown).formatted()) smaller items not drawn") }
            Spacer()
            if model.mapStale { Text("Files moved since this scan. Rescan to update sizes.").foregroundStyle(.orange) }
        }.font(.callout).foregroundStyle(.secondary)
    }
}
