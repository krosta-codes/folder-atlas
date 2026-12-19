import SwiftUI

struct StudioArea {
    let target: StudioTarget
    let frame: CGRect
    static func hit(_ areas: [StudioArea], at point: CGPoint) -> StudioArea? {
        areas.filter { $0.frame.contains(point) }.min {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }
    }
}

private struct Registration {
    let target: StudioTarget
    let bounds: Anchor<CGRect>
}
private struct TargetKey: PreferenceKey {
    static var defaultValue: [Registration] { [] }
    static func reduce(value: inout [Registration], nextValue: () -> [Registration]) { value += nextValue() }
}

private struct StudioElement: ViewModifier {
    @ObservedObject var studio = InterfaceStudio.shared
    let target: StudioTarget
    func body(content: Content) -> some View {
        let style = studio.style(target)
        content.padding(style.inset)
            .background(style.color.opacity(0.26), in: RoundedRectangle(cornerRadius: style.radius))
            .anchorPreference(key: TargetKey.self, value: .bounds) {
                studio.enabled ? [Registration(target: target, bounds: $0)] : []
            }
            .opacity(style.opacity).scaleEffect(style.scale)
            .offset(x: style.x, y: style.y)
    }
}

public struct StudioText: View {
    @ObservedObject private var studio = InterfaceStudio.shared
    let target: StudioTarget
    public init(_ id: String, _ original: String, file: String = #fileID, line: Int = #line) {
        target = StudioTarget(id, original, text: original, file: file, line: line)
    }
    public var body: some View {
        let value = studio.style(target).copy
        Text(verbatim: value.isEmpty ? target.label : value).modifier(StudioElement(target: target))
    }
}

private final class Pointer: ObservableObject {
    @Published var focus: String?
}
private struct PickerSurface: View {
    @ObservedObject var studio: InterfaceStudio
    @StateObject private var pointer = Pointer()
    let areas: [StudioArea]
    let screen: String
    let callback: () -> Void
    var body: some View {
        let active = studio.picking ? pointer.focus : studio.selection?.id
        ZStack(alignment: .topLeading) {
            if studio.picking {
                Color.black.opacity(0.035).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        var next: String?
                        if case let .active(point) = phase { next = StudioArea.hit(areas, at: point)?.target.id }
                        if next != pointer.focus { pointer.focus = next }
                    }
                    .onTapGesture(coordinateSpace: .local) { location in
                        guard let match = StudioArea.hit(areas, at: location) else { return }
                        studio.select(match.target, screen: screen)
                        callback()
                    }
            }
            if let area = areas.first(where: { $0.target.id == active }) {
                let box = area.frame
                RoundedRectangle(cornerRadius: 8)
                    .fill(.mint.opacity(0.09))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.mint, lineWidth: 2))
                    .frame(width: box.width, height: box.height)
                    .offset(x: box.minX, y: box.minY)
                    .allowsHitTesting(false)
                if studio.picking {
                    Text(area.target.label).font(.caption.bold()).lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .foregroundStyle(.black).background(.mint, in: Capsule())
                        .offset(x: max(2, box.minX), y: max(2, box.minY - 24)).allowsHitTesting(false)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipped().allowsHitTesting(studio.picking)
    }
}

private struct StudioRoot: ViewModifier {
    @ObservedObject var studio = InterfaceStudio.shared
    let screen: String
    let satellite: Bool
    let callback: () -> Void
    func body(content: Content) -> some View {
        content.overlayPreferenceValue(TargetKey.self) { registrations in
            if studio.enabled {
                GeometryReader { proxy in
                    let visible = CGRect(origin: .zero, size: proxy.size)
                    let areas = registrations.map {
                        StudioArea(target: $0.target, frame: proxy[$0.bounds].intersection(visible))
                    }.filter { !$0.frame.isNull && $0.frame.width > 1 && $0.frame.height > 1 }
                    ZStack(alignment: studio.left ? .topLeading : .topTrailing) {
                        PickerSurface(studio: studio, areas: areas, screen: screen, callback: callback)
                        if !satellite {
                            StudioPanel(studio: studio, targets: areas.map(\.target), screen: screen)
                                .frame(maxWidth: min(328, proxy.size.width - 22))
                                .padding(10)
                        }
                    }
                }
            }
        }
    }
}

public extension View {
    @MainActor func studioElement(_ id: String, _ label: String, file: String = #fileID, line: Int = #line) -> some View {
        modifier(StudioElement(target: StudioTarget(id, label, file: file, line: line)))
    }
    @MainActor func studioRoot(_ screen: String, satellite: Bool = false, onPick: @escaping () -> Void = {}) -> some View {
        modifier(StudioRoot(screen: screen, satellite: satellite, callback: onPick))
    }
}
