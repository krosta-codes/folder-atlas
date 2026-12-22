import AppKit

/// Dock icon only while a window is open. The menu bar icon stays until a full quit.
enum Presence {
    static var monitor: Bool { UserDefaults.standard.bool(forKey: "atlasMonitor") }

    static func policy(monitor: Bool, windows: Int) -> NSApplication.ActivationPolicy {
        monitor && windows == 0 ? .accessory : .regular
    }

    /// Only a quit chosen in the Dock is redirected. Logout, scripts, the updater and Quit Completely still end the app.
    static func keepsRunning(monitor: Bool, sender: String?) -> Bool {
        monitor && sender == "com.apple.dock"
    }

    @MainActor static var windows: [NSWindow] {
        NSApp.windows.filter { !($0 is NSPanel) && $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized) }
    }

    @MainActor static func refresh() {
        guard !NSApp.isHidden else { return }
        let wanted = policy(monitor: monitor, windows: windows.count)
        if NSApp.activationPolicy() != wanted { NSApp.setActivationPolicy(wanted) }
    }

    /// performClose keeps a window whose confirmation sheet is still open.
    @MainActor static func closeToMenuBar() {
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        windows.forEach { $0.performClose(nil) }
        DispatchQueue.main.async { refresh() }
    }

    static func quitSender() -> String? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication,
              let pid = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }
}
