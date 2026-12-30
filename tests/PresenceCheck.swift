// sources: Presence.swift
import AppKit

@main struct PresenceCheck {
    static func main() {
        precondition(Presence.policy(monitor: true, windows: 0) == .accessory)
        precondition(Presence.policy(monitor: true, windows: 1) == .regular)
        precondition(Presence.policy(monitor: false, windows: 0) == .regular)
        precondition(Presence.keepsRunning(monitor: true, sender: "com.apple.dock"))
        precondition(!Presence.keepsRunning(monitor: false, sender: "com.apple.dock"))
        for sender in [nil, "com.apple.loginwindow", "com.apple.osascript"] {
            precondition(!Presence.keepsRunning(monitor: true, sender: sender))
        }
        let screen = CGRect(x: 1470, y: 0, width: 1470, height: 923)
        let origin = Presence.docked(CGSize(width: 408, height: 620), in: screen)
        precondition(origin == CGPoint(x: 2532, y: 303))
        let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEOpenApplication,
                                           targetDescriptor: nil, returnID: -1, transactionID: 0)
        precondition(!Presence.openedAtLogin(nil) && !Presence.openedAtLogin(event))
        event.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
        precondition(Presence.openedAtLogin(event))
        print("PASS Dock icon follows windows, Dock quit keeps the menu bar, logout and full quit still exit")
    }
}
