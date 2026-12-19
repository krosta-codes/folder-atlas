import AppKit
import SwiftUI
import Combine

/// Retain one bridge per application. Only explicitly registered views participate.
@MainActor public final class StudioAppKit: NSObject {
    private final class Entry {
        let target: StudioTarget
        let screen: String
        weak var view: NSView?
        weak var item: NSMenuItem?
        let apply: @MainActor (StudioStyle) -> Void
        init(_ target: StudioTarget, screen: String, view: NSView?, item: NSMenuItem?,
             apply: @escaping @MainActor (StudioStyle) -> Void) {
            self.target = target
            self.screen = screen
            self.view = view
            self.item = item
            self.apply = apply
        }
    }

    private let studio: InterfaceStudio
    private var entries = [String: Entry]()
    private var observation: AnyCancellable?
    private var monitor: Any?
    private var panel: NSPanel?
    private let highlight = NSView()
    private var swallowedClick = false
    public override convenience init() { self.init(studio: .shared) }
    public init(studio: InterfaceStudio) {
        self.studio = studio
        super.init()
        observation = studio.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// The optional text argument explicitly opts a static button title into editing.
    public func register(_ view: NSView, id: String, label: String, screen: String, buttonTitle: String? = nil,
                         file: String = #fileID, line: Int = #line) {
        let target = StudioTarget(id, label, text: buttonTitle, file: file, line: line)
        let alpha = view.alphaValue
        let previous = view.layer?.affineTransform() ?? .identity
        let color = view.layer?.backgroundColor
        let radius = view.layer?.cornerRadius ?? 0
        var applied = false
        let entry = Entry(target, screen: screen, view: view, item: nil) { [weak view] style in
            guard let view else { return }
            if style == StudioStyle() && !applied { return }
            applied = style != StudioStyle()
            view.wantsLayer = true
            view.alphaValue = alpha * style.opacity
            let inset = min(0.75, 2 * style.inset / max(1, min(view.bounds.width, view.bounds.height)))
            let factor = style.scale * (1 - inset)
            let dy = view.superview?.isFlipped == true ? style.y : -style.y
            let transform = previous.translatedBy(x: style.x, y: dy).scaledBy(x: factor, y: factor)
            view.layer?.setAffineTransform(transform)
            view.layer?.backgroundColor = style.shade == "None" ? color : NSColor(style.color).withAlphaComponent(0.26).cgColor
            view.layer?.cornerRadius = style.shade == "None" ? radius : style.radius
            if let original = buttonTitle, let button = view as? NSButton {
                button.title = style.copy.isEmpty ? original : style.copy
            }
        }
        entries[id] = entry
        entry.apply(studio.style(target))
    }

    /// Native menu items support title changes and notes from the Developer submenu.
    public func register(_ item: NSMenuItem, id: String, title: String, screen: String,
                         file: String = #fileID, line: Int = #line) {
        let target = StudioTarget(id, title, text: title, titleOnly: true, file: file, line: line)
        let entry = Entry(target, screen: screen, view: nil, item: item) { [weak item] style in
            item?.title = style.copy.isEmpty ? title : style.copy
        }
        entries[id] = entry
        entry.apply(studio.style(target))
    }

    public func developerMenu() -> NSMenuItem {
        let root = NSMenuItem(title: "Developer", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Developer")
        root.submenu = menu
        let picker = menu.addItem(withTitle: "Pick UI Element", action: #selector(startPicking), keyEquivalent: "i")
        picker.keyEquivalentModifierMask = [.option, .command]
        picker.target = self
        menu.addItem(.separator())
        for entry in entries.values.sorted(by: { $0.target.label < $1.target.label }) {
            let item = menu.addItem(withTitle: entry.target.label, action: #selector(choose(_:)), keyEquivalent: "")
            item.representedObject = entry.target.id
            item.target = self
        }
        return root
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        select(id)
    }
    public func select(_ id: String) {
        guard let entry = entries[id] else { return }
        if !studio.enabled { studio.toggle() }
        studio.select(entry.target, screen: entry.screen)
        present()
    }
    @objc public func startPicking() {
        studio.pick()
        present()
        refresh()
    }
    private func present() {
        if panel == nil {
            let host = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 336, height: 590),
                               styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: true)
            host.title = "Interface Studio"
            host.isReleasedWhenClosed = false
            host.isFloatingPanel = true
            host.hidesOnDeactivate = false
            host.delegate = self
            host.center()
            panel = host
        }
        panel?.contentView = NSHostingView(rootView: StudioPanel(studio: studio, targets: entries.values.map(\.target), screen: studio.screen, screens: entries.mapValues(\.screen))
            .frame(width: 336, height: 590, alignment: .top))
        panel?.makeKeyAndOrderFront(nil)
    }
    private func refresh() {
        entries = entries.filter { $0.value.item != nil || $0.value.view != nil }
        for entry in entries.values { entry.apply(studio.style(entry.target)) }
        if !studio.enabled { panel?.orderOut(nil) }
        if !studio.picking {
            highlight.removeFromSuperview()
            if !swallowedClick, let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            return
        }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown,.leftMouseUp,.mouseMoved]) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseUp && self.swallowedClick {
                self.swallowedClick = false
                self.refresh()
                return nil
            }
            guard self.studio.picking, let window = event.window, window !== self.panel else { return event }
            self.highlight.removeFromSuperview()
            let match = self.entries.values.filter { entry in
                guard let view = entry.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
                return view.visibleRect.contains(view.convert(event.locationInWindow, from: nil))
            }.min { a, b in
                let l = a.view?.bounds ?? .zero, r = b.view?.bounds ?? .zero
                return l.width * l.height < r.width * r.height
            }
            if event.type == .leftMouseDown {
                self.swallowedClick = true
                if let match { self.select(match.target.id) }
                return nil
            }
            if let view = match?.view, let root = window.contentView {
                self.highlight.frame = root.convert(view.visibleRect, from: view)
                self.highlight.wantsLayer = true
                self.highlight.layer?.borderColor = NSColor.systemMint.cgColor
                self.highlight.layer?.borderWidth = 2
                root.addSubview(self.highlight)
            }
            return event
        }
    }
}

extension StudioAppKit: NSWindowDelegate {
    public func windowWillClose(_ notification: Notification) {
        if studio.enabled { studio.toggle() }
    }
}

public struct StudioCommands: Commands {
    @ObservedObject private var studio = InterfaceStudio.shared
    private let show: () -> Void
    public init(show: @escaping () -> Void = {}) { self.show = show }
    public var body: some Commands {
        CommandMenu("Developer") {
            Button(studio.enabled ? "Exit Developer Mode" : "Enter Developer Mode") {
                studio.toggle()
                if studio.enabled { show() }
            }.keyboardShortcut("i", modifiers: [.command, .option])
            Button("Pick UI Element") { studio.pick(); show() }.keyboardShortcut("p", modifiers: [.command, .option])
        }
    }
}
