// sources: Packages/InterfaceStudio/Sources/InterfaceStudio/*.swift
import SwiftUI
@main struct StudioCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio-fixture-" + UUID().uuidString)
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: root) }
        let session = InterfaceStudio(directory: root)
        precondition(!session.enabled && !session.picking)
        let target = StudioTarget("smart.title", "Smart Scan", text: "Smart Scan", file: "FolderAtlas/Tools.swift", line: 110)
        let outer = StudioTarget("smart", "Overview")
        let areas = [StudioArea(target: outer, frame: CGRect(x: 0, y: 0, width: 300, height: 100)),
                     StudioArea(target: target, frame: CGRect(x: 60, y: 20, width: 100, height: 40))]
        precondition(StudioArea.hit(areas, at: CGPoint(x: 85, y: 23))?.target == target)
        precondition(StudioArea.hit(areas, at: CGPoint(x: 40, y: 23))?.target == outer)
        precondition(StudioArea.hit(areas, at: CGPoint(x: 400, y: 23)) == nil)
        session.pick()
        session.select(target, screen: "Smart Scan")
        precondition(session.enabled && session.drawer && !session.picking)
        session.draft.copy = "Check my Mac"
        session.draft.scale = 1.1
        session.draft.x = 6
        session.draft.shade = "Mint"
        precondition(session.style(target).copy == "Check my Mac" && session.style(outer) == StudioStyle())
        session.preview = false
        precondition(session.style(target) == StudioStyle())
        session.saveStyle()
        session.undo()
        precondition(session.document.edits.isEmpty)
        session.undo(true)
        precondition(session.draft.scale == 1.1)
        session.draft.x = 5000
        session.saveStyle()
        session.resetDraft()
        precondition(session.draft.x == 6)
        print("PASS nested picking, style preview, validation, undo and redo")

        session.message = "More contrast for the scan title"
        session.saveNote()
        session.message = "Use a bolder title and align it with the scan illustration."
        session.instruction = true
        session.saveNote()
        let reloaded = InterfaceStudio(directory: root)
        precondition(reloaded.document == session.document && reloaded.style(target).scale == 1.1)
        precondition(session.brief.contains("FolderAtlas/Tools.swift:110") && session.brief.contains("AI instruction"))
        let note = session.document.notes[1]
        session.update(note)
        precondition(!session.brief.contains(note.message))
        session.edit(session.document.notes[0])
        session.message = "Make the title clearer"
        session.saveNote()
        precondition(session.document.notes.count == 2 && session.brief.contains("Make the title clearer"))
        session.update(note, remove: true)
        precondition(session.document.notes.count == 1)
        session.undo()
        precondition(session.document.notes.count == 2)
        print("PASS comments, AI instructions, brief scope, persistence, revision, resolution and removal")

        for page in [0,1,2] {
            session.page = page
            if page == 2 { session.message = "Use a bolder title and align it with the scan illustration." }
            let panel = StudioPanel(studio: session, targets: [target, outer], screen: "Smart Scan")
                .frame(width: 328, height: 570).environment(\.colorScheme, .dark)
            let app = NSApplication.shared
            _ = app.setActivationPolicy(.prohibited)
            let host = NSHostingView(rootView: panel)
            host.frame = NSRect(x:0,y:0,width:328,height:570)
            host.appearance = NSAppearance(named: .darkAqua)
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in:host.bounds) else { exit(2) }
            host.cacheDisplay(in:host.bounds,to:bitmap)
            guard let png = bitmap.representation(using:.png,properties:[:]) else { exit(3) }
            try png.write(to: URL(fileURLWithPath: ".build/studio-\(page).png"))
        }
        let native = StudioAppKit(studio: session)
        let button = NSButton(title: "Smart Scan", target: nil, action: nil)
        native.register(button, id: "smart.title", label: "Smart Scan", screen: "Smart Scan", buttonTitle: "Smart Scan")
        precondition(button.title == "Check my Mac")
        let item = NSMenuItem(title: "Scan", action: nil, keyEquivalent: "")
        native.register(item, id: "menu.scan", title: "Scan", screen: "Menu")
        precondition(native.developerMenu().submenu?.items.count == 4)
        session.select(StudioTarget("menu.scan", "Scan", text: "Scan", titleOnly: true), screen: "Menu")
        session.draft.copy = "Inspect"
        session.saveStyle()
        try await Task.sleep(for: .milliseconds(50))
        precondition(item.title == "Inspect")
        session.clearStyles()
        try await Task.sleep(for: .milliseconds(50))
        precondition(item.title == "Scan" && button.title == "Smart Scan")
        print("PASS native AppKit view and menu title editing, developer menu and reset")
        precondition(session.document.edits.isEmpty && session.document.notes.count == 2)
        session.toggle()
        precondition(!session.enabled && !session.picking)
        let broken = Data("invalid".utf8)
        try broken.write(to: session.file)
        let damaged = InterfaceStudio(directory: root)
        damaged.clearStyles()
        damaged.select(target, screen: "Screen")
        damaged.message = "Do not overwrite"
        damaged.saveNote()
        let after = try Data(contentsOf: session.file)
        precondition(after == broken && !damaged.status.isEmpty)
        print("PASS inspector rendering, reset, exit and preservation of damaged review files")
    }
}
