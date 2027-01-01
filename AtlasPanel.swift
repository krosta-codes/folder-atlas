import SwiftUI

extension View {
    func atlasPanel() -> some View {
        self.background(Color(red: 0.055, green: 0.076, blue: 0.14).opacity(0.78))
            .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 21, style: .continuous).strokeBorder(.white.opacity(0.12)))
            .atlasArrive()
    }
}

// MARK: - Motion

/// All motion of the app. Everything here ends by itself: an open window that nobody touches draws nothing.
@MainActor enum AtlasMotion {
    static let press = Animation.spring(duration: 0.2, bounce: 0.3)
    static let page = Animation.easeOut(duration: 0.22)
    /// The menu panel, slower and with a long soft end.
    static let drift = Animation.timingCurve(0.22, 1, 0.36, 1, duration: 0.5)
    static let glide = Animation.spring(duration: 0.34, bounce: 0.18)
    static let arrive = Animation.spring(duration: 0.5, bounce: 0.26)
    static let pop = Animation.spring(duration: 0.55, bounce: 0.42)
    static let fill = Animation.spring(duration: 0.9, bounce: 0.12)

    #if HEALTH_TEST
    /// Pictures in tests show the final state, unless a test asks for motion.
    static var testing = false
    static var allowed: Bool { testing }
    #else
    static var allowed: Bool {
        !UserDefaults.standard.bool(forKey: "reduceAtlasMotion")
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }
    #endif

    /// Nil when motion is off, so the change is immediate.
    static func animation(_ animation: Animation) -> Animation? { allowed ? animation : nil }

    /// Things further down the page come a little later.
    static func delay(at height: CGFloat) -> Double { min(0.26, max(0, Double(height) / 2200)) }
}

/// The pages are swapped without any animation, then the new one fades itself in, because two pages fading
/// through each other cannot be read.
private struct AtlasPage: ViewModifier {
    let side: CGFloat
    let animation: Animation
    @StateObject private var arrival = AtlasFlag()
    func body(content: Content) -> some View {
        let here = arrival.on || !AtlasMotion.allowed
        content.opacity(here ? 1 : 0).offset(x: here ? 0 : side)
            .onAppear { withAnimation(AtlasMotion.animation(animation)) { arrival.on = true } }
    }
}

private struct AtlasShownKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// False while the menu bar panel is closed. Its content stays alive, so it arrives again at the next opening.
    var atlasShown: Bool {
        get { self[AtlasShownKey.self] }
        set { self[AtlasShownKey.self] = newValue }
    }
}

final class AtlasFlag: ObservableObject {
    @Published var on = false
    @Published var count = 0
}

/// Rises, grows and fades in once.
private struct AtlasArrive: ViewModifier {
    let delay: Double?
    @StateObject private var arrival = AtlasFlag()
    @Environment(\.atlasShown) private var shown

    func body(content: Content) -> some View {
        let here = arrival.on || !AtlasMotion.allowed
        content
            .scaleEffect(here ? 1 : 0.95).offset(y: here ? 0 : 16).opacity(here ? 1 : 0)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { come(proxy) }
                        .onChange(of: shown) { _, now in if now { come(proxy) } else { arrival.on = false } }
                }
            }
    }

    private func come(_ proxy: GeometryProxy) {
        guard shown, !arrival.on else { return }
        let wait = delay ?? AtlasMotion.delay(at: proxy.frame(in: .global).minY)
        withAnimation(AtlasMotion.animation(AtlasMotion.arrive.delay(wait))) { arrival.on = true }
    }
}

/// A symbol hops when it becomes the chosen one, not when it stops being it.
private struct AtlasHop: ViewModifier {
    let active: Bool
    @StateObject private var hops = AtlasFlag()
    func body(content: Content) -> some View {
        content.symbolEffect(.bounce, value: hops.count)
            .onChange(of: active) { _, now in if now, AtlasMotion.allowed { hops.count += 1 } }
    }
}

private struct AtlasHover: ViewModifier {
    let scale: CGFloat
    @StateObject private var hover = AtlasFlag()
    func body(content: Content) -> some View {
        content.scaleEffect(hover.on && AtlasMotion.allowed ? scale : 1)
            .animation(AtlasMotion.animation(AtlasMotion.press), value: hover.on)
            .onHover { hover.on = $0 }
    }
}

/// The sign of a finished job pops in and throws a few sparks, once.
private struct AtlasCelebrate: ViewModifier {
    let tint: Color
    @StateObject private var burst = AtlasFlag()
    @StateObject private var sparks = AtlasFlag()

    func body(content: Content) -> some View {
        let moves = AtlasMotion.allowed
        content
            .scaleEffect(burst.on || !moves ? 1 : 0.6)
            .overlay {
                if moves && !sparks.on {
                    ZStack {
                        ForEach(0..<10, id: \.self) { i in
                            let angle = Double(i) / 10 * 2 * .pi + 0.3
                            let reach: CGFloat = burst.on ? (i.isMultiple(of: 2) ? 38 : 27) : 6
                            Image(systemName: i.isMultiple(of: 2) ? "sparkle" : "circle.fill")
                                .font(.system(size: i.isMultiple(of: 2) ? 10 : 4))
                                .foregroundStyle(i.isMultiple(of: 3) ? .white : tint)
                                .scaleEffect(burst.on ? 0.5 : 1)
                                .offset(x: cos(angle) * reach, y: sin(angle) * reach)
                                .opacity(burst.on ? 0 : 1)
                        }
                    }
                    .animation(.easeOut(duration: 0.8).delay(0.12), value: burst.on)
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .onAppear {
                guard moves, !burst.on else { return }
                withAnimation(AtlasMotion.pop.delay(0.08)) { burst.on = true }
                Task { try? await Task.sleep(for: .seconds(1.1)); sparks.on = true }
            }
    }
}

extension View {
    /// Without a delay the height on the page decides, so a page builds up from top to bottom.
    func atlasArrive(after delay: Double? = nil) -> some View { modifier(AtlasArrive(delay: delay)) }
    /// For a whole page. Give each page its own `id` or its own branch, and no animation around the change.
    @MainActor func atlasPage(from side: CGFloat = 0, _ animation: Animation? = nil) -> some View {
        modifier(AtlasPage(side: side, animation: animation ?? AtlasMotion.page))
    }
    func atlasHop(_ active: Bool) -> some View { modifier(AtlasHop(active: active)) }
    func atlasHover(_ scale: CGFloat = 1.03) -> some View { modifier(AtlasHover(scale: scale)) }
    func atlasCelebrate(_ tint: Color = .mint) -> some View { modifier(AtlasCelebrate(tint: tint)) }
    /// Digits roll to the new value.
    @MainActor func atlasRoll<Value: Equatable>(_ value: Value) -> some View {
        contentTransition(AtlasMotion.allowed ? .numericText() : .identity)
            .animation(AtlasMotion.animation(AtlasMotion.glide), value: value)
    }
    /// A word such as "Sampling…" is replaced at once, only digits roll.
    @MainActor func atlasRoll(_ value: String) -> some View {
        contentTransition(AtlasMotion.allowed ? .numericText() : .identity)
            .animation(AtlasMotion.animation(AtlasMotion.glide), value: value)
            .id(value.contains(where: \.isNumber))
    }
    @MainActor func atlasGlide<Value: Equatable>(_ value: Value) -> some View {
        animation(AtlasMotion.animation(AtlasMotion.glide), value: value)
    }
}

/// Looks like a plain button and gives way under the finger.
struct AtlasPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed && AtlasMotion.allowed ? 0.965 : 1)
            .animation(AtlasMotion.animation(AtlasMotion.press), value: configuration.isPressed)
    }
}

/// A ring that fills from zero when it appears and glides to later values.
struct AtlasRing: View {
    let level: Double
    let color: Color
    var line: CGFloat = 3
    @StateObject private var filled = AtlasFlag()
    @Environment(\.atlasShown) private var shown

    var body: some View {
        let level = filled.on || !AtlasMotion.allowed ? min(1, max(0, level)) : 0
        ZStack {
            Circle().stroke(.white.opacity(0.11), lineWidth: line)
            Circle().trim(from: 0, to: level).stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .animation(AtlasMotion.animation(AtlasMotion.fill.delay(0.12)), value: level)
        .onAppear { filled.on = shown }
        .onChange(of: shown) { _, now in filled.on = now }
        .accessibilityHidden(true)
    }
}

/// The picture of a page that has nothing to show yet: a tile that lands, bobs a few times and rests.
struct AtlasHero: View {
    let symbol: String
    var tint = Color(red: 0.39, green: 0.96, blue: 0.94)
    var deep = Color(red: 0.09, green: 0.26, blue: 0.65)
    @StateObject private var landed = AtlasFlag()
    @StateObject private var floating = AtlasFlag()
    @StateObject private var hover = AtlasFlag()

    var body: some View {
        let moves = AtlasMotion.allowed, here = landed.on || !moves
        ZStack {
            Circle().fill(tint.opacity(0.26)).frame(width: 120, height: 120).blur(radius: 24)
            RoundedRectangle(cornerRadius: 27, style: .continuous)
                .fill(LinearGradient(colors: [tint, deep], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: 27, style: .continuous).strokeBorder(.white.opacity(0.4)))
                .frame(width: 96, height: 96)
                .overlay(Image(systemName: symbol).font(.system(size: 42, weight: .semibold)).foregroundStyle(.white)
                    .symbolEffect(.bounce, value: hover.count))
                .shadow(color: .black.opacity(0.3), radius: 12, y: 10)
                .rotationEffect(.degrees(!here ? -16 : hover.on && moves ? 3 : -5))
                .scaleEffect(here ? 1 : 0.7)
                .offset(y: floating.on ? -5 : 0)
            spark(15, x: 68, y: -40, here, 0.3)
            spark(10, x: -70, y: 26, here, 0.42)
            Circle().fill(tint).frame(width: 6, height: 6).offset(x: -62, y: -36).opacity(here ? 1 : 0)
        }
        .frame(width: 170, height: 132)
        .animation(AtlasMotion.animation(AtlasMotion.press), value: hover.on)
        .onHover { inside in
            hover.on = inside
            if inside, moves { hover.count += 1 }
        }
        .onAppear {
            guard moves else { return }
            withAnimation(AtlasMotion.pop) { landed.on = true }
            withAnimation(.easeInOut(duration: 1.5).repeatCount(5, autoreverses: true).delay(0.5)) { floating.on = true }
        }
        .accessibilityHidden(true)
    }

    private func spark(_ size: CGFloat, x: CGFloat, y: CGFloat, _ here: Bool, _ delay: Double) -> some View {
        Image(systemName: "sparkle").font(.system(size: size)).foregroundStyle(.white)
            .scaleEffect(here ? 1 : 0.4).opacity(here ? 1 : 0)
            .animation(AtlasMotion.animation(AtlasMotion.pop.delay(delay)), value: here)
            .offset(x: x, y: y)
    }
}

/// Wipes a dusty screen three times.
struct AtlasWiper: View {
    var tint = Color.mint
    @StateObject private var wiping = AtlasFlag()
    @StateObject private var clean = AtlasFlag()
    private static let dust: [(CGFloat, CGFloat, CGFloat)] = [(-52, -18, 4), (-34, 14, 6), (-18, -24, 3), (-4, 4, 5), (12, -14, 4),
                                                              (26, 18, 3), (38, -22, 6), (52, 6, 4), (-48, 24, 3), (4, 26, 4)]
    var body: some View {
        let moves = AtlasMotion.allowed
        ZStack {
            Circle().fill(tint.opacity(0.2)).frame(width: 130, height: 130).blur(radius: 26)
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.05, green: 0.10, blue: 0.17), .black], startPoint: .top, endPoint: .bottom))
                ForEach(0..<Self.dust.count, id: \.self) { i in
                    let (x, y, size) = Self.dust[i]
                    Circle().fill(.white.opacity(0.55)).frame(width: size, height: size).offset(x: x, y: y)
                        .opacity(clean.on || !moves ? 0 : 1)
                        .animation(.easeOut(duration: 0.3).delay(0.55 + Double(x + 60) / 160), value: clean.on)
                }
                Capsule().fill(tint.gradient).frame(width: 7, height: 78).offset(y: -20)
                    .rotationEffect(.degrees(wiping.on || !moves ? 52 : -52), anchor: UnitPoint(x: 0.5, y: 0.9))
            }
            .frame(width: 146, height: 92).clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.35), lineWidth: 2))
            Image(systemName: "sparkle").font(.system(size: 18)).foregroundStyle(.white).offset(x: 80, y: -48)
                .scaleEffect(clean.on || !moves ? 1 : 0.4).opacity(clean.on || !moves ? 1 : 0)
                .animation(AtlasMotion.animation(AtlasMotion.pop.delay(1.4)), value: clean.on)
        }
        .frame(width: 190, height: 124)
        .onAppear {
            guard moves else { return }
            withAnimation(.easeInOut(duration: 0.75).repeatCount(3, autoreverses: true).delay(0.4)) { wiping.on = true }
            clean.on = true
        }
        .accessibilityHidden(true)
    }
}
