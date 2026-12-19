import SwiftUI
import AppKit

public struct StudioTarget: Codable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let file: String
    public let line: Int
    public let text: String?
    public let titleOnly: Bool?
    public init(_ id: String, _ label: String, text: String? = nil, titleOnly: Bool = false, file: String = #fileID, line: Int = #line) {
        self.id = id
        self.label = label
        self.file = file
        self.line = line
        self.text = text
        self.titleOnly = titleOnly
    }
}

struct StudioStyle: Codable, Equatable {
    var copy = ""
    var scale = 1.0
    var x = 0.0
    var y = 0.0
    var inset = 0.0
    var radius = 12.0
    var shade = "None"
    var opacity = 1.0
    static let colors: [String: Color] = ["Mint": .mint, "Sky": .cyan, "Purple": .purple, "Gold": .orange, "Rose": .pink, "White": .white, "Black": .black]
    var color: Color { Self.colors[shade] ?? .clear }
    var valid: Bool {
        (0.65...1.5).contains(scale) && (-60...60).contains(x) && (-60...60).contains(y)
        && (0...24).contains(inset) && (0...40).contains(radius) && (0.3...1).contains(opacity)
        && copy.count <= 240 && (shade == "None" || Self.colors[shade] != nil)
    }
}

struct StudioNote: Codable, Equatable, Identifiable {
    let id: UUID
    let target: StudioTarget
    let screen: String
    let date: Date
    var instruction: Bool
    var message: String
    var resolved = false
}

struct StudioEdit: Codable, Equatable {
    let target: StudioTarget
    let screen: String
    let style: StudioStyle
}

struct StudioDocument: Codable, Equatable {
    var edits = [String: StudioEdit]()
    var notes = [StudioNote]()
}

@MainActor public final class InterfaceStudio: ObservableObject {
    public static let shared = InterfaceStudio()
    @Published public private(set) var enabled = false
    @Published public internal(set) var picking = false
    @Published var drawer = false
    @Published var left = false
    @Published var selection: StudioTarget?
    @Published var screen = ""
    @Published var draft = StudioStyle()
    @Published var message = ""
    @Published var instruction = false
    @Published var editing: UUID?
    @Published var page = 0
    @Published var status = ""
    @Published var preview = true
    @Published private(set) var document = StudioDocument()
    private var undoStack = [StudioDocument]()
    private var redoStack = [StudioDocument]()
    private var readFailed = false
    public let file: URL
    private let appID: String
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    public init(directory: URL? = nil) {
        appID = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(appID).appendingPathComponent("InterfaceStudio")
        file = base.appendingPathComponent("review.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let saved = try JSONDecoder().decode(StudioDocument.self, from: Data(contentsOf: file))
            guard saved.edits.values.allSatisfy({ $0.style.valid }) else { throw CocoaError(.fileReadCorruptFile) }
            document = saved
        } catch {
            readFailed = true
            status = "Review file unreadable. Existing data preserved."
        }
    }

    public func toggle() {
        enabled.toggle()
        picking = enabled
        drawer = false
        if !enabled { resetDraft(); preview = true }
    }
    public func pick() { enabled = true; picking = true; drawer = false }
    func select(_ target: StudioTarget, screen: String) {
        if selection?.id != target.id { message = ""; editing = nil }
        selection = target
        self.screen = screen
        draft = document.edits[target.id]?.style ?? StudioStyle()
        page = 0
        picking = false
        drawer = true
        preview = true
        if !readFailed { status = "" }
    }
    func resetDraft() {
        draft = selection.flatMap { document.edits[$0.id]?.style } ?? StudioStyle()
    }
    func style(_ target: StudioTarget) -> StudioStyle {
        guard preview else { return StudioStyle() }
        if enabled && selection?.id == target.id { return draft }
        return document.edits[target.id]?.style ?? StudioStyle()
    }
    private func persist(_ next: StudioDocument) -> Bool {
        guard !readFailed else { return false }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(next).write(to: file, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { status = "Save failed. " + error.localizedDescription; return false }
    }
    @discardableResult private func commit(_ next: StudioDocument) -> Bool {
        guard next != document, persist(next) else { return false }
        undoStack = Array((undoStack + [document]).suffix(30))
        redoStack.removeAll()
        document = next
        status = "Saved on this Mac"
        return true
    }
    func undo(_ redo: Bool = false) {
        guard let next = redo ? redoStack.last : undoStack.last, persist(next) else { return }
        if redo { redoStack.removeLast(); undoStack.append(document) }
        else { undoStack.removeLast(); redoStack.append(document) }
        document = next
        resetDraft()
        editing = nil
        message = ""
        status = redo ? "Redone" : "Undone"
    }
    func saveStyle() {
        guard let selection, draft.valid else { return }
        var next = document
        next.edits[selection.id] = draft == StudioStyle() ? nil : StudioEdit(target: selection, screen: screen, style: draft)
        if commit(next) { preview = true }
    }
    func clearStyles() {
        var next = document
        next.edits = [:]
        if commit(next) { draft = StudioStyle() }
    }
    func saveNote() {
        guard let selection else { return }
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 4000 else { return }
        var next = document
        if let editing, let index = next.notes.firstIndex(where: { $0.id == editing }) {
            next.notes[index].message = text
            next.notes[index].instruction = instruction
        } else {
            next.notes.insert(StudioNote(id: UUID(), target: selection, screen: screen, date: Date(), instruction: instruction, message: text), at: 0)
        }
        if commit(next) { message = ""; editing = nil; page = 1 }
    }
    func edit(_ note: StudioNote) {
        select(note.target, screen: note.screen)
        message = note.message
        instruction = note.instruction
        editing = note.id
        page = 2
    }
    func update(_ note: StudioNote, remove: Bool = false) {
        var next = document
        guard let index = next.notes.firstIndex(where: { $0.id == note.id }) else { return }
        if remove { next.notes.remove(at: index) } else { next.notes[index].resolved.toggle() }
        if commit(next), editing == note.id { editing = nil; message = "" }
    }
    public var brief: String {
        var lines = ["# UI review for " + appID, "Use stable element IDs. Verify source locations before editing. Comments are context only. Preserve existing behavior and test changes."]
        for note in document.notes.reversed() where !note.resolved {
            lines.append("\n## " + (note.instruction ? "AI instruction" : "Comment") + " • " + note.target.label)
            lines.append("\(note.screen) • \(note.target.id) • \(note.target.file):\(note.target.line)\n" + note.message)
        }
        for item in document.edits.values.sorted(by: { $0.target.id < $1.target.id }) {
            guard let data = try? JSONEncoder().encode(item.style) else { continue }
            lines.append("\n## Local preview • \(item.target.id) • \(item.screen) • \(item.target.file):\(item.target.line)\n" + String(decoding: data, as: UTF8.self))
        }
        return lines.joined(separator: "\n")
    }
    func copyBrief() {
        NSPasteboard.general.clearContents()
        status = NSPasteboard.general.setString(brief, forType: .string) ? "Copied open notes and saved styles" : "Could not copy"
    }
}
