import SwiftUI
import AppKit

enum SettingsPage: String, CaseIterable {
    case general = "General", privacy = "Privacy", account = "Account", updates = "Updates"
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .privacy: "hand.raised"
        case .account: "person.crop.circle"
        case .updates: "arrow.triangle.2.circlepath"
        }
    }
}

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
    var body: some Commands {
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
    @AppStorage("atlasMonitor") private var monitor = false
    @AppStorage("updateCheck") private var automatic = true
    @AppStorage("lastSuccessfulCheck") private var lastCheck = 0.0
    @AppStorage("reduceAtlasMotion") private var reduced = false
    @AppStorage("showScanLocation") private var showLocation = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ForEach(SettingsPage.allCases, id: \.self) { page in
                    Button { preferences.page = page } label: {
                        VStack(spacing: 5) {
                            Image(systemName: page.icon).font(.system(size: 19)).frame(height: 24)
                            Text(page.rawValue).font(.callout.weight(.medium))
                        }.frame(width: 105, height: 57)
                        .background(preferences.page == page ? Color.teal.opacity(0.23) : .clear, in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(preferences.page == page ? .isSelected : [])
                }
            }.padding(.vertical, 14)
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
                        Toggle("Reduce animations", isOn: $reduced)
                        Text("System Reduce Motion and Low Power Mode take priority.").font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Restore Default Preferences") {
                        monitor = false
                        reduced = false
                        showLocation = true
                        automatic = true
                        model.allocated = false
                    }
                case .privacy:
                    Section("Scan privacy") {
                        Toggle("Show current folder while scanning", isOn: $showLocation)
                        Text("File lists stay in memory. Activity stores counts and sizes. Ignored paths are hashed. App update lookups may contact publishers when requested.").fixedSize(horizontal: false, vertical: true)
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
                    Section("Local only") {
                        Label("On this Mac", systemImage: "person.crop.circle.fill").font(.headline)
                        Text("Folder Atlas uses your current macOS account. Preferences belong to this user. No sign-in, subscription or cloud sync is required.").fixedSize(horizontal: false, vertical: true)
                    }
                    Button("Review Privacy Settings") { preferences.page = .privacy }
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
                                }
                            } else { Text(result.message).fixedSize(horizontal: false, vertical: true) }
                            if !Releases.configured, case .newer = result {
                                Button("Show Update Script in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([preferences.source.appendingPathComponent("update.sh")])
                                }
                            }
                        }
                    }
                }
            }.formStyle(.grouped)
        }.frame(width: 530, height: 420).preferredColorScheme(.dark)
    }
}
