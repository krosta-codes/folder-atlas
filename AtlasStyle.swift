import InterfaceStudio
import SwiftUI

extension Pane {
    var symbol: String {
        switch self {
        case .overview: "chart.pie.fill"
        case .largest: "chart.bar.fill"
        case .cleanup: "sparkles"
        case .duplicates: "square.on.square.fill"
        }
    }
    var light: Color {
        switch self {
        case .overview: Color(red: 0.39, green: 0.96, blue: 0.94)
        case .largest: Color(red: 0.55, green: 0.79, blue: 1)
        case .cleanup: Color(red: 0.92, green: 0.71, blue: 1)
        case .duplicates: Color(red: 1, green: 0.73, blue: 0.62)
        }
    }
    var glow: Color {
        switch self {
        case .overview: Color(red: 0.02, green: 0.62, blue: 0.71)
        case .largest: Color(red: 0.24, green: 0.42, blue: 0.98)
        case .cleanup: Color(red: 0.66, green: 0.24, blue: 0.90)
        case .duplicates: Color(red: 0.93, green: 0.30, blue: 0.42)
        }
    }
    var deep: Color {
        switch self {
        case .overview: Color(red: 0.09, green: 0.26, blue: 0.65)
        case .largest: Color(red: 0.35, green: 0.14, blue: 0.67)
        case .cleanup: Color(red: 0.36, green: 0.16, blue: 0.70)
        case .duplicates: Color(red: 0.55, green: 0.09, blue: 0.45)
        }
    }
    var headline: String {
        switch self {
        case .overview: "Explore your storage"
        case .largest: "Find your largest files"
        case .cleanup: "Review older files"
        case .duplicates: "Find identical files"
        }
    }
    var intro: String {
        switch self {
        case .overview: "Map the files and folders on your startup disk. Open any segment to explore what takes up space."
        case .largest: "Find the 100 largest accessible files on your startup disk, ranked by logical size."
        case .cleanup: "Check for old caches, logs, temporary files and installers. You decide what goes to Trash."
        case .duplicates: "Compare local files byte by byte and inspect matching copies in Finder."
        }
    }
}

struct AtlasBackdrop: View {
    let pane: Pane
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(red: 0.044, green: 0.061, blue: 0.125)
                RadialGradient(colors: [pane.glow.opacity(0.58), .clear], center: UnitPoint(x: 0.68, y: 0.04),
                               startRadius: 0, endRadius: geo.size.width * 0.70)
                RadialGradient(colors: [pane.deep.opacity(0.66), .clear], center: .bottomTrailing,
                               startRadius: 0, endRadius: geo.size.width * 0.68)
                ForEach(0..<6, id: \.self) { i in
                    Path { p in
                        let w = geo.size.width, h = geo.size.height, n = CGFloat(i)
                        p.move(to: CGPoint(x: 0, y: h * 0.50 + n * 24))
                        p.addCurve(to: CGPoint(x: w, y: h * 0.30 + n * 22),
                                   control1: CGPoint(x: w * 0.55, y: h * 1.18 + n * 18),
                                   control2: CGPoint(x: w * 0.75, y: h * 0.52 + n * 35))
                    }.stroke(pane.light.opacity(0.065), lineWidth: 1)
                }
            }
        }.ignoresSafeArea().allowsHitTesting(false)
    }
}

/// The folder lands, fans its papers, breathes a few times and rests. The pointer fans the papers again.
struct AtlasArt: View {
    let pane: Pane
    @StateObject private var landed = AtlasFlag()
    @StateObject private var floating = AtlasFlag()
    @StateObject private var hover = AtlasFlag()
    private var folder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14).fill(pane.light.gradient)
                .frame(width: 76, height: 40).offset(x: -48, y: -50)
            RoundedRectangle(cornerRadius: 19).fill(LinearGradient(colors: [pane.light, pane.glow, pane.deep],
                startPoint: .topLeading, endPoint: .bottomTrailing)).frame(width: 172, height: 111)
            ForEach(0..<2, id: \.self) { i in
                RoundedRectangle(cornerRadius: 12).fill(.linearGradient(colors: [.white, pane.light],
                    startPoint: .top, endPoint: .bottom)).frame(width: 138, height: 90)
                    .shadow(color: pane.deep.opacity(0.45), radius: 5, y: 2)
                    .rotationEffect(.degrees(i == 0 ? (fanned ? -16 : -9) : (fanned ? 12 : 6)) * (here ? 1 : 0))
                    .offset(y: here ? (i == 0 ? -12 : -7) + (fanned ? -11 : 0) : 14)
                    .animation(AtlasMotion.animation(AtlasMotion.pop.delay(hover.on || floating.on ? 0 : 0.16 + Double(i) * 0.07)), value: here)
            }
            RoundedRectangle(cornerRadius: 19, style: .continuous)
                .fill(LinearGradient(colors: [pane.light, pane.glow, pane.deep], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: 19).stroke(.white.opacity(0.45), lineWidth: 1))
                .frame(width: 182, height: 99)
                .shadow(color: pane.deep.opacity(0.45), radius: 8, y: -2)
                .overlay(Image(systemName: pane.symbol).font(.system(size: 41, weight: .semibold)).foregroundStyle(.white)
                    .symbolEffect(.bounce, value: hover.count)
                    .shadow(color: pane.deep.opacity(0.65), radius: 6, y: 3))
                .offset(y: 13)
        }.rotationEffect(.degrees(here ? -7 : -15)).scaleEffect(here ? 1 : 0.8)
            .animation(AtlasMotion.animation(AtlasMotion.press), value: hover.on)
    }
    private var here: Bool { landed.on || !AtlasMotion.allowed }
    private var fanned: Bool { hover.on && AtlasMotion.allowed }
    private func spark(_ symbol: String, _ size: CGFloat, _ x: CGFloat, _ y: CGFloat, _ delay: Double) -> some View {
        Image(systemName: symbol).font(.system(size: size))
            .scaleEffect(here ? 1 : 0.4).opacity(here ? 1 : 0)
            .animation(AtlasMotion.animation(AtlasMotion.pop.delay(delay)), value: here)
            .offset(x: x, y: y)
    }
    var body: some View {
        ZStack {
            Circle().fill(pane.glow.opacity(0.44)).frame(width: 162, height: 162).blur(radius: 28)
            ForEach(0..<2, id: \.self) { i in
                Ellipse().stroke(pane.light.opacity(0.28), lineWidth: 1)
                    .frame(width: CGFloat(286 + i * 44), height: CGFloat(118 + i * 26)).rotationEffect(.degrees(-20))
            }
            folder.shadow(color: .black.opacity(0.25), radius: 18, y: 17).offset(y: floating.on ? -6 : 0)
            spark("sparkle", 26, 115, -67, 0.30)
            spark("sparkle", 15, -116, 39, 0.40)
            spark("circle.fill", 7, -119, -38, 0.36).foregroundStyle(pane.light)
            spark("circle.fill", 5, 106, 43, 0.46).foregroundStyle(pane.light)
        }.frame(width: 340, height: 202).contentShape(Rectangle())
            .onHover { inside in
                hover.on = inside
                if inside, AtlasMotion.allowed { hover.count += 1 }
            }
            .onAppear {
                guard AtlasMotion.allowed else { return }
                withAnimation(AtlasMotion.pop) { landed.on = true }
                withAnimation(.easeInOut(duration: 1.6).repeatCount(5, autoreverses: true).delay(0.6)) { floating.on = true }
            }
            .accessibilityHidden(true)
    }
}

struct AtlasAction: ButtonStyle {
    let pane: Pane
    @Environment(\.accessibilityReduceMotion) var reduce
    @AppStorage("reduceAtlasMotion") private var reduced = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Color(red: 0.03, green: 0.07, blue: 0.14))
            .padding(.horizontal, 26).frame(height: 45)
            .background(pane.light.gradient, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.44)))
            .shadow(color: pane.glow.opacity(0.45), radius: 14, y: 5)
            .scaleEffect(configuration.isPressed && !reduce && !reduced ? 0.95 : 1)
            .animation(AtlasMotion.animation(AtlasMotion.press), value: configuration.isPressed)
            .atlasHover(1.035)
            .brightness(configuration.isPressed ? -0.07 : 0)
    }
}

struct AtlasIntro: View {
    let pane: Pane
    let message: String?
    let label: String
    let action: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            AtlasArt(pane: pane)
            StudioText("intro." + pane.rawValue, pane.headline).font(.system(size: 32, weight: .bold, design: .rounded)).padding(.top, 12).atlasArrive(after: 0.08)
            Text(message ?? pane.intro).font(.system(size: 15)).lineSpacing(4).foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center).frame(maxWidth: 392).fixedSize(horizontal: false, vertical: true).padding(.top, 11).atlasArrive(after: 0.14)
            Button(action: action) {
                HStack(spacing: 9) { Text(label); Image(systemName: "arrow.right").font(.callout.bold()) }
            }.buttonStyle(AtlasAction(pane: pane)).studioElement("intro.action." + pane.rawValue, "Start " + pane.rawValue).padding(.top, 25).atlasArrive(after: 0.20)
        }.padding(.horizontal, 24)
    }
}

/// The same weight in every state, so a chosen row never changes its width or breaks its line.
private struct RailLabel: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        content.font(.system(size: 14, weight: .medium)).foregroundStyle(.white.opacity(active ? 1 : 0.82))
            .lineLimit(1).minimumScaleFactor(0.9).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private final class RailHover: ObservableObject { @Published var row: String? }

struct AtlasRail: View {
    @ObservedObject var model: Model
    @ObservedObject var preferences: Preferences
    @Environment(\.openSettings) private var openSettings
    @Namespace private var highlight
    @StateObject private var hover = RailHover()
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 34, height: 34).accessibilityHidden(true)
                StudioText("sidebar.brand", "Folder Atlas").font(.system(size: 19, weight: .bold, design: .rounded))
            }.padding(.horizontal, 12).padding(.bottom, 12)
            ScrollView {
            VStack(alignment: .leading, spacing: 4) {
            toolRow(.smart)
            toolRow(.search)
            heading("Storage").padding(.top, 12)
            ForEach(Pane.allCases, id: \.self) { pane in
                let active = pane == model.pane && model.tool == nil
                Button {
                    model.tool = nil
                    if model.pane != pane { model.query = ""; model.pane = pane }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: pane.symbol).font(.system(size: 16, weight: .medium))
                            .foregroundStyle(pane.light).atlasHop(active).frame(width: 21)
                        StudioText("sidebar.label." + pane.rawValue, pane.rawValue).modifier(RailLabel(active: active))
                    }.padding(.horizontal, 12).frame(height: 36).contentShape(Rectangle())
                        .background {
                            rowBack(active, pane.rawValue)
                        }
                }.buttonStyle(AtlasPress()).accessibilityAddTraits(active ? .isSelected : [])
                    .studioElement("sidebar.tab." + pane.rawValue, pane.rawValue + " tab")
                    .onHover { over(pane.rawValue, $0) }
            }
            toolRow(.bubbles)
            toolRow(.similar)
            heading("System").padding(.top, 12)
            ForEach([Tool.apps, .developer, .performance, .screenCleaning, .protection, .browser, .browserCare, .emailCleanup, .mail, .models, .cloud]) { toolRow($0) }
            heading("Insights").padding(.top, 12)
            toolRow(.automation)
            toolRow(.activity)
            toolRow(.assistant)
            heading("Quick cleanup").padding(.top, 12)
            shortcut("Caches", "internaldrive", "Library/Caches")
            shortcut("Logs", "doc.text", "Library/Logs")
            shortcut("Downloads", "arrow.down.circle", "Downloads")
            }.background(alignment: .topLeading) { marker }.padding(.vertical, 3)
            }.scrollIndicators(.automatic)
            Divider()
            Button {
                preferences.page = preferences.notice == nil ? .general : .updates
                preferences.notice = nil
                openSettings()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "gearshape").frame(width: 21)
                    Text(preferences.notice == nil ? "Settings" : "Update available")
                    Spacer()
                    if preferences.notice != nil { Circle().fill(.teal).frame(width: 7, height: 7) }
                }.padding(.horizontal, 12).frame(height: 32).contentShape(Rectangle()).studioElement("sidebar.settings", "Settings")
            }.buttonStyle(AtlasPress())
        }.padding(.horizontal, 14).padding(.top, 26).padding(.bottom, 24)
            .frame(width: 211).background(.black.opacity(0.32))
            .overlay(alignment: .trailing) { Divider() }
    }
    private func toolRow(_ item: Tool) -> some View {
        let active = model.tool == item
        return Button {
            model.tool = item
        } label: {
            HStack(spacing: 12) {
                Image(systemName: item.icon).foregroundStyle(Color.mint).atlasHop(active).frame(width: 21)
                StudioText("sidebar.label." + item.rawValue, item.rawValue).modifier(RailLabel(active: active))
            }.padding(.horizontal, 12).frame(height: 36).contentShape(Rectangle())
             .background { rowBack(active, item.rawValue) }
        }.buttonStyle(AtlasPress()).onHover { over(item.rawValue, $0) }.accessibilityAddTraits(active ? .isSelected : []).studioElement("sidebar.tab." + item.rawValue, item.rawValue + " tab")
    }
    /// A row only says where it is. The one highlight behind all rows follows the chosen place.
    private func rowBack(_ active: Bool, _ row: String) -> some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(.white.opacity(hover.row == row && !active ? 0.08 : 0))
            .matchedGeometryEffect(id: row, in: highlight)
    }
    private var marker: some View {
        let fill = model.tool == nil ? model.pane.glow.opacity(0.27) : .teal.opacity(0.30)
        let edge = model.tool == nil ? model.pane.light.opacity(0.28) : .mint.opacity(0.28)
        return RoundedRectangle(cornerRadius: 13, style: .continuous).fill(fill)
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(edge))
            .matchedGeometryEffect(id: model.tool?.rawValue ?? model.pane.rawValue, in: highlight, isSource: false)
    }
    private func over(_ row: String, _ inside: Bool) {
        if inside { hover.row = row } else if hover.row == row { hover.row = nil }
    }
    private func heading(_ title: String) -> some View {
        StudioText("sidebar.section." + title, title.uppercased()).font(.system(size: 10, weight: .bold)).tracking(1.3)
            .foregroundStyle(.white.opacity(0.55)).padding(.leading, 14).padding(.bottom, 5)
    }
    private func shortcut(_ label: String, _ symbol: String, _ path: String) -> some View {
        Button { model.inspect(path) } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 21)
                Text(label)
                Spacer()
            }.padding(.horizontal, 12).frame(height: 33).contentShape(Rectangle())
 .background { rowBack(false, path) }
        }.buttonStyle(AtlasPress()).onHover { over(path, $0) }.foregroundStyle(.white.opacity(0.78)).help("Review " + path).studioElement("shortcut." + label, label)
    }
}
