import CoreGraphics
import Foundation
import os

// Screen Cleaning Mode without its views. The one rule: the Mac never stays locked.
// The lock is an event tap owned by this process (a crash or kill removes it), and it is released by
// whichever comes first: the hard stop on its own queue, any event after the deadline, Cmd+Esc,
// an interruption, macOS disabling the tap, or the countdown on the main thread.

/// The only lengths a session can have.
enum ScreenCleaningDuration: Int, CaseIterable, Sendable {
    case halfMinute = 30, oneMinute = 60, twoMinutes = 120

    static let ceiling = 120

    /// The longest listed length that does not exceed `seconds`; the shortest one below that.
    init(seconds: Int) {
        self = Self.allCases.last { $0.rawValue <= seconds } ?? .halfMinute
    }
}

enum ScreenCleaningExit: Equatable, Sendable {
    /// Cmd+Esc, or `leave()`.
    case user
    case sleep
    case screenLock
    case displayChange
    case tapDisabled
    /// Another app kept secure keyboard entry on, so keys no longer reached the lock.
    case secureInput
    case appQuit
}

enum ScreenCleaningOutcome: Equatable, Sendable {
    case finished
    case leftEarly(ScreenCleaningExit)
}

enum ScreenCleaningUnlocked: Equatable, Sendable {
    case noAccessibility
    /// Another app has secure keyboard entry on, so keys would not reach the lock.
    case secureInput
    case tapFailed
}

enum ScreenCleaningState: Equatable, Sendable {
    case ready
    /// `end` is on the system's continuous clock. Views show `remaining`.
    case running(end: TimeInterval, locked: Bool)
    case finished
    case leftEarly(ScreenCleaningExit)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

struct ScreenCleaningMachine: Equatable {
    private(set) var state = ScreenCleaningState.ready
    private(set) var session = 0

    /// Nil while a session runs.
    mutating func start(end: TimeInterval, locked: Bool) -> Int? {
        guard !state.isRunning else { return nil }
        session += 1
        state = .running(end: end, locked: locked)
        return session
    }

    /// False for an old session and for a session that already ended.
    @discardableResult mutating func end(_ ending: Int, _ outcome: ScreenCleaningOutcome) -> Bool {
        guard ending == session, state.isRunning else { return false }
        switch outcome {
        case .finished: state = .finished
        case .leftEarly(let reason): state = .leftEarly(reason)
        }
        return true
    }

    mutating func reset() {
        if !state.isRunning { state = .ready }
    }
}

struct ScreenCleaningInput: Sendable {
    /// Raw CGEventType, or one of the AppKit types Core Graphics has no name for.
    var type: UInt32
    var keyCode: Int64 = 0
    var flags = CGEventFlags()
    var isRepeat = false
    var button: Int64 = 0
}

enum ScreenCleaningVerdict: Equatable, Sendable { case pass, swallow, leave }

enum ScreenCleaningEvents {
    static let leftDown: UInt32 = 1, leftUp: UInt32 = 2, rightDown: UInt32 = 3, rightUp: UInt32 = 4
    static let keyDown: UInt32 = 10, keyUp: UInt32 = 11, flagsChanged: UInt32 = 12
    static let systemDefined: UInt32 = 14 // media, brightness and volume keys
    static let otherDown: UInt32 = 25, otherUp: UInt32 = 26
    static let tapDisabledByTimeout: UInt32 = 0xFFFF_FFFE, tapDisabledByUserInput: UInt32 = 0xFFFF_FFFF
    static let escape: Int64 = 53

    /// Buttons, moves and drags, keys, system keys, scroll, tablet, and the trackpad gesture types.
    static let types: [UInt32] = [1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 14, 18, 19, 20, 22, 23, 24, 25, 26, 27,
                                  29, 30, 31, 32, 33, 34, 37, 38]
    static var mask: UInt64 { types.reduce(0) { $0 | 1 << UInt64($1) } }

    /// Cmd+Esc leaves, with any further modifier held as well: when in doubt, leave.
    static func decide(type: UInt32, keyCode: Int64, flags: CGEventFlags) -> ScreenCleaningVerdict {
        if type == tapDisabledByTimeout || type == tapDisabledByUserInput { return .leave }
        if type == keyDown && keyCode == escape && flags.contains(.maskCommand) { return .leave }
        return types.contains(type) ? .swallow : .pass
    }
}

/// Which keys and buttons went down while locked. A release without such a press belongs to something
/// held since before the lock: it must reach the app in front, or the key stays stuck there.
struct ScreenCleaningHeld {
    private var low: UInt64 = 0, high: UInt64 = 0, buttons: UInt64 = 0

    var isEmpty: Bool { low | high | buttons == 0 }

    /// True when the event is a release of something that was not pressed during the lock.
    mutating func releasesEarlierPress(_ input: ScreenCleaningInput) -> Bool {
        switch input.type {
        case ScreenCleaningEvents.keyDown:
            // A repeat comes from a key that may have been down before the lock.
            if !input.isRepeat { setKey(input.keyCode, true) }
        case ScreenCleaningEvents.keyUp:
            return !takeKey(input.keyCode)
        case ScreenCleaningEvents.flagsChanged:
            guard let down = Self.isModifierDown(input.keyCode, input.flags) else { return false }
            if down { setKey(input.keyCode, true) } else { return !takeKey(input.keyCode) }
        case ScreenCleaningEvents.leftDown, ScreenCleaningEvents.rightDown, ScreenCleaningEvents.otherDown:
            buttons |= Self.bit(input.button)
        case ScreenCleaningEvents.leftUp, ScreenCleaningEvents.rightUp, ScreenCleaningEvents.otherUp:
            let pressed = buttons & Self.bit(input.button) != 0
            buttons &= ~Self.bit(input.button)
            return !pressed
        default: break
        }
        return false
    }

    /// After leaving: true for the repeats and releases of what was pressed during the lock.
    mutating func drains(_ input: ScreenCleaningInput) -> Bool {
        switch input.type {
        case ScreenCleaningEvents.keyDown:
            if input.isRepeat { return hasKey(input.keyCode) }
            setKey(input.keyCode, false)
        case ScreenCleaningEvents.keyUp:
            return takeKey(input.keyCode)
        case ScreenCleaningEvents.flagsChanged:
            if Self.isModifierDown(input.keyCode, input.flags) == false { return takeKey(input.keyCode) }
            setKey(input.keyCode, false)
        case ScreenCleaningEvents.leftUp, ScreenCleaningEvents.rightUp, ScreenCleaningEvents.otherUp:
            let pressed = buttons & Self.bit(input.button) != 0
            buttons &= ~Self.bit(input.button)
            return pressed
        case ScreenCleaningEvents.leftDown, ScreenCleaningEvents.rightDown, ScreenCleaningEvents.otherDown:
            buttons &= ~Self.bit(input.button)
        default: break
        }
        return false
    }

    /// Nil for keys without a held state, such as Caps Lock.
    static func isModifierDown(_ keyCode: Int64, _ flags: CGEventFlags) -> Bool? {
        // Own side bit, both side bits, generic flag.
        let masks: (UInt64, UInt64, CGEventFlags)
        switch keyCode {
        case 55: masks = (0x08, 0x18, .maskCommand)
        case 54: masks = (0x10, 0x18, .maskCommand)
        case 56: masks = (0x02, 0x06, .maskShift)
        case 60: masks = (0x04, 0x06, .maskShift)
        case 58: masks = (0x20, 0x60, .maskAlternate)
        case 61: masks = (0x40, 0x60, .maskAlternate)
        case 59: masks = (0x01, 0x2001, .maskControl)
        case 62: masks = (0x2000, 0x2001, .maskControl)
        case 63: return flags.contains(.maskSecondaryFn)
        default: return nil
        }
        if flags.rawValue & masks.1 != 0 { return flags.rawValue & masks.0 != 0 }
        return flags.contains(masks.2)
    }

    private static func bit(_ number: Int64) -> UInt64 { number >= 0 && number < 64 ? 1 << UInt64(number) : 0 }

    private func hasKey(_ code: Int64) -> Bool { code < 64 ? low & Self.bit(code) != 0 : high & Self.bit(code - 64) != 0 }

    private mutating func setKey(_ code: Int64, _ down: Bool) {
        let low = code < 64, bit = Self.bit(low ? code : code - 64)
        if low { self.low = down ? self.low | bit : self.low & ~bit } else { high = down ? high | bit : high & ~bit }
    }

    private mutating func takeKey(_ code: Int64) -> Bool {
        let had = hasKey(code)
        setKey(code, false)
        return had
    }
}

/// An installed, enabled event tap. `release` works from any thread and more than once.
protocol ScreenCleaningTap: AnyObject, Sendable {
    var isActive: Bool { get }
    func release()
}

/// Everything the mode needs from macOS. Returned closures undo what the call did.
protocol ScreenCleaningSystem: AnyObject, Sendable {
    /// Seconds on a clock that keeps counting during sleep.
    func now() -> TimeInterval
    /// Runs `action` off the main thread.
    func after(_ seconds: TimeInterval, _ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void
    @MainActor var isAccessibilityTrusted: Bool { get }
    @MainActor var isSecureInputOn: Bool { get }
    /// `swallow` returns true when the event must not reach any app. Nil when no tap could be installed.
    @MainActor func makeTap(_ swallow: @escaping @Sendable (ScreenCleaningInput) -> Bool) -> ScreenCleaningTap?
    @MainActor func everySecond(_ action: @escaping @MainActor () -> Void) -> () -> Void
    @MainActor func interruptions(_ action: @escaping @MainActor (ScreenCleaningExit) -> Void) -> () -> Void
    @MainActor func keepDisplayAwake() -> () -> Void
}

/// A one-shot deadline on its own queue. One timer counts running time and one wall time, so neither
/// sleep nor a changed system clock can push the action back.
final class ScreenCleaningDeadline: @unchecked Sendable {
    private let timers: [DispatchSourceTimer]

    init(after seconds: TimeInterval, _ action: @escaping @Sendable () -> Void) {
        let queue = DispatchQueue(label: "screen-cleaning.deadline", qos: .userInteractive)
        timers = [DispatchSource.makeTimerSource(flags: .strict, queue: queue),
                  DispatchSource.makeTimerSource(flags: .strict, queue: queue)]
        timers[0].schedule(deadline: .now() + seconds, leeway: .milliseconds(100))
        timers[1].schedule(wallDeadline: .now() + seconds, leeway: .milliseconds(100))
        for timer in timers {
            timer.setEventHandler(handler: action)
            timer.resume()
        }
    }

    func cancel() { timers.forEach { $0.cancel() } }
}

/// The part of one session that the tap thread and the hard stop use. It never waits for the main thread.
private final class ScreenCleaningLock: Sendable {
    private struct State {
        var tap: ScreenCleaningTap?
        var cancels: [@Sendable () -> Void] = []
        var outcome: ScreenCleaningOutcome?
        var closed = false
        var held = ScreenCleaningHeld()
    }

    /// How long after Cmd+Esc the releases of the pressed keys are still taken away.
    static let drain: TimeInterval = 1

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let system: ScreenCleaningSystem
    private let deadline: TimeInterval
    private let ended: @Sendable (ScreenCleaningOutcome) -> Void

    init(system: ScreenCleaningSystem, deadline: TimeInterval, ended: @escaping @Sendable (ScreenCleaningOutcome) -> Void) {
        self.system = system
        self.deadline = deadline
        self.ended = ended
    }

    /// Call before a tap exists.
    func armHardStop(_ seconds: TimeInterval) {
        keep(system.after(seconds) { self.expire() })
    }

    /// False when the tap is unusable or the session is already over. The tap is then released.
    func attach(_ tap: ScreenCleaningTap) -> Bool {
        let kept = tap.isActive && state.withLock { state in
            guard !state.closed, state.outcome == nil else { return false }
            state.tap = tap
            return true
        }
        if !kept { tap.release() }
        return kept
    }

    var outcome: ScreenCleaningOutcome? { state.withLock { $0.outcome } }

    var isTapActive: Bool { state.withLock { $0.tap }?.isActive ?? false }

    /// Ends and releases at once. The first outcome wins and is returned.
    @discardableResult func end(_ outcome: ScreenCleaningOutcome) -> ScreenCleaningOutcome {
        let first = state.withLock { state in
            let first = state.outcome ?? outcome
            state.outcome = first
            return first
        }
        close()
        return first
    }

    func close() {
        let (tap, cancels) = state.withLock { state in
            let taken = (state.tap, state.cancels)
            state.tap = nil
            state.cancels = []
            state.closed = true
            return taken
        }
        tap?.release()
        cancels.forEach { $0() }
    }

    private func expire() {
        ended(end(.finished))
    }

    private func keep(_ cancel: @escaping @Sendable () -> Void) {
        let late = state.withLock { state in
            if !state.closed { state.cancels.append(cancel) }
            return state.closed
        }
        if late { cancel() }
    }

    /// Runs on the tap thread for every event.
    func swallow(_ input: ScreenCleaningInput) -> Bool {
        let (closed, outcome) = state.withLock { ($0.closed, $0.outcome) }
        if closed { return false }
        let verdict = ScreenCleaningEvents.decide(type: input.type, keyCode: input.keyCode, flags: input.flags)
        if input.type == ScreenCleaningEvents.tapDisabledByTimeout || input.type == ScreenCleaningEvents.tapDisabledByUserInput {
            // macOS has taken the lock away. It is never switched on again.
            ended(end(.leftEarly(.tapDisabled)))
            return false
        }
        if outcome != nil {
            let (taken, done) = state.withLock { state in
                let taken = state.held.drains(input)
                return (taken, state.held.isEmpty)
            }
            if done { close() }
            return taken
        }
        if system.now() >= deadline {
            expire()
            return false
        }
        switch verdict {
        case .pass:
            return false
        case .swallow:
            return state.withLock { !$0.held.releasesEarlierPress(input) }
        case .leave:
            // The Mac is usable from here on. The tap stays only to take the releases of what was pressed.
            let first: Bool = state.withLock { state in
                _ = state.held.releasesEarlierPress(input)
                guard state.outcome == nil else { return false }
                state.outcome = .leftEarly(.user)
                return true
            }
            if first {
                keep(system.after(Self.drain) { self.close() })
                ended(.leftEarly(.user))
            }
            return true
        }
    }
}

/// One per app. Views watch `state` and show the black windows only while it is running. When the
/// session runs unlocked, the view has to call `leave()` for Cmd+Esc itself.
@MainActor final class ScreenCleaning: ObservableObject {
    @Published private(set) var state = ScreenCleaningState.ready
    @Published private(set) var remaining = 0
    /// Why the running or last session had no input lock. Nil when it was locked.
    @Published private(set) var unlockedReason: ScreenCleaningUnlocked?

    private let system: ScreenCleaningSystem
    private let limit: Int
    private var machine = ScreenCleaningMachine()
    private var lock: ScreenCleaningLock?
    private var current = 0
    private var cleanup: [() -> Void] = []
    /// When the countdown first saw secure keyboard entry on, without a break since.
    private var secureSince: TimeInterval?
    /// Browsers turn it on for a moment when a page with a password field loads, even in the background.
    private static let secureLimit: TimeInterval = 2

    /// `limit` can only shorten sessions, for a first trial run.
    init(system: ScreenCleaningSystem, limit: Int = ScreenCleaningDuration.ceiling) {
        self.system = system
        self.limit = max(1, min(limit, ScreenCleaningDuration.ceiling))
    }

    deinit { lock?.close() }

    var canLock: Bool { system.isAccessibilityTrusted }

    func start(_ duration: ScreenCleaningDuration) {
        guard !machine.state.isRunning else { return }
        lock?.close()
        let seconds = min(duration.rawValue, limit)
        let end = system.now() + TimeInterval(seconds)
        let id = machine.session + 1
        let session = ScreenCleaningLock(system: system, deadline: end) { [weak self] outcome in
            Task { @MainActor in self?.apply(id, outcome) }
        }
        lock = session
        current = id
        secureSince = nil
        session.armHardStop(TimeInterval(seconds))
        cleanup = [system.interruptions { [weak self] reason in self?.finish(id, .leftEarly(reason)) },
                   system.keepDisplayAwake()]

        var unlocked: ScreenCleaningUnlocked?
        if !system.isAccessibilityTrusted {
            unlocked = .noAccessibility
        } else if system.isSecureInputOn {
            unlocked = .secureInput
        } else if let tap = system.makeTap({ session.swallow($0) }), session.attach(tap) {
            unlocked = nil
        } else {
            unlocked = .tapFailed
        }
        _ = machine.start(end: end, locked: unlocked == nil)
        unlockedReason = unlocked
        remaining = seconds
        state = machine.state
        cleanup.append(system.everySecond { [weak self] in self?.tick(id) })
        // Something may have ended it while it was being set up.
        if let outcome = session.outcome { apply(id, outcome) }
    }

    func leave() {
        finish(current, .leftEarly(.user))
    }

    /// Back to `ready` after a session.
    func reset() {
        machine.reset()
        state = machine.state
    }

    private func tick(_ id: Int) {
        guard id == machine.session, case .running(let end, let locked) = machine.state else { return }
        let left = end - system.now()
        if left <= 0 { return finish(id, .finished) }
        if locked, let lock {
            if !lock.isTapActive { return finish(id, .leftEarly(.tapDisabled)) }
            if system.isSecureInputOn {
                let since = secureSince ?? system.now()
                secureSince = since
                // The timer may fire a little early, so the third look in a row is enough.
                if system.now() - since >= Self.secureLimit - 0.25 { return finish(id, .leftEarly(.secureInput)) }
            } else {
                secureSince = nil
            }
        }
        remaining = Int(left.rounded(.up))
    }

    private func finish(_ id: Int, _ outcome: ScreenCleaningOutcome) {
        guard id == current, let lock else { return }
        apply(id, lock.end(outcome))
    }

    private func apply(_ id: Int, _ outcome: ScreenCleaningOutcome) {
        guard machine.end(id, outcome) else { return }
        cleanup.forEach { $0() }
        cleanup = []
        remaining = 0
        state = machine.state
    }
}

// Tests are built with HEALTH_TEST, so no test can reach a real event tap.
#if !HEALTH_TEST
import AppKit
import ApplicationServices
import Carbon.HIToolbox

extension ScreenCleaning {
    /// ATLAS_CLEANING_LIMIT=10 in the environment shortens every session to 10 seconds.
    static func live() -> ScreenCleaning {
        let limit = ProcessInfo.processInfo.environment["ATLAS_CLEANING_LIMIT"].flatMap(Int.init)
        return ScreenCleaning(system: LiveScreenCleaningSystem(), limit: limit ?? ScreenCleaningDuration.ceiling)
    }
}

private final class LiveScreenCleaningSystem: ScreenCleaningSystem {
    func now() -> TimeInterval {
        // Darwin's CLOCK_MONOTONIC_RAW includes time asleep, unlike CLOCK_UPTIME_RAW and DispatchTime.
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }

    func after(_ seconds: TimeInterval, _ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let deadline = ScreenCleaningDeadline(after: seconds, action)
        return { deadline.cancel() }
    }

    @MainActor var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }
    @MainActor var isSecureInputOn: Bool { IsSecureEventInputEnabled() }

    @MainActor func makeTap(_ swallow: @escaping @Sendable (ScreenCleaningInput) -> Bool) -> ScreenCleaningTap? {
        LiveScreenCleaningTap(swallow)
    }

    @MainActor func everySecond(_ action: @escaping @MainActor () -> Void) -> () -> Void {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { MainActor.assumeIsolated(action) }
        timer.resume()
        return { timer.cancel() }
    }

    @MainActor func interruptions(_ action: @escaping @MainActor (ScreenCleaningExit) -> Void) -> () -> Void {
        var observers: [(NotificationCenter, NSObjectProtocol)] = []
        func watch(_ center: NotificationCenter, _ name: Notification.Name, _ reason: ScreenCleaningExit,
                   when: @escaping @MainActor () -> Bool = { true }) {
            observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { if when() { action(reason) } }
            }))
        }
        // Hiding the Dock or menu bar also posts the screen notification, so compare the displays themselves.
        func displays() -> [String] {
            NSScreen.screens.map { "\($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] ?? "") \($0.frame)" }
        }
        let before = displays()
        let workspace = NSWorkspace.shared.notificationCenter
        watch(workspace, NSWorkspace.willSleepNotification, .sleep)
        watch(workspace, NSWorkspace.screensDidSleepNotification, .sleep)
        watch(workspace, NSWorkspace.sessionDidResignActiveNotification, .screenLock)
        watch(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"), .screenLock)
        watch(.default, NSApplication.didChangeScreenParametersNotification, .displayChange) { displays() != before }
        watch(.default, NSApplication.willTerminateNotification, .appQuit)
        return { observers.forEach { $0.0.removeObserver($0.1) } }
    }

    @MainActor func keepDisplayAwake() -> () -> Void {
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled],
                                                             reason: "Screen cleaning")
        return { ProcessInfo.processInfo.endActivity(activity) }
    }
}

/// A session tap served by its own thread, so a busy main thread cannot hold up input.
private final class LiveScreenCleaningTap: ScreenCleaningTap, @unchecked Sendable {
    /// What the C callback points at. The tap thread keeps it alive until its run loop has ended,
    /// and callbacks only run inside that loop.
    private final class Context {
        let swallow: @Sendable (ScreenCleaningInput) -> Bool
        init(_ swallow: @escaping @Sendable (ScreenCleaningInput) -> Bool) { self.swallow = swallow }
    }

    private let port: CFMachPort
    private let released = OSAllocatedUnfairLock<(done: Bool, loop: CFRunLoop?)>(uncheckedState: (false, nil))
    private var ceiling: ScreenCleaningDeadline?

    init?(_ swallow: @escaping @Sendable (ScreenCleaningInput) -> Bool) {
        let context = Context(swallow)
        let callback: CGEventTapCallBack = { _, type, event, pointer in
            guard let pointer else { return Unmanaged.passUnretained(event) }
            let context = Unmanaged<Context>.fromOpaque(pointer).takeUnretainedValue()
            var input = ScreenCleaningInput(type: type.rawValue)
            if type == .keyDown || type == .keyUp || type == .flagsChanged {
                input.keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                input.isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            }
            if type != .tapDisabledByTimeout && type != .tapDisabledByUserInput {
                input.flags = event.flags
                input.button = event.getIntegerValueField(.mouseEventButtonNumber)
            }
            return context.swallow(input) ? nil : Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: ScreenCleaningEvents.mask, callback: callback,
                                           userInfo: Unmanaged.passUnretained(context).toOpaque()) else { return nil }
        self.port = port
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return nil
        }
        // A last limit that belongs to the tap itself, whatever its owner does.
        ceiling = ScreenCleaningDeadline(after: TimeInterval(ScreenCleaningDuration.ceiling)) { [weak self] in self?.release() }
        let serving = DispatchSemaphore(value: 0)
        let thread = Thread { [released] in
            withExtendedLifetime(context) {
                let loop = CFRunLoopGetCurrent()
                released.withLockUnchecked { $0.loop = loop }
                CFRunLoopAddSource(loop, source, .commonModes)
                CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { serving.signal() }
                // Ends when `release` stops it, or at once when the port is already invalid.
                CFRunLoopRun()
            }
        }
        thread.name = "screen-cleaning.tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        if serving.wait(timeout: .now() + 1) != .success {
            release()
            return nil
        }
    }

    var isActive: Bool { !released.withLockUnchecked { $0.done } && CGEvent.tapIsEnabled(tap: port) }

    func release() {
        let (first, loop) = released.withLockUnchecked { state in
            defer { state.done = true }
            return (!state.done, state.loop)
        }
        guard first else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
        if let loop {
            CFRunLoopStop(loop)
            CFRunLoopWakeUp(loop)
        }
        ceiling?.cancel()
    }

    deinit { release() }
}
#endif
