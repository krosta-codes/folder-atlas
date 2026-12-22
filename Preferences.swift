import InterfaceStudio
import SwiftUI
import AppKit

@MainActor final class Preferences: ObservableObject {
    @Published var page = SettingsPage.general
    @Published var result: UpdateResult?
    @Published var checking = false
    @Published var notice: String?
    let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    let source = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projects/apps/FolderAtlas", isDirectory: true)
    private let defaults = UserDefaults.standard

    func check(busy: Bool, manual: Bool) {
        if !manual && (busy || defaults.object(forKey: "updateCheck") as? Bool == false) { return }
        guard !checking else { return }
        if busy { result = .deferred; return }
        if Releases.configured {
            checking = true
            Task {
                let answer = await Releases.check(installed: installed)
                checking = false
                finish(answer, manual: manual)
            }
        } else {
            finish(UpdateResult.check(installed: installed, checkout: source, busy: false), manual: manual)
        }
    }

    private func finish(_ answer: UpdateResult, manual: Bool) {
        result = answer
        guard answer != .deferred && answer != .unavailable else { return }
        defaults.set(Date.now.timeIntervalSince1970, forKey: "lastSuccessfulCheck")
        if case .newer(let version) = answer {
            if defaults.string(forKey: "lastNotified") != version {
                if !manual { notice = version }
                defaults.set(version, forKey: "lastNotified")
            }
        } else { notice = nil }
    }
}

struct AtlasCommands: Commands {
    @Environment(\.openSettings) private var openSettings
    @ObservedObject var preferences: Preferences
    @ObservedObject var model: Model
    @Environment(\.openWindow) private var openWindow
    @AppStorage("atlasMonitor") private var monitor = true
    var body: some Commands {
        CommandGroup(replacing: .appTermination) {
            if monitor {
                Button("Close to Menu Bar") { Presence.closeToMenuBar() }.keyboardShortcut("q")
                Button("Quit Folder Atlas Completely") { NSApp.terminate(nil) }.keyboardShortcut("q", modifiers: [.command, .option])
            } else {
                Button("Quit Folder Atlas") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
        }
        StudioCommands { openWindow(id: "main") }
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                preferences.page = .updates
                preferences.notice = nil
                preferences.check(busy: model.busy, manual: true)
                openSettings()
            }
        }
    }
}

struct AtlasSettings: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var model: Model
    @ObservedObject private var studio = InterfaceStudio.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @AppStorage("atlasMonitor") private var monitor = true
    @StateObject private var login = LoginItem()
    @AppStorage("updateCheck") private var automatic = true
    @AppStorage("lastSuccessfulCheck") private var lastCheck = 0.0
    @AppStorage("reduceAtlasMotion") private var reduced = false
    @AppStorage("showScanLocation") private var showLocation = true

    var body: some View {
        VStack(spacing: 0) {
            SettingsTabs(selection: $preferences.page).studioElement("settings.tabs", "Settings tabs")
            Divider()
            Form {
                switch preferences.page {
                case .general:
                    Section("Storage") {
                        Picker("Show sizes as", selection: $model.allocated) {
                            Text("Logical").tag(false)
                            Text("Allocated").tag(true)
                        }
                        Toggle("Show resource monitor in menu bar", isOn: $monitor)
                        Toggle("Open at login", isOn: Binding(get: { login.enabled }, set: { login.set($0) }))
                            .onAppear { login.refresh() }
                        if login.status == .requiresApproval {
                            Text("Allow Folder Atlas in System Settings, General, Login Items.").font(.caption)
                        } else if let failure = login.failure { Text(failure).font(.caption) }
                        Toggle("Reduce animations", isOn: $reduced)
                        Text("System Reduce Motion and Low Power Mode take priority.").font(.caption).foregroundStyle(.secondary)
                    }
                    Section("Developer mode") {
                        Button(studio.enabled ? "Exit Developer Mode" : "Inspect Interface…") {
                            studio.toggle()
                            if studio.enabled { dismiss(); openWindow(id: "main") }
                        }
                        Text("Option-Command-I to pick elements, preview changes and leave notes for AI.").font(.caption)
                    }
                    Button("Restore Default Preferences") {
                        UserDefaults.standard.set(0, forKey: "interval")
                        UserDefaults.standard.set(0, forKey: "warnGB")
                        UserDefaults.standard.set(false, forKey: "scanNotice")
                        Sentinel.shared.running?.cancel()
                        DefinitionUpdates.shared.daily = false
                        monitor = true
                        reduced = false
                        showLocation = true
                        automatic = true
                        model.allocated = false
                    }
                case .privacy:
                    Section("Scan privacy") {
                        Toggle("Show current folder while scanning", isOn: $showLocation)
                        Text("File lists stay in memory. Activity stores counts, sizes and category preferences learned from cleanup choices. Ignored paths are hashed. App update lookups may contact publishers when requested.").fixedSize(horizontal: false, vertical: true)
                    }
                    Section("Folder access") {
                        Text("macOS controls access. Unreadable entries are skipped and counted.").fixedSize(horizontal: false, vertical: true)
                        Button("Open Privacy & Security…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                case .account:
                    MacAccountSection(name: "Folder Atlas") { preferences.page = .privacy }
                    NativeAccountSection()
                    AppDiagnostics(version: preferences.installed, channel: Releases.configured ? "GitHub Releases" : "Local build")
                case .updates:
                    Section("Folder Atlas") {
                        LabeledContent("Installed", value: preferences.installed)
                        LabeledContent("Channel", value: Releases.configured ? "GitHub Releases" : "Local build")
                        Toggle("Check automatically each day", isOn: $automatic)
                        Text(Releases.configured ? "Checks the configured GitHub release repository. New versions open for review." : "Compares the installed app with VERSION in your local checkout. No release server is connected.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Section {
                        HStack {
                            Button("Check for Updates") {
                                preferences.check(busy: model.busy, manual: true)
                                preferences.notice = nil
                            }
                            Spacer()
                            if lastCheck > 0 {
                                Text(Date(timeIntervalSince1970: lastCheck).formatted(date: .abbreviated, time: .shortened)).help("Last successful check")
                            }
                        }
                        if preferences.checking { ProgressView("Checking releases…") }
                        else if let result = preferences.result {
                            if Releases.configured {
                                switch result {
                                case .unavailable: Text("Unable to verify a release.")
                                case .current: Text("You have the current release.")
                                case .ahead: Text("This build is newer than the latest release.")
                                case .deferred: Text(result.message)
                                case .newer(let version):
                                    if let page = Releases.page(version: version) { Link("Review version " + version, destination: page) }
                                    SignedInstallButton(version: version, busy: { model.busy || Sentinel.shared.running != nil })
                                }
                            } else { Text(result.message).fixedSize(horizontal: false, vertical: true) }
                            if !Releases.configured, case .newer(let version) = result {
                                LocalUpdateButton(source: preferences.source, version: version, busy: { model.busy || Sentinel.shared.running != nil })
                                Button("Show Update Script in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([preferences.source.appendingPathComponent("update.sh")])
                                }
                            }
                        }
                    }
                }
            }.formStyle(.grouped).studioElement("settings." + preferences.page.rawValue, "Settings form")
        }.frame(width: 530, height: 420).preferredColorScheme(.dark)
            .studioRoot("Settings", satellite: true) { dismiss(); openWindow(id: "main") }
    }
}
