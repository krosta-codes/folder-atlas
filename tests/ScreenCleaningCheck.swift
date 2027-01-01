// sources: ScreenCleaning.swift
import CoreGraphics
import Foundation
import os

#if !HEALTH_TEST
#error("Build this test with -D HEALTH_TEST. Without it the real event tap is compiled in.")
#endif

final class Count: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)
    var value: Int { lock.withLock { $0 } }
    func add() { lock.withLock { $0 += 1 } }
}

final class FakeTap: ScreenCleaningTap {
    let releases = Count()
    let released = DispatchSemaphore(value: 0)
    let swallow: @Sendable (ScreenCleaningInput) -> Bool
    private let enabled: OSAllocatedUnfairLock<Bool>
    init(_ swallow: @escaping @Sendable (ScreenCleaningInput) -> Bool, enabled: Bool) {
        self.swallow = swallow
        self.enabled = OSAllocatedUnfairLock(initialState: enabled)
    }
    var isActive: Bool { enabled.withLock { $0 } && releases.value == 0 }
    func disable() { enabled.withLock { $0 = false } }
    func release() {
        releases.add()
        released.signal()
    }
}

struct FakeTimer: Sendable {
    let seconds: TimeInterval
    let action: @Sendable () -> Void
    let cancels = Count()
}

final class FakeSystem: ScreenCleaningSystem {
    private struct Clock {
        var now: TimeInterval = 1000
        var timers: [FakeTimer] = []
    }
    private let clock = OSAllocatedUnfairLock(initialState: Clock())
    /// When set, deadlines also run on the real deadline type after this many seconds.
    let realDelay: TimeInterval?
    init(realDelay: TimeInterval? = nil) { self.realDelay = realDelay }

    @MainActor var trusted = true
    @MainActor var secure = false
    @MainActor var tapFails = false
    @MainActor var tapStartsEnabled = true
    @MainActor var taps: [FakeTap] = []
    @MainActor var makes = 0
    @MainActor var tick: (@MainActor () -> Void)?
    @MainActor var interrupt: (@MainActor (ScreenCleaningExit) -> Void)?
    @MainActor var awake = (held: 0, released: 0)
    @MainActor var watching = (held: 0, released: 0)
    @MainActor var ticking = (held: 0, released: 0)

    func now() -> TimeInterval { clock.withLock { $0.now } }
    func advance(_ seconds: TimeInterval) { clock.withLock { $0.now += seconds } }
    var timers: [FakeTimer] { clock.withLock { $0.timers } }

    func after(_ seconds: TimeInterval, _ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let timer = FakeTimer(seconds: seconds, action: action)
        clock.withLock { $0.timers.append(timer) }
        let real = realDelay.map { ScreenCleaningDeadline(after: $0, action) }
        return {
            timer.cancels.add()
            real?.cancel()
        }
    }

    @MainActor var isAccessibilityTrusted: Bool { trusted }
    @MainActor var isSecureInputOn: Bool { secure }

    @MainActor func makeTap(_ swallow: @escaping @Sendable (ScreenCleaningInput) -> Bool) -> ScreenCleaningTap? {
        makes += 1
        if tapFails { return nil }
        let tap = FakeTap(swallow, enabled: tapStartsEnabled)
        taps.append(tap)
        return tap
    }

    @MainActor func everySecond(_ action: @escaping @MainActor () -> Void) -> () -> Void {
        tick = action
        ticking.held += 1
        return { self.ticking.released += 1 }
    }

    @MainActor func interruptions(_ action: @escaping @MainActor (ScreenCleaningExit) -> Void) -> () -> Void {
        interrupt = action
        watching.held += 1
        return { self.watching.released += 1 }
    }

    @MainActor func keepDisplayAwake() -> () -> Void {
        awake.held += 1
        return { self.awake.released += 1 }
    }
}

typealias E = ScreenCleaningEvents

func key(_ type: UInt32, _ code: Int64, _ flags: CGEventFlags = [], repeats: Bool = false) -> ScreenCleaningInput {
    ScreenCleaningInput(type: type, keyCode: code, flags: flags, isRepeat: repeats)
}

let commandDown = key(E.flagsChanged, 55, CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x08))
let commandUp = key(E.flagsChanged, 55)
let commandEscape = key(E.keyDown, 53, .maskCommand)

@main struct ScreenCleaningCheck {
    @MainActor static func main() async {
        alarm(15)
        durations()
        machine()
        events()
        held()
        await countdown()
        await reasons()
        await keys()
        await disabled()
        await unlocked()
        await lateAndDouble()
        await blockedMain()
        source()
        print("PASS screen cleaning: states, event table, hard stop, every exit, single release, fake tap only")
    }

    /// Lets work queued for the main actor run.
    static func settle() async { try? await Task.sleep(for: .milliseconds(20)) }

    @MainActor static func started(_ system: FakeSystem, _ duration: ScreenCleaningDuration = .oneMinute,
                                   limit: Int = 120) -> ScreenCleaning {
        let model = ScreenCleaning(system: system, limit: limit)
        model.start(duration)
        return model
    }

    /// Every resource taken for the sessions so far has been given back exactly once.
    @MainActor static func clean(_ system: FakeSystem, _ label: String) {
        precondition(system.taps.allSatisfy { $0.releases.value == 1 }, "\(label): tap releases \(system.taps.map(\.releases.value))")
        precondition(system.awake.held == system.awake.released, "\(label): display assertion")
        precondition(system.watching.held == system.watching.released, "\(label): observers")
        precondition(system.ticking.held == system.ticking.released, "\(label): countdown timer")
        precondition(system.timers.allSatisfy { $0.cancels.value == 1 }, "\(label): deadlines")
    }

    static func durations() {
        precondition(ScreenCleaningDuration.allCases.map(\.rawValue) == [30, 60, 120])
        for (asked, got) in [(-1, 30), (0, 30), (29, 30), (30, 30), (59, 30), (60, 60), (119, 60), (120, 120), (121, 120), (Int.max, 120)] {
            precondition(ScreenCleaningDuration(seconds: asked).rawValue == got, "duration \(asked)")
        }
    }

    static func machine() {
        var machine = ScreenCleaningMachine()
        precondition(machine.state == .ready && !machine.end(0, .finished) && machine.state == .ready)
        let first = machine.start(end: 30, locked: true)!
        precondition(machine.state == .running(end: 30, locked: true))
        precondition(machine.start(end: 90, locked: false) == nil && machine.state == .running(end: 30, locked: true), "double start")
        machine.reset()
        precondition(machine.state.isRunning, "reset ended a session")
        precondition(machine.end(first, .finished) && machine.state == .finished)
        precondition(!machine.end(first, .leftEarly(.user)) && machine.state == .finished, "double end")
        let second = machine.start(end: 60, locked: false)!
        precondition(!machine.end(first, .finished) && machine.state == .running(end: 60, locked: false), "old session ended a new one")
        precondition(machine.end(second, .leftEarly(.sleep)) && machine.state == .leftEarly(.sleep))
        machine.reset()
        precondition(machine.state == .ready)
    }

    static func events() {
        for type in E.types {
            precondition(E.mask & (1 << UInt64(type)) != 0)
            for flags: CGEventFlags in [[], .maskShift, .maskControl] {
                precondition(E.decide(type: type, keyCode: 0, flags: flags) == .swallow, "type \(type) not swallowed")
            }
        }
        for required: UInt32 in [1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 14, 22, 25, 26, 27, 29, 30, 31] {
            precondition(E.types.contains(required), "type \(required) missing from the mask")
        }
        for extra: CGEventFlags in [[], .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn, .maskAlphaShift,
                                    [.maskShift, .maskAlternate, .maskControl]] {
            precondition(E.decide(type: E.keyDown, keyCode: 53, flags: extra.union(.maskCommand)) == .leave, "Cmd+Esc must leave")
        }
        precondition(E.decide(type: E.keyDown, keyCode: 53, flags: []) == .swallow, "Esc alone")
        precondition(E.decide(type: E.keyDown, keyCode: 53, flags: [.maskShift, .maskControl]) == .swallow)
        precondition(E.decide(type: E.keyUp, keyCode: 53, flags: .maskCommand) == .swallow)
        precondition(E.decide(type: E.keyDown, keyCode: 12, flags: .maskCommand) == .swallow, "Cmd+Q")
        precondition(E.decide(type: E.flagsChanged, keyCode: 55, flags: .maskCommand) == .swallow, "Cmd alone")
        precondition(E.decide(type: E.systemDefined, keyCode: 0, flags: []) == .swallow, "media keys")
        precondition(E.decide(type: 15, keyCode: 0, flags: []) == .pass, "outside the mask")
        for type in [E.tapDisabledByTimeout, E.tapDisabledByUserInput] {
            precondition(E.decide(type: type, keyCode: 0, flags: []) == .leave)
        }
    }

    static func held() {
        var held = ScreenCleaningHeld()
        precondition(held.releasesEarlierPress(key(E.keyUp, 13)), "key held since before the lock")
        precondition(held.releasesEarlierPress(commandUp), "modifier held since before the lock")
        precondition(!held.releasesEarlierPress(key(E.keyDown, 13, repeats: true)) && held.isEmpty, "repeat is not a press")
        precondition(!held.releasesEarlierPress(key(E.keyDown, 100)) && !held.releasesEarlierPress(key(E.keyUp, 100)))
        precondition(!held.releasesEarlierPress(commandDown) && !held.releasesEarlierPress(commandUp) && held.isEmpty)
        precondition(!held.releasesEarlierPress(ScreenCleaningInput(type: E.leftDown)))
        precondition(!held.releasesEarlierPress(ScreenCleaningInput(type: E.leftUp)))
        precondition(held.releasesEarlierPress(ScreenCleaningInput(type: E.rightUp, button: 1)))
        // Releasing the left key while the right one is held is still a release.
        let rightOnly = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
        precondition(ScreenCleaningHeld.isModifierDown(55, rightOnly) == false)
        precondition(ScreenCleaningHeld.isModifierDown(54, rightOnly) == true)
        precondition(ScreenCleaningHeld.isModifierDown(55, .maskCommand) == true, "no side bits")
        precondition(ScreenCleaningHeld.isModifierDown(57, .maskAlphaShift) == nil)
    }

    @MainActor static func countdown() async {
        for duration in ScreenCleaningDuration.allCases {
            let system = FakeSystem()
            let model = started(system, duration)
            let seconds = TimeInterval(duration.rawValue)
            precondition(model.state == .running(end: 1000 + seconds, locked: true) && model.unlockedReason == nil)
            precondition(model.remaining == duration.rawValue && system.taps.count == 1)
            precondition(system.timers.map(\.seconds) == [seconds] && seconds <= 120, "hard stop length")
            system.advance(10.5)
            system.tick!()
            precondition(model.remaining == duration.rawValue - 10)
            system.advance(seconds)
            system.tick!()
            precondition(model.state == .finished && model.remaining == 0)
            clean(system, "countdown")
        }
        for (limit, seconds) in [(10, 10.0), (500, 120.0), (-4, 1.0)] {
            let system = FakeSystem()
            let model = started(system, .twoMinutes, limit: limit)
            precondition(system.timers[0].seconds == seconds && model.remaining == Int(seconds), "limit \(limit)")
            model.leave()
        }

        // The hard stop alone, without any tick.
        let system = FakeSystem()
        let model = started(system)
        system.timers[0].action()
        precondition(system.taps[0].releases.value == 1, "hard stop released in the call itself")
        system.timers[0].action()
        await settle()
        precondition(model.state == .finished)
        clean(system, "hard stop")

        // An event after the deadline releases even if no timer ever fires, and is not eaten.
        let other = FakeSystem()
        let late = started(other, .halfMinute)
        other.advance(30)
        precondition(!other.taps[0].swallow(key(E.keyDown, 0)), "event after the deadline swallowed")
        precondition(other.taps[0].releases.value == 1)
        await settle()
        precondition(late.state == .finished)
        clean(other, "deadline event")

        let dropped = FakeSystem()
        var model2: ScreenCleaning? = started(dropped)
        precondition(model2 != nil)
        model2 = nil
        precondition(dropped.taps[0].releases.value == 1, "a dropped model kept the lock")
    }

    @MainActor static func reasons() async {
        for reason: ScreenCleaningExit in [.sleep, .screenLock, .displayChange, .appQuit, .tapDisabled, .secureInput] {
            let system = FakeSystem()
            let model = started(system)
            system.interrupt!(reason)
            precondition(model.state == .leftEarly(reason) && model.remaining == 0, "\(reason)")
            system.interrupt!(.sleep)
            model.leave()
            system.tick!()
            system.timers[0].action()
            await settle()
            precondition(model.state == .leftEarly(reason), "a second end changed the first")
            precondition(!system.taps[0].swallow(key(E.keyDown, 0)), "swallowed after the end")
            clean(system, "\(reason)")
            model.reset()
            precondition(model.state == .ready)
        }
        let system = FakeSystem()
        let model = started(system)
        model.leave()
        model.leave()
        precondition(model.state == .leftEarly(.user))
        clean(system, "leave")
    }

    @MainActor static func keys() async {
        let system = FakeSystem()
        let model = started(system)
        let send = system.taps[0].swallow
        precondition(!send(key(E.keyUp, 13)), "release of a key held before the lock must pass")
        precondition(send(key(E.keyDown, 0)) && send(key(E.keyUp, 0)))
        precondition(send(key(E.keyDown, 53)) && send(key(E.keyUp, 53)), "Esc alone")
        precondition(send(ScreenCleaningInput(type: E.systemDefined)) && send(ScreenCleaningInput(type: 22)))
        precondition(model.state.isRunning)

        precondition(send(commandDown) && send(commandEscape), "Cmd+Esc reached the app")
        await settle()
        precondition(model.state == .leftEarly(.user), "Cmd+Esc did not leave")
        // Releases of what was pressed are taken, everything new passes.
        precondition(system.taps[0].releases.value == 0)
        precondition(!send(ScreenCleaningInput(type: E.leftDown)) && !send(key(E.keyDown, 1)) && !send(key(E.keyUp, 1)))
        precondition(send(key(E.keyDown, 53, .maskCommand, repeats: true)), "Esc repeat")
        precondition(send(key(E.keyUp, 53, .maskCommand)), "Esc key-up reached the app")
        precondition(send(commandUp), "Cmd release reached the app")
        precondition(system.taps[0].releases.value == 1, "tap not released after the last key-up")
        precondition(!send(key(E.keyUp, 53)) && !send(key(E.keyDown, 0)))
        clean(system, "Cmd+Esc")

        // A key-up that never comes: the drain limit releases.
        let stuck = FakeSystem()
        let other = started(stuck)
        precondition(stuck.taps[0].swallow(commandEscape))
        precondition(stuck.timers.count == 2 && stuck.timers[1].seconds <= 1, "no drain limit")
        precondition(!stuck.taps[0].swallow(key(E.keyDown, 4)))
        stuck.timers[1].action()
        await settle()
        precondition(other.state == .leftEarly(.user))
        clean(stuck, "drain limit")

        // Starting again while draining releases the old tap first.
        let again = FakeSystem()
        let third = started(again)
        _ = again.taps[0].swallow(commandEscape)
        await settle()
        third.start(.halfMinute)
        precondition(again.taps.count == 2 && again.taps[0].releases.value == 1 && third.state.isRunning)
        third.leave()
        clean(again, "restart")
    }

    @MainActor static func disabled() async {
        for type in [E.tapDisabledByTimeout, E.tapDisabledByUserInput] {
            let system = FakeSystem()
            let model = started(system)
            precondition(!system.taps[0].swallow(ScreenCleaningInput(type: type)))
            precondition(system.taps[0].releases.value == 1, "disabled tap not released")
            await settle()
            precondition(model.state == .leftEarly(.tapDisabled), "disabled tap: \(model.state)")
            precondition(system.makes == 1 && system.taps.count == 1, "the lock was installed again")
            clean(system, "disabled")
        }
        // Disabled without a callback: the countdown notices.
        let system = FakeSystem()
        let model = started(system)
        system.taps[0].disable()
        system.tick!()
        precondition(model.state == .leftEarly(.tapDisabled) && system.makes == 1)
        clean(system, "silently disabled")

        let secure = FakeSystem()
        let other = started(secure)
        func look(_ on: Bool, _ seconds: TimeInterval = 1) {
            secure.secure = on
            secure.advance(seconds)
            secure.tick!()
        }
        // A short one is ridden out, with the lock still in place, and a break starts the count again.
        for on in [true, true, false, true, true, false] {
            look(on)
            precondition(other.state.isRunning && secure.taps[0].releases.value == 0, "a short secure input ended the session")
            precondition(secure.taps[0].swallow(ScreenCleaningInput(type: E.leftDown)), "clicks passed during secure input")
            _ = secure.taps[0].swallow(ScreenCleaningInput(type: E.leftUp))
        }
        precondition(other.remaining == 54, "countdown stood still: \(other.remaining)")
        look(true)
        look(true)
        look(true, 0.9)
        precondition(other.state == .leftEarly(.secureInput), "lasting secure input: \(other.state)")
        clean(secure, "secure input during a session")
        // The count does not carry over into the next session.
        secure.secure = false
        other.start(.halfMinute)
        look(true)
        precondition(other.state.isRunning, "old secure input counted in a new session")
        // A lost tap still ends at once, and the full time still ends as finished.
        secure.taps[1].disable()
        secure.tick!()
        precondition(other.state == .leftEarly(.tapDisabled))
        let last = FakeSystem()
        let full = started(last, .halfMinute)
        last.advance(29.5)
        last.secure = true
        last.tick!()
        last.advance(0.5)
        last.tick!()
        precondition(full.state == .finished, "secure input at the very end: \(full.state)")
        clean(last, "secure input at the end")
    }

    @MainActor static func unlocked() async {
        let cases: [(ScreenCleaningUnlocked, @MainActor (FakeSystem) -> Void, Int)] = [
            (.noAccessibility, { $0.trusted = false }, 0), (.secureInput, { $0.secure = true }, 0),
            (.tapFailed, { $0.tapFails = true }, 1), (.tapFailed, { $0.tapStartsEnabled = false }, 1),
        ]
        for (reason, prepare, makes) in cases {
            let system = FakeSystem()
            prepare(system)
            let model = started(system)
            precondition(model.state == .running(end: 1060, locked: false), "claimed a lock: \(reason)")
            precondition(model.unlockedReason == reason && system.makes == makes)
            system.tick!()
            precondition(model.state.isRunning)
            model.leave()
            precondition(model.state == .leftEarly(.user))
            clean(system, "unlocked \(reason)")
        }
    }

    @MainActor static func lateAndDouble() async {
        let system = FakeSystem()
        let model = started(system, .halfMinute)
        model.start(.twoMinutes)
        precondition(model.remaining == 30 && system.taps.count == 1 && system.awake.held == 1, "double start")
        let oldInterrupt = system.interrupt!, oldTick = system.tick!, oldStop = system.timers[0].action
        let oldSend = system.taps[0].swallow
        model.leave()
        system.advance(5)
        model.start(.twoMinutes)
        let running = model.state
        // Everything the first session still has in flight.
        oldStop()
        oldInterrupt(.sleep)
        system.advance(40)
        oldTick()
        precondition(!oldSend(commandEscape) && !oldSend(ScreenCleaningInput(type: E.tapDisabledByTimeout)))
        await settle()
        precondition(model.state == running && system.taps[1].releases.value == 0, "old session touched the new one")
        precondition(model.remaining == 120)
        model.leave()
        clean(system, "late callbacks")

        // A key exit still on its way to the main actor must not end the next session.
        let queued = FakeSystem()
        let other = started(queued)
        _ = queued.taps[0].swallow(commandEscape)
        other.leave()
        other.start(.oneMinute)
        await settle()
        precondition(other.state.isRunning, "queued exit ended the next session")
        other.leave()
        clean(queued, "queued exit")
    }

    static func waits(for signal: DispatchSemaphore) -> Bool { signal.wait(timeout: .now() + 2) == .success }

    /// The real deadline type with a fake tap, while the main actor does nothing but wait.
    @MainActor static func blockedMain() async {
        let system = FakeSystem(realDelay: 0.05)
        let model = started(system)
        let released = waits(for: system.taps[0].released)
        precondition(released, "no release while the main thread was blocked")
        precondition(model.state.isRunning, "the main actor was not blocked")
        await settle()
        precondition(model.state == .finished)
        clean(system, "blocked main")
    }

    /// The live code is not compiled here, so look at it: it may switch a tap off, never on.
    static func source() {
        let text = try! String(contentsOfFile: "ScreenCleaning.swift", encoding: .utf8)
        let calls = text.components(separatedBy: "CGEvent.tapEnable(").dropFirst()
        precondition(!calls.isEmpty && calls.allSatisfy { $0.hasPrefix("tap: port, enable: false)") },
                     "the live code switches a tap on")
        precondition(text.components(separatedBy: "CGEvent.tapCreate(").count == 2, "one place creates the tap")
    }
}
