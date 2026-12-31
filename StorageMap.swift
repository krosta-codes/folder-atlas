import SwiftUI

private let atlasPalette: [Color] = [
    Color(red: 0.02, green: 0.48, blue: 0.46),
    Color(red: 0.32, green: 0.34, blue: 0.76),
    Color(red: 0.77, green: 0.30, blue: 0.27),
    Color(red: 0.14, green: 0.42, blue: 0.62),
    Color(red: 0.55, green: 0.30, blue: 0.66),
    Color(red: 0.61, green: 0.40, blue: 0.10),
    Color(red: 0.26, green: 0.47, blue: 0.25)
]

func atlasColor(_ index: Int) -> Color {
    atlasPalette.indices.contains(index) ? atlasPalette[index] : Color(white: 0.43)
}

private final class MapHover: ObservableObject {
    @Published var index: Int?
}

private struct MapPart: Identifiable {
    let id: Int
    let row: Entry?
    let title: String
    let bytes: Int64
    let fraction: Double

    var percent: String {
        fraction < 0.01 ? "<1%" : fraction.formatted(.percent.precision(.fractionLength(0)))
    }
    var summary: String {
        "\(title) · \(bytes.formatted(.byteCount(style: .file))) · \(percent)"
    }
}

struct StorageMap: View {
    private let parts: [MapPart]
    private let open: (Entry) -> Void
    @StateObject private var hover = MapHover()
    @StateObject private var grown = AtlasFlag()

    init(rows: [Entry], allocated: Bool, open: @escaping (Entry) -> Void) {
        self.open = open
        func size(_ row: Entry) -> Int64 { allocated ? row.allocated : row.bytes }
        let sorted = rows.filter { size($0) > 0 }.sorted {
            size($0) == size($1) ? $0.url.path < $1.url.path : size($0) > size($1)
        }
        let sum = sorted.reduce(Int64.zero) { $0 + size($1) }
        var segments = sorted.prefix(7).enumerated().map { index, row in
            MapPart(id: index, row: row, title: row.url.lastPathComponent,
                    bytes: size(row), fraction: Double(size(row)) / Double(sum))
        }
        if sorted.count > 7 {
            let other = sorted.dropFirst(7).reduce(Int64.zero) { $0 + size($1) }
            segments.append(MapPart(id: 7, row: nil, title: "\(sorted.count - 7) more",
                                    bytes: other, fraction: Double(other) / Double(sum)))
        }
        parts = segments
    }

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                if parts.isEmpty {
                    Text("No measured bytes").font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary)
                }
                ForEach(parts) { part in
                    let width = proxy.size.width * part.fraction
                    Group {
                        if let row = part.row {
                            Button { open(row) } label: { tile(part, width: width) }
                                .buttonStyle(AtlasPress())
                                .accessibilityLabel(part.summary)
                                .accessibilityHint(row.folder ? "Explore folder" : "Reveal in Finder")
                        } else {
                            tile(part, width: width)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(part.summary)
                        }
                    }
                    .help(part.summary)
                    .onHover { inside in
                        if inside { hover.index = part.id }
                        else if hover.index == part.id { hover.index = nil }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .mask(alignment: .leading) {
                Rectangle().scaleEffect(x: grown.on || !AtlasMotion.allowed ? 1 : 0.02, anchor: .leading)
            }
        }
        .onAppear { withAnimation(AtlasMotion.animation(AtlasMotion.fill.delay(0.15))) { grown.on = true } }
        .frame(height: 60)
        .onDisappear { hover.index = nil }
    }

    private func tile(_ part: MapPart, width: CGFloat) -> some View {
        Rectangle()
            .fill(atlasColor(part.id).gradient)
            .overlay {
                if width >= 46 {
                    VStack(spacing: 2) {
                        if width >= 95 {
                            Text(part.title).lineLimit(1).truncationMode(.middle)
                        }
                        Text(part.percent).monospacedDigit()
                    }
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                }
            }
            .overlay(alignment: .leading) {
                if part.id > 0 && width > 2 {
                    Color.white.opacity(0.55).frame(width: 1)
                }
            }
            .frame(width: width)
            .brightness(hover.index == part.id ? 0.08 : 0).atlasGlide(hover.index)
            .contentShape(Rectangle())
    }
}
