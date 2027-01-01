import AppKit
import Combine
import SwiftUI
import UserNotifications

// The page, the black windows and the reminder. The input lock itself is in ScreenCleaning.swift.

struct CleaningDisplay: Equatable {
    var frame: CGRect
    var isMain: Bool
}

@MainActor protocol CleaningCover: AnyObject {
    func close()
}

/// Everything that puts something on the displays. Only the live one shows windows or touches the cursor.
@MainActor protocol CleaningStage: AnyObject {
    func displays() -> [CleaningDisplay]
    /// A black window filling `display`. `leave` runs for Cmd+Esc typed into it.
    func cover(_ display: CleaningDisplay, content: AnyView, leave: @escaping @MainActor () -> Void) -> CleaningCover
    /// `untilMoved` keeps the pointer usable: it is hidden only until the mouse moves.
    func hideCursor(untilMoved: Bool)
    func showCursor()
}

/// One per app, apart from any page or window, so a session started anywhere ends cleanly.
/// The black windows follow the session state and nothing else.
@MainActor final class ScreenCleaningOwner: ObservableObject {
    static let accessibilitySettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    @Published var duration = ScreenCleaningDuration.oneMinute
    /// Nil until it has been looked up.
    @Published private(set) var canLock: Bool?

    private let makeSession: () -> ScreenCleaning
    private let stage: CleaningStage
    private let open: (URL) -> Void
    private var made: ScreenCleaning?
    private var watch: AnyCancellable?
    private var covers: [CleaningCover] = []

    init(session: @escaping () -> ScreenCleaning, stage: CleaningStage, open: @escaping (URL) -> Void) {
        makeSession = session
        self.stage = stage
        self.open = open
    }

    var session: ScreenCleaning {
        if let made { return made }
        let session = makeSession()
        made = session
        // Published sends the new value before it is stored, so only the value passed in counts.
        watch = session.$state.sink { [weak self] state in
            MainActor.assumeIsolated { self?.follow(state) }
        }
        return session
    }

    func start() { session.start(duration) }
    func refreshAccess() { canLock = session.canLock }
    func openAccessibilitySettings() { open(Self.accessibilitySettings) }

    /// The menu entry only shows the page. A session starts from the button there.
    func openFromMenu(_ show: () -> Void) { show() }

    private func follow(_ state: ScreenCleaningState) {
        guard case .running(_, let locked) = state else { return uncover() }
        guard covers.isEmpty else { return }
        let session = session
        let leave: @MainActor () -> Void = { [weak session] in session?.leave() }
        covers = stage.displays().map { display in
            let content = CleaningCoverView(session: session, locked: locked, showsText: display.isMain, stop: leave)
            return stage.cover(display, content: AnyView(content), leave: leave)
        }
        // Without the lock there is a Stop button, which needs a pointer.
        if !covers.isEmpty { stage.hideCursor(untilMoved: !locked) }
    }

    private func uncover() {
        guard !covers.isEmpty else { return }
        covers.forEach { $0.close() }
        covers = []
        stage.showCursor()
    }
}

// MARK: - Black windows

/// A panel, so it can lie over full-screen apps, takes keys without activating anything and never
/// counts as one of the app's windows (Presence skips panels and untitled windows).
final class CleaningPanel: NSPanel, CleaningCover {
    private var leave: @MainActor () -> Void = {}

    /// Builds the window without showing it.
    static func make(frame: CGRect, content: AnyView, leave: @escaping @MainActor () -> Void) -> CleaningPanel {
        let panel = CleaningPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: true)
        panel.leave = leave
        panel.isReleasedWhenClosed = false
        // Above the menu bar (24), status items and the Dock, but below the shielding level, so the
        // lock screen and login window still come out on top.
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .black
        panel.isOpaque = true
        panel.hasShadow = false
        panel.animationBehavior = .none
        let host = CleaningHost(rootView: content)
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(frame, display: false)
        return panel
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private func stops(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 53, event.modifierFlags.contains(.command) else { return false }
        leave()
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool { stops(event) || super.performKeyEquivalent(with: event) }
    // Other keys stop here without the error sound.
    override func keyDown(with event: NSEvent) { _ = stops(event) }
    // Esc alone or Cmd+period must not close a window the session still needs.
    override func cancelOperation(_ sender: Any?) {}

    override func close() {
        orderOut(nil)
        super.close()
        contentView = nil
    }
}

private final class CleaningHost: NSHostingView<AnyView> {
    // The first click on Stop counts, also after another app took the focus.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Dim on purpose: dust and smears have to stay visible.
struct CleaningCoverView: View {
    @ObservedObject var session: ScreenCleaning
    let locked: Bool
    let showsText: Bool
    let stop: @MainActor () -> Void

    static func clock(_ seconds: Int) -> String {
        "\(seconds / 60):" + String(format: "%02d", seconds % 60)
    }

    var body: some View {
        GeometryReader { geometry in
            let scale = min(1, geometry.size.height / 800, geometry.size.width / 1000)
            ZStack {
                Color.black
                if showsText {
                    VStack(spacing: 24 * scale) {
                        Text(Self.clock(session.remaining))
                            .font(.system(size: max(64, 150 * scale), weight: .light, design: .rounded)).monospacedDigit()
                        Text("Press Cmd+Esc to stop").font(.system(size: max(17, 24 * scale)))
                        if !locked {
                            Text("Keys and clicks are not blocked").font(.system(size: max(17, 24 * scale), weight: .semibold))
                            CleaningStopButton(stop: stop).frame(width: 140, height: 46)
                        }
                    }
                    .multilineTextAlignment(.center).padding(24)
                    .foregroundStyle(Color(white: 0.5))
                }
            }
        }.ignoresSafeArea()
    }
}

/// An AppKit button: it takes the first click in a window that is not active.
private struct CleaningStopButton: NSViewRepresentable {
    let stop: @MainActor () -> Void

    final class Stop: NSButton {
        var stop: @MainActor () -> Void = {}
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        @objc func pressed() { stop() }
    }

    func makeNSView(context: Context) -> Stop {
        let button = Stop()
        button.isBordered = false
        button.attributedTitle = NSAttributedString(string: "Stop", attributes: [
            .font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: NSColor(white: 0.5, alpha: 1)])
        button.wantsLayer = true
        button.layer?.cornerRadius = 23
        button.layer?.borderWidth = 1
        button.layer?.borderColor = NSColor(white: 0.35, alpha: 1).cgColor
        button.target = button
        button.action = #selector(Stop.pressed)
        button.stop = stop
        return button
    }

    func updateNSView(_ button: Stop, context: Context) { button.stop = stop }
}

// MARK: - Page

enum CleaningText {
    static func ended(_ state: ScreenCleaningState) -> String? {
        switch state {
        case .ready, .running: nil
        case .finished: "Finished. The full time ran out."
        case .leftEarly(let reason):
            switch reason {
            case .user: "You stopped it early."
            case .sleep: "Ended early because the Mac or its display went to sleep."
            case .screenLock: "Ended early because the screen was locked or the user was switched."
            case .displayChange: "Ended early because a display was connected, removed or changed."
            case .tapDisabled: "Ended early because macOS stopped the input lock."
            case .secureInput: "Ended early because another app kept secure keyboard entry on, so keys could no longer be blocked. Close its password field and try again."
            case .appQuit: "Ended early because Folder Atlas was quitting."
            }
        }
    }

    static func lock(_ reason: ScreenCleaningUnlocked?) -> String {
        switch reason {
        case nil: "Keys and clicks were locked."
        case .noAccessibility: "Keys and clicks were not blocked, because Folder Atlas had no Accessibility access."
        case .secureInput: "Keys and clicks were not blocked, because another app had secure keyboard entry on. Close its password field and try again."
        case .tapFailed: "Keys and clicks were not blocked, because macOS did not allow the input lock."
        }
    }
}

struct ScreenCleaningPane: View {
    @ObservedObject private var owner: ScreenCleaningOwner
    @ObservedObject private var session: ScreenCleaning

    init(owner: ScreenCleaningOwner) {
        self.owner = owner
        session = owner.session
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                AtlasWiper()
                Label("Screen Cleaning", systemImage: "sparkles.tv").font(.title.bold()).foregroundStyle(.mint)
                Text("Turns every display black, so you can see dust and smears while you wipe. With Accessibility access it also blocks keys and clicks, so the keyboard and trackpad can be cleaned too.")
                    .font(.system(size: 16)).lineSpacing(5).fixedSize(horizontal: false, vertical: true)
                if owner.canLock == false { access }
                if let ended = CleaningText.ended(session.state) { result(ended) }
                controls
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
        .atlasPanel()
        .onAppear { owner.refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            owner.refreshAccess()
        }
    }

    private func card(tint: Color = .white, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 14, content: content)
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(tint.opacity(0.2)))
    }

    private var access: some View {
        card(tint: .orange) {
            Label("Input is not locked", systemImage: "lock.open").font(.headline).foregroundStyle(.orange)
            Text("Without Accessibility access the screen still goes black, but keys and clicks are not blocked. If Folder Atlas is not in the list, add it with the + button.")
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            Button("Open Accessibility Settings") { owner.openAccessibilitySettings() }
        }
    }

    private func result(_ ended: String) -> some View {
        card {
            Text("Last session").font(.headline)
            Text(ended + " " + CleaningText.lock(session.unlockedReason))
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }

    private func key(_ name: String) -> some View {
        Text(name).font(.system(size: 15, weight: .semibold, design: .rounded))
            .padding(.horizontal, 10).frame(height: 30)
            .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.35)))
    }

    private var controls: some View {
        card {
            Picker("Duration", selection: $owner.duration) {
                Text("30 s").tag(ScreenCleaningDuration.halfMinute)
                Text("1 min").tag(ScreenCleaningDuration.oneMinute)
                Text("2 min").tag(ScreenCleaningDuration.twoMinutes)
            }.pickerStyle(.segmented).fixedSize()
            HStack(spacing: 6) {
                key("Cmd")
                Text("+").foregroundStyle(.secondary)
                key("Esc")
                Text("stops it at any time").font(.system(size: 16, weight: .semibold)).padding(.leading, 6)
            }.accessibilityElement(children: .ignore).accessibilityLabel("Press Cmd+Esc to stop at any time")
            Button { owner.start() } label: {
                Text(owner.canLock == false ? "Black out without lock" : "Start cleaning")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(red: 0.03, green: 0.07, blue: 0.14))
                    .padding(.horizontal, 24).frame(height: 42)
                    .background(.mint, in: Capsule()).contentShape(Capsule())
            }.buttonStyle(AtlasPress()).disabled(session.state.isRunning)
            Text("Some trackpad gestures, the power button and Touch ID are not blocked.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Reminder

@MainActor protocol ReminderCenter: AnyObject {
    func isAllowed() async -> Bool
    /// Shows the macOS permission question the first time.
    func askPermission() async -> Bool
    func pending() async -> [UNNotificationRequest]
    func add(_ request: UNNotificationRequest) async throws
    func remove(_ identifier: String)
}

/// One repeating notification that macOS delivers. What the picker shows is read from macOS, not stored.
@MainActor final class CleaningReminder: ObservableObject {
    enum Rhythm: String, CaseIterable {
        case off = "Off", weekly = "Weekly", monthly = "Monthly"

        /// Mondays or the first of the month, at 10:00.
        var date: DateComponents? {
            switch self {
            case .off: nil
            case .weekly: DateComponents(hour: 10, minute: 0, weekday: 2)
            case .monthly: DateComponents(day: 1, hour: 10, minute: 0)
            }
        }
    }

    static let identifier = "screen-cleaning-reminder"
    static let refused = "Notifications are not allowed, so the reminder is off. Allow them for Folder Atlas in System Settings."

    @Published private(set) var rhythm = Rhythm.off
    @Published private(set) var busy = false
    @Published private(set) var note: String?
    private let center: ReminderCenter

    init(center: ReminderCenter) { self.center = center }

    func check() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let request = await center.pending().first { $0.identifier == Self.identifier }
        guard let date = (request?.trigger as? UNCalendarNotificationTrigger)?.dateComponents else {
            rhythm = .off
            return
        }
        guard await center.isAllowed() else { return turnOff(Self.refused) }
        rhythm = date.weekday != nil ? .weekly : .monthly
        note = nil
    }

    func choose(_ wanted: Rhythm) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        guard let date = wanted.date else { return turnOff(nil) }
        guard await center.askPermission() else { return turnOff(Self.refused) }
        let content = UNMutableNotificationContent()
        content.title = "Folder Atlas"
        content.body = "Time to clean the screen."
        let trigger = UNCalendarNotificationTrigger(dateMatching: date, repeats: true)
        do {
            // The fixed identifier replaces an earlier reminder.
            try await center.add(UNNotificationRequest(identifier: Self.identifier, content: content, trigger: trigger))
            rhythm = wanted
            note = nil
        } catch {
            turnOff("The reminder could not be scheduled. " + error.localizedDescription)
        }
    }

    private func turnOff(_ message: String?) {
        center.remove(Self.identifier)
        rhythm = .off
        note = message
    }
}

struct CleaningReminderSection: View {
    @ObservedObject var reminder: CleaningReminder
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Remind me to clean the screen").font(.headline)
            Picker("Remind me to clean the screen", selection: Binding(get: { reminder.rhythm },
                                                                      set: { value in Task { await reminder.choose(value) } })) {
                ForEach(CleaningReminder.Rhythm.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().disabled(reminder.busy)
            Text("Weekly arrives on Mondays at 10:00, Monthly on the 1st at 10:00. macOS delivers it, so Folder Atlas does not have to run.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let note = reminder.note {
                Text(note).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await reminder.check() }
    }
}

// Tests are built with HEALTH_TEST, so no test can show a window, hide the cursor or schedule anything.
#if !HEALTH_TEST
extension ScreenCleaningOwner {
    static let shared = ScreenCleaningOwner(session: { ScreenCleaning.live() }, stage: LiveCleaningStage(),
                                            open: { NSWorkspace.shared.open($0) })
}

extension CleaningReminder {
    static let shared = CleaningReminder(center: LiveReminderCenter())
}

private final class LiveCleaningStage: CleaningStage {
    private var hidden = false

    func displays() -> [CleaningDisplay] {
        let main = NSScreen.main ?? NSScreen.screens.first
        return NSScreen.screens.map { CleaningDisplay(frame: $0.frame, isMain: $0 == main) }
    }

    func cover(_ display: CleaningDisplay, content: AnyView, leave: @escaping @MainActor () -> Void) -> CleaningCover {
        let panel = CleaningPanel.make(frame: display.frame, content: content, leave: leave)
        panel.orderFrontRegardless()
        if display.isMain { panel.makeKey() }
        return panel
    }

    func hideCursor(untilMoved: Bool) {
        if untilMoved {
            NSCursor.setHiddenUntilMouseMoves(true)
        } else {
            NSCursor.hide()
            hidden = true
        }
    }

    func showCursor() {
        if hidden { NSCursor.unhide() } else { NSCursor.setHiddenUntilMouseMoves(false) }
        hidden = false
    }
}

private final class LiveReminderCenter: ReminderCenter {
    private var center: UNUserNotificationCenter { .current() }
    func isAllowed() async -> Bool {
        let status = await center.notificationSettings().authorizationStatus
        return status == .authorized || status == .provisional
    }
    func askPermission() async -> Bool { (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false }
    func pending() async -> [UNNotificationRequest] { await center.pendingNotificationRequests() }
    func add(_ request: UNNotificationRequest) async throws { try await center.add(request) }
    func remove(_ identifier: String) { center.removePendingNotificationRequests(withIdentifiers: [identifier]) }
}
#endif
