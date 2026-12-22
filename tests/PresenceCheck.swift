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
        print("PASS Dock icon follows windows, Dock quit keeps the menu bar, logout and full quit still exit")
    }
}
