import SwiftUI

struct StudioPanel: View {
    @ObservedObject var studio: InterfaceStudio
    let targets: [StudioTarget]
    let screen: String
    var screens: [String: String] = [:]

    private func icon(_ image: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image).frame(width: 23, height: 23).contentShape(Rectangle())
        }.help(help).accessibilityLabel(help).buttonStyle(.plain)
    }

    private var header: some View {
        HStack(spacing: 5) {
            icon("scope", studio.picking ? "Stop picking" : "Pick an element") {
                if studio.picking { studio.picking = false } else { studio.pick() }
            }.foregroundStyle(studio.picking ? .mint : .white)
            Text(studio.picking ? "Pick an element" : "Interface Studio")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
            Spacer(minLength: 0)
            icon("rectangle.lefthalf.inset.filled", "Move panel to other side") { studio.left.toggle() }
            icon(studio.drawer ? "chevron.up" : "sidebar.right", studio.drawer ? "Collapse" : "Open inspector") {
                studio.picking = false
                studio.drawer.toggle()
            }
            icon("xmark", "Exit developer mode") { studio.toggle() }
        }
    }

    private func slider(_ label: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double = 1) -> some View {
        HStack {
            Text(label).frame(width: 64, alignment: .leading)
            Slider(value: binding, in: range, step: step).accessibilityLabel(label)
            Text(binding.wrappedValue.formatted(.number.precision(.fractionLength(0...2))))
                .monospacedDigit().frame(width: 42, alignment: .trailing)
        }.font(.caption)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let target = studio.selection {
                if let original = target.text {
                    Text("Label").font(.caption.bold())
                    TextField(original, text: $studio.draft.copy).textFieldStyle(.roundedBorder)
                    if studio.draft.copy.count > 240 { Text("Use up to 240 characters.").foregroundStyle(.orange) }
                }
                if target.titleOnly != true {
                    slider("Scale", $studio.draft.scale, 0.65...1.5, 0.05)
                    slider("Horizontal", $studio.draft.x, -60...60)
                    slider("Vertical", $studio.draft.y, -60...60)
                    slider("Padding", $studio.draft.inset, 0...24)
                    slider("Opacity", $studio.draft.opacity, 0.3...1, 0.05)
                    Picker("Backdrop", selection: $studio.draft.shade) {
                        ForEach(["None"] + StudioStyle.colors.keys.sorted(), id: \.self) { Text($0).tag($0) }
                    }
                    if studio.draft.shade != "None" { slider("Corners", $studio.draft.radius, 0...40) }
                }
                Toggle("Show local styles", isOn: $studio.preview)
                HStack {
                    Button("Revert") { studio.resetDraft() }
                    Button("Reset") { studio.draft = StudioStyle(); studio.saveStyle() }
                    Spacer()
                    Button("Save style") { studio.saveStyle() }.buttonStyle(.borderedProminent)
                        .disabled(!studio.draft.valid)
                }
                Text("Preview changes live. Saved styles stay on this Mac until reset. Source files stay unchanged.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Use the crosshair to select an element, or choose one from the list above.").foregroundStyle(.secondary)
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if studio.selection != nil {
                Picker("Kind", selection: $studio.instruction) {
                    Text("Comment").tag(false)
                    Text("AI instruction").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                Text(studio.instruction ? "What should the AI change?" : "What needs attention?").font(.caption)
                TextEditor(text: $studio.message).font(.body).scrollContentBackground(.hidden)
                    .padding(6).frame(height: 106).background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 9))
                HStack {
                    Text("\(studio.message.count)/4000").font(.caption)
                    Spacer()
                    if studio.editing != nil { Button("Cancel") { studio.editing = nil; studio.message = ""; studio.page = 1 } }
                    Button(studio.editing != nil ? "Update" : studio.instruction ? "Queue instruction" : "Save comment") {
                        studio.saveNote()
                    }.buttonStyle(.borderedProminent)
                        .disabled(studio.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || studio.message.count > 4000)
                }
                Text("Stored locally. Copy the brief from Review to hand it to an AI. Nothing is sent automatically.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else { Text("Pick an element before writing a note.") }
        }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { studio.copyBrief() } label: { Label("Copy AI brief", systemImage: "doc.on.doc") }
                .buttonStyle(.borderedProminent)
                .disabled(studio.document.notes.allSatisfy(\.resolved) && studio.document.edits.isEmpty)
            Text("Includes unresolved notes, source locations and saved styles. No screenshots.").font(.caption).foregroundStyle(.secondary)
            ForEach(studio.document.notes) { note in
                VStack(alignment: .leading, spacing: 6) {
                    Label(note.instruction ? "AI instruction" : "Comment", systemImage: note.resolved ? "checkmark.circle.fill" : note.instruction ? "sparkles" : "text.bubble")
                        .foregroundStyle(note.resolved ? .secondary : .primary).font(.caption.bold())
                    Text(note.target.label).font(.headline)
                    Text(note.message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Edit") { studio.edit(note) }
                        Button(note.resolved ? "Reopen" : "Resolve") { studio.update(note) }
                        Spacer()
                        icon("trash", "Remove note") { studio.update(note, remove: true) }
                    }
                }.padding(9).background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 10))
            }
            if !studio.document.edits.isEmpty {
                Text("Saved styles").font(.headline)
                ForEach(studio.document.edits.keys.sorted(), id: \.self) { id in
                    if let edit = studio.document.edits[id] {
                        Button(edit.target.label) { studio.select(edit.target, screen: edit.screen) }
                    }
                }
                Button("Reset all styles") { studio.clearStyles() }
            } else if studio.document.notes.isEmpty { Text("No notes or saved styles yet.").foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header
            if studio.drawer {
                Divider()
                Menu {
                    ForEach(Array(targets.enumerated()), id: \.offset) { _, target in
                        Button(target.label) { studio.select(target, screen: screens[target.id] ?? screen) }
                    }
                } label: { Text(studio.selection?.label ?? "Choose an element").lineLimit(1) }
                if let target = studio.selection {
                    Text("\(studio.screen) • \(target.file):\(target.line)\n\(target.id)")
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        .textSelection(.enabled).lineLimit(3)
                }
                Picker("Panel", selection: $studio.page) {
                    Text("Style").tag(0)
                    Text("Note").tag(2)
                    Text("Review (\(studio.document.notes.filter { !$0.resolved }.count))").tag(1)
                }.pickerStyle(.segmented).labelsHidden()
                ScrollView {
                    Group {
                        if studio.page == 0 { controls }
                        else if studio.page == 2 { composer }
                        else { notes }
                    }.padding(3)
                }.frame(maxHeight: 360)
                HStack {
                    icon("arrow.uturn.backward", "Undo") { studio.undo() }.disabled(!studio.canUndo)
                    icon("arrow.uturn.forward", "Redo") { studio.undo(true) }.disabled(!studio.canRedo)
                    Text(studio.status).font(.caption).lineLimit(2)
                    Spacer()
                    Button("Pick") { studio.pick() }
                }
            }
        }.padding(12)
        .background(Color(red: 0.065, green: 0.09, blue: 0.15).opacity(0.98), in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(.mint.opacity(0.45)))
        .shadow(color: .black.opacity(0.32), radius: 14, y: 5)
        .tint(.mint).environment(\.colorScheme, .dark)
    }
}
