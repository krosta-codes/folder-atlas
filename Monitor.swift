import InterfaceStudio
import SwiftUI

struct MonitorSnapshot {
    var free: Int64?
    var capacity: Int64?
    var memory: Int64?
    var totalMemory = Int64(ProcessInfo.processInfo.physicalMemory)
    var cpu = "Sampling…"
    var history = [Double]()
    var incoming = "Sampling…"
    var outgoing = "Sampling…"
    var battery = "Sampling…"
    var power = "Power information"

    static func rate(_ direction: String, _ now: [String: UInt64], _ old: [String: UInt64], _ seconds: Double) -> String {
        guard let value = atlasRate(now.filter { $0.key.hasSuffix(direction) },
                                    since: old.filter { $0.key.hasSuffix(direction) }, seconds: seconds) else { return "Unavailable" }
        return value == 0 ? "0 B/s" : value.formatted(.byteCount(style: .file)) + "/s"
    }

    mutating func remember(_ percent: Double) {
        history = Array((history + [min(100, max(0, percent))]).suffix(16))
    }

    static func fraction(_ value: Int64?, of total: Int64?) -> Double? {
        guard let value, let total, value >= 0, total > 0 else { return nil }
        return min(1, Double(value) / Double(total))
    }

    var used: Double? { Self.fraction(free, of: capacity).map { 1 - $0 } }
    var ram: Double? { Self.fraction(memory, of: totalMemory) }
    var low: Bool { used.map { $0 >= 0.9 } ?? false }
}

enum MonitorAction: String, Hashable, CaseIterable {
    case storage, cpu, memory, battery, network, protection, activity, scan, alerts, settings, updates, quit, main, cleanScreen

    /// The panel a card opens in place. Nil for actions that do something else.
    var topic: MonitorTopic? {
        switch self {
        case .storage: .disk
        case .cpu: .cpu
        case .memory: .memory
        case .battery: .battery
        case .network: .network
        case .protection, .activity, .scan, .alerts, .settings, .updates, .quit, .main, .cleanScreen: nil
        }
    }
}

/// Which detail panel is open. It holds the panel's model, so closing stops its work without waiting for a view.
@MainActor final class MonitorNavigation: ObservableObject {
    @Published private(set) var detail: MonitorDetailModel?
    @Published private(set) var shown = true
    private let make: @MainActor (MonitorTopic, FolderIndex?) -> MonitorDetailModel

    init(make: (@MainActor (MonitorTopic, FolderIndex?) -> MonitorDetailModel)? = nil) {
        self.make = make ?? { MonitorDetailModel(topic: $0, folders: $1) }
    }

    /// False when the action has no panel.
    func open(_ action: MonitorAction, folders: FolderIndex?, noBattery: Bool) -> Bool {
        guard let topic = action.topic else { return false }
        close()
        let model = make(topic, folders)
        model.refresh(noBattery: noBattery)
        detail = model
        return true
    }

    func visible(_ now: Bool) { if shown != now { shown = now } }

    func close() {
        guard let open = detail else { return }
        open.leave()
        detail = nil
    }
}

/// Closing the menu bar panel only orders its window out, and SwiftUI may keep the content alive,
/// so onDisappear is not enough. The panel's own window says when it is gone.
struct PanelClose: NSViewRepresentable {
    let closed: () -> Void
    /// Told when the panel comes on screen or leaves it, so rings can fill again at the next opening.
    var visible: (Bool) -> Void = { _ in }
    final class Anchor: NSView {
        var closed: () -> Void = {}
        var visible: (Bool) -> Void = { _ in }
        private var observers = [NSObjectProtocol]()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            func on(_ name: Notification.Name, _ action: @escaping (Anchor) -> Void) {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                    if let self { action(self) }
                })
            }
            // A menu bar panel closes when it loses the keyboard; being ordered out covers every other way.
            on(NSWindow.didResignKeyNotification) { $0.closed() }
            on(NSWindow.didChangeOcclusionStateNotification) {
                if $0.window?.isVisible == false { $0.closed(); $0.visible(false) } else { $0.visible(true) }
            }
            on(NSWindow.didBecomeKeyNotification) { $0.visible(true) }
        }
        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
    func makeNSView(context: Context) -> Anchor { let view = Anchor(); view.closed = closed; view.visible = visible; return view }
    func updateNSView(_ view: Anchor, context: Context) { view.closed = closed; view.visible = visible }
}

/// The content of the menu bar panel: the dashboard, or one detail panel in its place.
struct MonitorPanel: View {
    @ObservedObject var navigation: MonitorNavigation
    let live: MonitorSnapshot
    var maxHeight: CGFloat = 720
    let reviewStorage: () -> Void
    let dashboard: MonitorDashboard

    var body: some View {
        // One container for both, so the sampling task and the docking attached to it are not restarted.
        ZStack {
            if let model = navigation.detail {
                MonitorDetail(model: model, live: live, maxHeight: maxHeight,
                              back: navigation.close, reviewStorage: reviewStorage)
                    .id(ObjectIdentifier(model))
                    .transition(.opacity.combined(with: .offset(x: 26)))
            } else {
                dashboard.transition(.opacity.combined(with: .offset(x: -26)))
            }
        }
        // Only while open: closing swaps the content behind the scenes.
        .animation(navigation.shown ? AtlasMotion.animation(AtlasMotion.glide) : nil, value: navigation.detail.map(ObjectIdentifier.init))
        .environment(\.atlasShown, navigation.shown)
        .background(PanelClose(closed: navigation.close, visible: navigation.visible))
    }
}

private struct MonitorTile<Content: View>: View {
    let tint: Color
    let hint: String
    let perform: () -> Void
    let previewHover: Bool
    @ViewBuilder let content: (Bool) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("reduceAtlasMotion") private var reducePreference = false
    private final class Hover: ObservableObject { @Published var active = false }
    @StateObject private var hover = Hover()

    var body: some View {
        let active = hover.active || previewHover
        let still = reduced || reducePreference || ProcessInfo.processInfo.isLowPowerModeEnabled
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Button(action: perform) {
            content(active)
                .padding(13).frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    shape.fill(.white.opacity(active ? 0.105 : 0.06))
                    shape.fill(LinearGradient(colors: [tint.opacity(active ? 0.21 : 0.065), .clear],
                                              startPoint: .topLeading, endPoint: .bottomTrailing))
                }
                .overlay(shape.strokeBorder(active ? tint.opacity(0.68) : .white.opacity(0.105), lineWidth: 1))
                .shadow(color: tint.opacity(active ? 0.15 : 0), radius: 9, y: 3)
                .contentShape(shape)
        }
        .buttonStyle(AtlasPress())
        .onHover { hover.active = $0 }
        .scaleEffect(active && !still ? 1.02 : 1)
        .animation(still ? nil : AtlasMotion.press, value: active)
        .accessibilityHint(hint).help(hint)
    }
}

private struct MonitorGraph: View {
    let points: [Double]
    let tint: Color
    var body: some View {
        Canvas { context, size in
            guard points.count > 1 else { return }
            var line = Path()
            for (i, point) in points.enumerated() {
                let x = size.width * CGFloat(i) / CGFloat(points.count - 1)
                let y = (size.height - 2) * (1 - point / 100) + 1
                if i == 0 { line.move(to: CGPoint(x: x, y: y)) }
                else { line.addLine(to: CGPoint(x: x, y: y)) }
            }
            var fill = line
            fill.addLine(to: CGPoint(x: size.width, y: size.height))
            fill.addLine(to: CGPoint(x: 0, y: size.height))
            fill.closeSubpath()
            context.fill(fill, with: .linearGradient(Gradient(colors: [tint.opacity(0.45), .clear]), startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            context.stroke(line, with: .color(tint), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
        }.frame(width: 62, height: 23).accessibilityHidden(true)
    }
}

struct MenuEntrance {
    static func animated(reduced: Bool, preference: Bool, lowPower: Bool) -> Bool {
        !reduced && !preference && !lowPower
    }
}

struct MonitorDashboard: View {
    let data: MonitorSnapshot
    let scanner: Bool
    let activity: String
    let recent: String
    let suggestion: String
    let scanning: Bool
    var previewHover: MonitorAction? = nil
    let route: (MonitorAction) -> Void
    private let aqua = Color(red: 0.30, green: 0.94, blue: 0.85)
    private let lilac = Color(red: 0.77, green: 0.70, blue: 1.0)
    private let blue = Color(red: 0.40, green: 0.81, blue: 1.0)
    private let peach = Color(red: 1, green: 0.73, blue: 0.45)

    private func iconButton(_ symbol: String, _ label: String, _ key: MonitorAction) -> some View {
        Button { route(key) } label: {
            Image(systemName: symbol).frame(width: 28, height: 28)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(AtlasPress()).help(label).accessibilityLabel(label).studioElement("menu." + key.rawValue, label)
    }

    private func card(_ key: MonitorAction, _ name: String, _ icon: String, _ color: Color,
                      _ value: String, _ detail: String, _ hint: String) -> some View {
        MonitorTile(tint: color, hint: hint, perform: { route(key) }, previewHover: previewHover == key) { active in
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Image(systemName: icon).foregroundStyle(color).frame(width: 17)
                    Text(name).font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 0)
                    Image(systemName: key.topic == nil ? "arrow.up.right" : "chevron.right").font(.caption.bold()).foregroundStyle(active ? color : .white.opacity(0.28))
                }
                HStack(spacing: 4) {
                    Text(value).font(.system(size: 18, weight: .semibold, design: .rounded)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.72).atlasRoll(value)
                    if key == .cpu && data.history.count > 1 {
                        Spacer(minLength: 0)
                        MonitorGraph(points: data.history, tint: color)
                    }
                    if key == .memory, let ram = data.ram {
                        Spacer(minLength: 0)
                        gauge(ram, color).frame(width: 21, height: 21)
                    }
                }.frame(height: 23)
                Text(active ? hint : detail)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(active ? color : .white.opacity(0.70)).lineLimit(1).minimumScaleFactor(0.82)
            }.frame(height: 66)
        }
        .accessibilityLabel("\(name), \(value), \(detail)")
        .studioElement("menu." + key.rawValue, name)
    }

    private func gauge(_ level: Double, _ color: Color) -> some View {
        AtlasRing(level: level, color: color)
    }

    private var storage: some View {
        let color = data.low ? peach : aqua
        let capacity = data.capacity?.formatted(.byteCount(style: .file)) ?? "Unknown"
        return MonitorTile(tint: color, hint: "Shows disk details", perform: { route(.storage) }, previewHover: previewHover == .storage) { active in
            HStack(spacing: 16) {
                ZStack {
                    if let used = data.used { gauge(used, color) }
                    Image(systemName: "internaldrive.fill").font(.system(size: 22)).foregroundStyle(color)
                }.frame(width: 51, height: 51)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Startup disk").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    Text(data.free.map { $0.formatted(.byteCount(style: .file)) + " free" } ?? "Unavailable")
                        .font(.system(size: 23, weight: .bold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.7)
                    let shares = MonitorDetailData.diskShares(data.used == nil ? nil : data.free.flatMap { free in
                        data.capacity.map { 100 * Double(free) / Double($0) } })
                    Text(shares.map { "\($0.used)% used of \(capacity)" } ?? "Capacity unavailable")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Label("Details", systemImage: "chevron.right")
                    .font(.caption.bold()).foregroundStyle(color).fixedSize()
            }.padding(.horizontal, 3)
        }
    }

    private var metrics: some View {
        return VStack(spacing: 9) {
            HStack(spacing: 9) {
                card(.cpu, "CPU", "cpu", aqua, data.cpu, "\(ProcessInfo.processInfo.activeProcessorCount) active cores", "Shows CPU details")
                card(.memory, "Memory", "memorychip", lilac,
                     data.memory?.formatted(.byteCount(style: .memory)) ?? "Unavailable",
                     data.totalMemory.formatted(.byteCount(style: .memory)) + " installed", "Shows memory details")
            }
            HStack(spacing: 9) {
                card(.battery, "Battery", "battery.75percent", .green, data.battery,
                     ProcessInfo.processInfo.isLowPowerModeEnabled ? "Low Power Mode" : data.power, "Shows battery details")
                card(.network, "Network", "arrow.up.arrow.down", blue, "↓ " + data.incoming, "↑ " + data.outgoing, "Shows network details")
            }
            HStack(spacing: 9) {
                card(.protection, "Protection", "shield.lefthalf.filled", peach,
                     scanner ? "On demand" : "App checks", scanner ? "ClamAV available" : "Signature verification", "Open protection")
                card(.activity, "Activity", "clock.arrow.circlepath", lilac, activity, recent, "See scan history")
            }
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: "folder.fill.badge.gearshape").font(.system(size: 23)).foregroundStyle(aqua)
                StudioText("menu.brand", "Folder Atlas").font(.system(size: 19, weight: .bold, design: .rounded))
                Spacer()
                Button { route(.cleanScreen) } label: {
                    Text("Clean screen").font(.system(size: 12, weight: .semibold)).fixedSize()
                        .padding(.horizontal, 10).frame(height: 28)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(AtlasPress()).help("Open Screen Cleaning").studioElement("menu.cleanScreen", "Clean screen")
                iconButton("bell.badge", "Storage alerts", .alerts)
                iconButton("gearshape", "Settings", .settings)
            }.padding(.horizontal, 4).padding(.bottom, 3)
            storage.studioElement("menu.storage", "Startup disk")
            metrics
            MonitorTile(tint: aqua, hint: "Open Smart Scan", perform: { route(.scan) }, previewHover: previewHover == .scan) { active in
                HStack(spacing: 11) {
                    Image(systemName: "sparkles").foregroundStyle(aqua).font(.title2)
                    Text(suggestion).font(.system(size: 12.5, weight: .medium)).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    Text(scanning ? "View progress" : "Smart Scan").font(.system(size: 12, weight: .bold))
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .foregroundStyle(Color(red: 0.02, green: 0.15, blue: 0.18))
                        .background(active ? .white : aqua, in: Capsule()).fixedSize()
                }.frame(height: 37)
            }.studioElement("menu.scan", "Smart Scan shortcut")
            HStack {
                iconButton("arrow.triangle.2.circlepath", "Check for Updates", .updates)
                Spacer()
                Button { route(.main) } label: { StudioText("menu.open", "Open Folder Atlas") }.font(.headline).buttonStyle(AtlasPress())
                Spacer()
                iconButton("power", "Quit Folder Atlas", .quit)
            }.padding(.horizontal, 3).padding(.top, 1)
        }
        .padding(15).frame(width: 408)
        .foregroundStyle(.white)
        .background {
            ZStack {
                LinearGradient(colors: [Color(red: 0.08, green: 0.13, blue: 0.23), Color(red: 0.07, green: 0.07, blue: 0.15)], startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [aqua.opacity(0.16), .clear], center: .topLeading, startRadius: 0, endRadius: 345)
                RadialGradient(colors: [.purple.opacity(0.23), .clear], center: .trailing, startRadius: 0, endRadius: 320)
            }
        }
        .environment(\.colorScheme, .dark)
    }
}

#if !HEALTH_TEST
/// Keeps the menu bar panel at the right screen edge and slides the finished panel in as one piece.
/// The window stays put and its whole frame view slides, so no empty backdrop shows ahead of the content.
/// Moving the window instead makes SwiftUI place it under the icon again.
private struct RightEdge: NSViewRepresentable {
    let animate: Bool
    final class Anchor: NSView {
        var animate = false
        private var observers = [NSObjectProtocol]()
        private var shown = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            func on(_ name: Notification.Name, _ action: @escaping (Anchor) -> Void) {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                    if let self { action(self) }
                })
            }
            on(NSWindow.didMoveNotification) { $0.dock() }
            on(NSWindow.didResizeNotification) { $0.dock() }
            on(NSWindow.didBecomeKeyNotification) { $0.arrive() }
            on(NSWindow.didChangeOcclusionStateNotification) { if $0.window?.isVisible == false { $0.shown = false } }
            if window.isVisible { arrive() } else { dock() }
        }

        private var target: CGPoint? {
            guard let window, let screen = window.screen else { return nil }
            return Presence.docked(window.frame.size, in: screen.visibleFrame)
        }

        private func dock() {
            guard let window, let target, window.frame.origin != target else { return }
            window.setFrameOrigin(target)
        }

        private func arrive() {
            dock()
            guard !shown, let window else { return }
            shown = true
            guard animate, let layer = window.contentView?.superview?.layer else { return }
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = 72
            slide.toValue = 0
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            let group = CAAnimationGroup()
            group.animations = [slide, fade]
            group.duration = 0.22
            group.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            layer.add(group, forKey: "arrive")
        }
        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
    func makeNSView(context: Context) -> Anchor { let view = Anchor(); view.animate = animate; return view }
    func updateNSView(_ view: Anchor, context: Context) { view.animate = animate }
}

struct AtlasMonitorMenu: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("reduceAtlasMotion") private var reducePreference = false
    @ObservedObject var owner: Model
    @ObservedObject var preferences: Preferences
    @StateObject private var model = HealthModel()
    @ObservedObject private var monitor = Sentinel.shared
    @StateObject private var navigation = MonitorNavigation()
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @AppStorage("activity") private var activity = Data()

    private func route(_ key: MonitorAction) {
        if navigation.open(key, folders: owner.atlas, noBattery: model.snapshot.battery == "No battery") { return }
        switch key {
        case .settings, .updates:
            preferences.page = key == .updates ? .updates : .general
            if key == .updates {
                preferences.notice = nil
                preferences.check(busy: owner.busy || monitor.running != nil, manual: true)
            }
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
            return
        case .quit: NSApp.terminate(nil); return
        case .storage, .cpu, .memory, .battery, .network: return // opened in place above
        case .activity: owner.tool = .activity
        case .protection: owner.tool = .protection
        case .alerts: owner.tool = .automation
        case .cleanScreen: ScreenCleaningOwner.shared.openFromMenu { owner.tool = .screenCleaning }
        case .scan: owner.tool = .smart
        case .main: break
        }
        showMain()
    }

    private func showMain() {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    var body: some View {
        let animate = MenuEntrance.animated(reduced: reduced, preference: reducePreference, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        let latest = (try? JSONDecoder().decode([ActivityRecord].self, from: activity))?.first
        let running = owner.smartJob != nil || owner.job != nil
        let prompt = running ? "Scan in progress" :
            model.snapshot.low ? "Storage is running low. Review large files." :
            owner.stale ? "Refresh storage totals after cleanup." :
            "Check storage and review old files."
        MonitorPanel(navigation: navigation, live: model.snapshot,
                     maxHeight: MonitorDetail.height(visible: NSScreen.main?.visibleFrame.height),
                     reviewStorage: { owner.tool = .bubbles; showMain() },
                     dashboard: MonitorDashboard(data: model.snapshot, scanner: LocalProtection.engine() != nil,
                         activity: monitor.running != nil ? "Scanning…" : latest?.kind ?? "No history",
                         recent: latest?.time.formatted(date: .abbreviated, time: .shortened) ?? "View activity",
                         suggestion: prompt, scanning: running, route: route))
            .background(RightEdge(animate: animate))
            .studioRoot("Menu bar", satellite: true) { route(.main) }
            .task { await model.observe() }
    }
}
#endif
