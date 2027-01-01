// sources: ScreenCleaning.swift ScreenCleaningView.swift Presence.swift Automation.swift AtlasPanel.swift Scan.swift Rules.swift SafeTrash.swift Duplicates.swift KeepOne.swift Review.swift Records.swift FileRequest.swift Health.swift Monitor.swift MonitorDetail.swift Readings.swift TopApps.swift SpeedTest.swift SystemCommand.swift Maintenance.swift StartupItems.swift Sensors.swift DeviceBatteries.swift
import AppKit
import SwiftUI
import UserNotifications

#if !HEALTH_TEST
#error("Build with -D HEALTH_TEST, so no window, cursor, event tap or notification can be real")
#endif

// Stand-ins for the two app types the Automation page names.
@MainActor final class Model: ObservableObject { var busy = false }
@MainActor final class DefinitionUpdates {
    static let shared = DefinitionUpdates()
    func start() {}
}

func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

final class FakeTap: ScreenCleaningTap, @unchecked Sendable {
    var isActive = true
    func release() { isActive = false }
}

final class FakeSystem: ScreenCleaningSystem, @unchecked Sendable {
    var time: TimeInterval = 100
    var trusted = true
    var secure = false
    var taps = 0
    var swallow: (@Sendable (ScreenCleaningInput) -> Bool)?
    var hardStop: (@Sendable () -> Void)?
    var second: (@MainActor () -> Void)?
    var interrupt: (@MainActor (ScreenCleaningExit) -> Void)?
    /// Runs while the session is still being set up.
    var duringSetup: (@MainActor (FakeSystem) -> Void)?

    func now() -> TimeInterval { time }
    func after(_ seconds: TimeInterval, _ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        if seconds > 1 { hardStop = action }
        return {}
    }
    @MainActor var isAccessibilityTrusted: Bool { trusted }
    @MainActor var isSecureInputOn: Bool { secure }
    @MainActor func makeTap(_ swallow: @escaping @Sendable (ScreenCleaningInput) -> Bool) -> ScreenCleaningTap? {
        taps += 1
        self.swallow = swallow
        return FakeTap()
    }
    @MainActor func everySecond(_ action: @escaping @MainActor () -> Void) -> () -> Void {
        second = action
        return {}
    }
    @MainActor func interruptions(_ action: @escaping @MainActor (ScreenCleaningExit) -> Void) -> () -> Void {
        interrupt = action
        return {}
    }
    @MainActor func keepDisplayAwake() -> () -> Void {
        duringSetup?(self)
        return {}
    }
}

/// Builds the real panels and never shows one.
@MainActor final class FakeStage: CleaningStage {
    final class Cover: CleaningCover {
        let panel: CleaningPanel
        let display: CleaningDisplay
        var closed = 0
        init(_ panel: CleaningPanel, _ display: CleaningDisplay) {
            self.panel = panel
            self.display = display
        }
        func close() {
            closed += 1
            panel.close()
        }
    }
    static let two = [CleaningDisplay(frame: CGRect(x: 0, y: 0, width: 1440, height: 900), isMain: true),
                      CleaningDisplay(frame: CGRect(x: 1440, y: 0, width: 800, height: 480), isMain: false)]
    var screens = FakeStage.two
    var covers: [Cover] = []
    var hidden: [Bool] = []
    var shown = 0

    func displays() -> [CleaningDisplay] { screens }
    func cover(_ display: CleaningDisplay, content: AnyView, leave: @escaping @MainActor () -> Void) -> CleaningCover {
        let cover = Cover(CleaningPanel.make(frame: display.frame, content: content, leave: leave), display)
        covers.append(cover)
        return cover
    }
    func hideCursor(untilMoved: Bool) { hidden.append(untilMoved) }
    func showCursor() { shown += 1 }

    var open: Int { covers.filter { $0.closed == 0 }.count }
}

@MainActor final class Rig {
    let system = FakeSystem()
    let stage = FakeStage()
    var made = 0
    var opened: [URL] = []
    lazy var owner = ScreenCleaningOwner(session: { [unowned self] in
        made += 1
        return ScreenCleaning(system: system)
    }, stage: stage, open: { [unowned self] in opened.append($0) })

    var state: ScreenCleaningState { owner.session.state }
}

@MainActor final class FakeCenter: ReminderCenter {
    var allowed = true
    var asked = 0
    var requests: [String: UNNotificationRequest] = [:]
    var added = 0
    var removed: [String] = []
    var failure: Error?

    func isAllowed() async -> Bool { allowed }
    func askPermission() async -> Bool {
        asked += 1
        return allowed
    }
    func pending() async -> [UNNotificationRequest] { Array(requests.values) }
    func add(_ request: UNNotificationRequest) async throws {
        if let failure { throw failure }
        added += 1
        requests[request.identifier] = request
    }
    func remove(_ identifier: String) {
        removed.append(identifier)
        requests[identifier] = nil
    }
}

@main struct ScreenCleaningViewCheck {
    static let backdrop = Color(red: 0.044, green: 0.061, blue: 0.125)

    @MainActor static func settle() async {
        for _ in 0..<5 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(20))
    }

    // MARK: windows

    @MainActor static func everyEnd() async {
        let key = ScreenCleaningInput(type: ScreenCleaningEvents.keyDown, keyCode: 53, flags: .maskCommand)
        let ends: [(String, Bool, ScreenCleaningState, @MainActor (Rig) -> Void)] = [
            ("countdown", true, .finished, { $0.system.time += 61; $0.system.second?() }),
            ("hard stop", true, .finished, { $0.system.hardStop?() }),
            ("leave", true, .leftEarly(.user), { $0.owner.session.leave() }),
            ("Cmd+Esc in the lock", true, .leftEarly(.user), { _ = $0.system.swallow?(key) }),
            ("sleep", true, .leftEarly(.sleep), { $0.system.interrupt?(.sleep) }),
            ("screen lock", true, .leftEarly(.screenLock), { $0.system.interrupt?(.screenLock) }),
            ("display change", true, .leftEarly(.displayChange), { $0.system.interrupt?(.displayChange) }),
            ("app quit", true, .leftEarly(.appQuit), { $0.system.interrupt?(.appQuit) }),
            ("tap disabled", true, .leftEarly(.tapDisabled),
             { _ = $0.system.swallow?(ScreenCleaningInput(type: ScreenCleaningEvents.tapDisabledByTimeout)) }),
            ("secure input", true, .leftEarly(.secureInput),
             { rig in rig.system.secure = true; for _ in 0..<3 { rig.system.time += 1; rig.system.second?() } }),
            ("unlocked countdown", false, .finished, { $0.system.time += 61; $0.system.second?() }),
            ("unlocked sleep", false, .leftEarly(.sleep), { $0.system.interrupt?(.sleep) }),
        ]
        for (name, locked, outcome, end) in ends {
            let rig = Rig()
            rig.system.trusted = locked
            expect(rig.made == 0, "session made before it was needed")
            rig.owner.start()
            expect(rig.made == 1 && rig.state.isRunning, "\(name): not running")
            expect(rig.stage.covers.map(\.display) == FakeStage.two, "\(name): one window per screen")
            expect(rig.stage.open == 2 && rig.stage.hidden == [!locked] && rig.stage.shown == 0, "\(name): open state")

            // A second start changes nothing.
            rig.owner.start()
            expect(rig.stage.covers.count == 2 && rig.stage.hidden.count == 1, "\(name): opened twice")

            end(rig)
            await settle()
            expect(rig.state == outcome, "\(name): \(rig.state)")
            expect(rig.stage.covers.allSatisfy { $0.closed == 1 }, "\(name): windows closed \(rig.stage.covers.map(\.closed))")
            expect(rig.stage.shown == 1 && rig.stage.hidden.count == 1, "\(name): cursor not balanced")

            // Late or repeated ends close nothing again.
            rig.owner.session.leave()
            rig.system.hardStop?()
            rig.system.interrupt?(.sleep)
            rig.owner.session.reset()
            await settle()
            expect(rig.stage.covers.allSatisfy { $0.closed == 1 } && rig.stage.shown == 1, "\(name): closed twice")
            expect(rig.stage.covers.allSatisfy { !$0.panel.isVisible }, "a window was shown")

            // And the next session gets new windows.
            rig.system.secure = false
            rig.owner.start()
            expect(rig.stage.covers.count == 4 && rig.stage.open == 2, "\(name): no new windows")
            rig.owner.session.leave()
            expect(rig.stage.open == 0 && rig.stage.shown == 2, "\(name): second session left windows")
        }

        // Ended while still being set up, by an interruption or by the hard stop.
        for (name, setup) in [("interrupted", { (s: FakeSystem) in s.interrupt?(.sleep) }),
                              ("expired", { (s: FakeSystem) in s.hardStop?() })] as [(String, @MainActor (FakeSystem) -> Void)] {
            let rig = Rig()
            rig.system.duringSetup = setup
            rig.owner.start()
            await settle()
            expect(!rig.state.isRunning, "\(name) during start: still running")
            expect(rig.stage.open == 0, "\(name) during start: window left open")
            expect(rig.stage.covers.allSatisfy { $0.closed == 1 } && rig.stage.shown == rig.stage.hidden.count,
                   "\(name) during start: not balanced")
        }

        // No display at all: nothing to hide the cursor for.
        let none = Rig()
        none.stage.screens = []
        none.owner.start()
        none.owner.session.leave()
        expect(none.stage.hidden.isEmpty && none.stage.shown == 0, "cursor touched without a window")
    }

    // MARK: keys, window setup, Stop

    static func event(_ code: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: code)!
    }

    static func buttons(in view: NSView) -> [NSButton] {
        ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons)
    }

    @MainActor static func unlocked() async {
        for viaKeyDown in [false, true] {
            let rig = Rig()
            rig.system.trusted = false
            rig.owner.start()
            expect(rig.system.taps == 0, "tap without access")
            let panel = rig.stage.covers[1].panel
            for harmless in [event(53, []), event(12, .command), event(53, .option)] {
                panel.keyDown(with: harmless)
                _ = panel.performKeyEquivalent(with: harmless)
            }
            panel.cancelOperation(nil)
            expect(rig.state.isRunning && rig.stage.open == 2, "a plain key ended the session")
            if viaKeyDown { panel.keyDown(with: event(53, .command)) }
            else { expect(panel.performKeyEquivalent(with: event(53, .command)), "Cmd+Esc not taken") }
            expect(rig.state == .leftEarly(.user) && rig.stage.open == 0 && rig.stage.shown == 1, "Cmd+Esc did not leave")
        }

        let rig = Rig()
        rig.system.trusted = false
        rig.owner.start()
        let panel = rig.stage.covers[0].panel
        expect(panel.level == .screenSaver && panel.level.rawValue > NSWindow.Level.mainMenu.rawValue
            && panel.level.rawValue > NSWindow.Level.statusBar.rawValue, "window level")
        expect(panel.level.rawValue < Int(CGShieldingWindowLevel()), "above the lock screen")
        expect(panel.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary]), "spaces")
        expect(panel.canBecomeKey && !panel.canBecomeMain && !panel.hidesOnDeactivate, "key behaviour")
        expect(panel.styleMask.contains(.nonactivatingPanel) && !panel.styleMask.contains(.titled), "counts as an app window")
        expect(panel.isOpaque && panel.backgroundColor == .black && panel.frame == FakeStage.two[0].frame, "not a black full frame")
        expect(!Presence.windows.contains(panel), "Presence counts the black window")

        let host = panel.contentView!
        host.layoutSubtreeIfNeeded()
        await settle()
        let stops = buttons(in: host).filter { $0.title == "Stop" }
        expect(stops.count == 1 && stops[0].acceptsFirstMouse(for: nil), "no Stop button")
        stops[0].performClick(nil)
        await settle()
        expect(rig.state == .leftEarly(.user) && rig.stage.open == 0, "Stop did not leave")
        expect(!panel.isVisible, "a window was shown")
    }

    // MARK: menu

    @MainActor static func menu() throws {
        let rig = Rig()
        var shown = 0
        rig.owner.openFromMenu { shown += 1 }
        expect(shown == 1, "menu did not open the page")
        expect(rig.made == 0 && rig.stage.covers.isEmpty && rig.system.taps == 0 && rig.stage.hidden.isEmpty,
               "the menu entry started a session")
        expect(MonitorAction.cleanScreen.topic == nil, "menu entry opens a panel")
        let source = try String(contentsOfFile: "Monitor.swift", encoding: .utf8)
        expect(source.contains("case .cleanScreen: ScreenCleaningOwner.shared.openFromMenu { owner.tool = .screenCleaning }\n"),
               "menu routing changed")
        expect(!source.contains(".start("), "the menu file starts something")
        let view = try String(contentsOfFile: "ScreenCleaningView.swift", encoding: .utf8)
        expect(!view.contains("setActivationPolicy") && !view.contains("Timer") && !view.contains("TimelineView"),
               "policy change or polling")
    }

    // MARK: reminder

    @MainActor static func reminder() async {
        let center = FakeCenter()
        let reminder = CleaningReminder(center: center)
        await reminder.check()
        expect(reminder.rhythm == .off && center.asked == 0 && center.added == 0, "not off by default")

        func trigger() -> UNCalendarNotificationTrigger? {
            expect(center.requests.count <= 1, "more than one reminder")
            return center.requests[CleaningReminder.identifier]?.trigger as? UNCalendarNotificationTrigger
        }
        await reminder.choose(.weekly)
        var date = trigger()!.dateComponents
        expect(trigger()!.repeats && date.weekday == 2 && date.hour == 10 && date.minute == 0
            && date.day == nil && date.month == nil, "weekly components \(date)")
        expect(reminder.rhythm == .weekly && center.asked == 1, "weekly state")

        await reminder.choose(.monthly)
        date = trigger()!.dateComponents
        expect(trigger()!.repeats && date.day == 1 && date.hour == 10 && date.minute == 0
            && date.weekday == nil && date.month == nil, "monthly components \(date)")
        expect(reminder.rhythm == .monthly && center.added == 2, "not replaced")

        // A new launch reads the schedule back.
        let again = CleaningReminder(center: center)
        await again.check()
        expect(again.rhythm == .monthly, "schedule not read back")

        let asked = center.asked
        await reminder.choose(.off)
        expect(center.requests.isEmpty && center.removed == [CleaningReminder.identifier] && reminder.rhythm == .off
            && center.asked == asked, "not removed")

        center.allowed = false
        await reminder.choose(.weekly)
        expect(reminder.rhythm == .off && center.requests.isEmpty && center.added == 2
            && reminder.note == CleaningReminder.refused, "refused permission shown as active")

        center.allowed = true
        await reminder.choose(.weekly)
        expect(reminder.note == nil, "stale note")
        center.allowed = false
        await reminder.check()
        expect(reminder.rhythm == .off && center.requests.isEmpty && reminder.note == CleaningReminder.refused,
               "withdrawn permission shown as active")

        center.allowed = true
        center.failure = CocoaError(.featureUnsupported)
        await reminder.choose(.monthly)
        expect(reminder.rhythm == .off && reminder.note?.hasPrefix("The reminder could not be scheduled") == true,
               "failure reported as success")
    }

    // MARK: pictures

    @MainActor static func picture(_ view: some View, _ size: CGSize, _ name: String) async throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height, alignment: .top)
            .environment(\.colorScheme, .dark))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("No image for \(name)") }
        host.cacheDisplay(in: host.bounds, to: image)
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: ".build/cleaning-\(name).png"))
        return image
    }

    static func brightest(_ image: NSBitmapImageRep) -> CGFloat {
        var most: CGFloat = 0
        for x in stride(from: 0, to: image.pixelsWide, by: 2) {
            for y in stride(from: 0, to: image.pixelsHigh, by: 2) {
                most = max(most, image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.brightnessComponent ?? 0)
            }
        }
        return most
    }

    @MainActor static func page(_ rig: Rig, _ name: String) async throws {
        _ = try await picture(ScreenCleaningPane(owner: rig.owner).padding(20).background(backdrop),
                              CGSize(width: 643, height: 660), name)
    }

    @MainActor static func pictures() async throws {
        let access = Rig()
        try await page(access, "page-access")
        expect(access.owner.canLock == true, "access not looked up when the page appears")
        // Coming back from System Settings.
        access.system.trusted = false
        let host = NSHostingView(rootView: ScreenCleaningPane(owner: access.owner))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 600), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        await settle()
        access.system.trusted = true
        access.owner.refreshAccess()
        access.system.trusted = false
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        await settle()
        expect(access.owner.canLock == false, "access not rechecked when the app becomes active")

        // The page goes away during a session: the windows stay until the session ends.
        access.owner.start()
        window.contentView = nil
        await settle()
        expect(access.stage.open == 2 && access.state.isRunning, "closing the page changed the session")
        access.system.interrupt?(.sleep)
        expect(access.stage.open == 0 && access.stage.shown == 1, "windows left after the page was gone")

        let without = Rig()
        without.system.trusted = false
        try await page(without, "page-no-access")
        without.owner.openAccessibilitySettings()
        expect(without.opened == [ScreenCleaningOwner.accessibilitySettings], "settings link")

        let finished = Rig()
        finished.owner.start()
        finished.system.time += 61
        finished.system.second?()
        try await page(finished, "page-finished")
        let early = Rig()
        early.system.trusted = false
        early.owner.start()
        early.owner.session.leave()
        try await page(early, "page-early")

        for exit in [ScreenCleaningExit.user, .sleep, .screenLock, .displayChange, .tapDisabled, .secureInput, .appQuit] {
            expect(CleaningText.ended(.leftEarly(exit)) != nil, "no text for \(exit)")
        }
        expect(Set([ScreenCleaningExit.user, .sleep, .screenLock, .displayChange, .tapDisabled, .secureInput, .appQuit]
            .map { CleaningText.ended(.leftEarly($0))! }).count == 7, "two reasons read the same")
        expect(Set([nil, .noAccessibility, .secureInput, .tapFailed].map(CleaningText.lock)).count == 4, "lock texts")
        expect(CleaningText.ended(.ready) == nil && CleaningCoverView.clock(120) == "2:00" && CleaningCoverView.clock(7) == "0:07",
               "texts")

        for (locked, state) in [(true, "locked"), (false, "unlocked")] {
            let rig = Rig()
            rig.system.trusted = locked
            rig.owner.start()
            for (size, screen) in [(CGSize(width: 1440, height: 900), "1440"), (CGSize(width: 800, height: 480), "small")] {
                let image = try await picture(CleaningCoverView(session: rig.owner.session, locked: locked, showsText: true,
                                                                stop: {}), size, "black-\(state)-\(screen)")
                let most = brightest(image)
                expect(most > 0.3 && most < 0.6, "text brightness \(most)")
                expect(brightestCorner(image) == 0, "background is not pure black")
            }
            let other = try await picture(CleaningCoverView(session: rig.owner.session, locked: locked, showsText: false,
                                                            stop: {}), CGSize(width: 800, height: 480), "black-secondary")
            expect(brightest(other) == 0, "secondary screen is not pure black")
            rig.owner.session.leave()
        }

        var data = MonitorSnapshot()
        data.capacity = 500_000_000_000
        data.free = 68_200_000_000
        data.history = [5, 10, 14, 67, 26, 34, 10, 40, 9, 47, 19, 26]
        data.memory = 8_100_000_000
        data.totalMemory = 17_179_869_184
        data.cpu = "26%"
        data.incoming = "3.2 MB/s"
        data.outgoing = "96 KB/s"
        data.battery = "72%"
        data.power = "Charging"
        let dashboard = MonitorDashboard(data: data, scanner: true, activity: "Cleanup candidates",
                                         recent: "Today at 11:24", suggestion: "Storage is running low. Review large files.",
                                         scanning: false) { _ in expect(false, "a render invoked an action") }
        let size = NSHostingView(rootView: dashboard).fittingSize
        expect(size.width == 408 && size.height < 650, "dashboard grew: \(size)")
        _ = try await picture(dashboard, size, "menu")

        let center = FakeCenter()
        let reminder = CleaningReminder(center: center)
        await reminder.choose(.weekly)
        _ = try await picture(AutomationPane(model: Model(), reminder: reminder).padding(20).background(backdrop),
                              CGSize(width: 643, height: 720), "automation")
        center.allowed = false
        await reminder.choose(.monthly)
        _ = try await picture(CleaningReminderSection(reminder: reminder).padding(24).background(backdrop),
                              CGSize(width: 560, height: 200), "reminder-refused")
    }

    static func brightestCorner(_ image: NSBitmapImageRep) -> CGFloat {
        [(2, 2), (image.pixelsWide - 3, image.pixelsHigh - 3)].map {
            image.colorAt(x: $0.0, y: $0.1)?.usingColorSpace(.deviceRGB)?.brightnessComponent ?? 1
        }.max()!
    }

    @MainActor static func main() async throws {
        _ = NSApplication.shared
        await everyEnd()
        await unlocked()
        try menu()
        await reminder()
        try await pictures()
        print("PASS one window per screen closed once on every end, cursor balanced, Cmd+Esc and Stop unlocked, menu starts nothing, reminder, offscreen pictures")
    }
}
