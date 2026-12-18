import SwiftUI
import Security
import UniformTypeIdentifiers
import AuthenticationServices
import CryptoKit

enum SignedUpdate {
    enum Failure: Error { case incompatible, signature, destination }
    static func compatible(_ installed: String, _ expected: String, _ actual: String) -> Bool {
        guard let old = AppVersion(installed), let new = AppVersion(expected) else { return false }
        return new > old && expected == actual
    }
    static func requirement(_ id: String, _ team: String) -> SecRequirement? {
        guard id.range(of: #"^[a-zA-Z0-9.-]+$"#, options: .regularExpression) != nil,
              team.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil else { return nil }
        let rule = """
        anchor apple generic and identifier "\(id)" and certificate leaf[subject.OU] = "\(team)" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and notarized
        """
        var req: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &req) == errSecSuccess else { return nil }
        return req
    }

    static func staticCode(_ url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { throw Failure.signature }
        return code
    }

    static func verify(_ app: URL, _ rule: SecRequirement) throws {
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate | (1 << 29))
        guard SecStaticCodeCheckValidity(try staticCode(app), flags, rule) == errSecSuccess else { throw Failure.signature }
    }

    static func swap(_ a: URL, _ b: URL) throws {
        guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else { throw Failure.destination }
    }

    static func stage(_ selected: URL, version: String) throws -> URL {
        let current = Bundle.main
        let live = current.bundleURL
        let fm = FileManager.default
        var info: CFDictionary?
        guard live.pathExtension == "app", selected.pathExtension == "app",
              let id = current.bundleIdentifier, let installed = current.infoDictionary?["CFBundleShortVersionString"] as? String,
              SecCodeCopySigningInformation(try staticCode(live), SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              let rule = requirement(id, team) else { throw Failure.signature }
        try verify(live, rule)
        let parent = live.deletingLastPathComponent()
        guard try selected.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              try live.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              !parent.resolvingSymlinksInPath().path.hasPrefix(selected.resolvingSymlinksInPath().path + "/")
        else { throw Failure.destination }
        try verify(selected, rule)
        let dir = parent.appendingPathComponent("Previous build " + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let staged = dir.appendingPathComponent(live.lastPathComponent)
        do {
            try fm.copyItem(at: selected, to: staged)
            try verify(staged, rule)
            guard let app = Bundle(url: staged), app.bundleIdentifier == id,
                  let actual = app.infoDictionary?["CFBundleShortVersionString"] as? String,
                  compatible(installed, version, actual) else { throw Failure.incompatible }
            return staged
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }
}

struct SignedInstallButton: View {
    let version: String
    let busy: () -> Bool
    @MainActor final class StateModel: ObservableObject {
        static let shared = StateModel()
        @Published var installing = false
        @Published var message = ""
        @Published var selected: URL?
        @Published var confirming = false
    }
    @ObservedObject private var state = StateModel.shared
    var body: some View {
        VStack(alignment: .leading) {
            Button("Choose downloaded app…") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.applicationBundle]
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url {
                    state.selected = url
                    state.confirming = true
                }
            }.disabled(busy() || state.installing)
            .confirmationDialog("Install version \(version) and keep the previous app beside it?", isPresented: $state.confirming) {
                Button("Verify and Install") {
                    guard !state.installing, !busy(), let selected = state.selected else { state.message = "Finish active scans before installing."; return }
                    state.installing = true
                    state.message = "Verifying update…"
                    let target = version
                    Task { @MainActor in
                        defer { state.installing = false }
                        do {
                            let staged = try await Task.detached(priority: .utility) {
                                try SignedUpdate.stage(selected, version: target)
                            }.value
                            guard !busy() else {
                                state.message = "Installation paused because another job started. Verified copy at " + staged.path
                                return
                            }
                            try SignedUpdate.swap(Bundle.main.bundleURL, staged)
                            state.message = "Installed. Quit and reopen the app to use this version."
                        } catch { state.message = "Install declined. Both builds must be notarized by the same developer. Check the version and folder permissions." }
                    }
                }
            }
            if !state.message.isEmpty { Text(state.message).font(.caption) }
        }
    }
}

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

struct SettingsTabs: View {
    @Binding var selection: SettingsPage
    var body: some View {
            HStack(spacing: 8) {
                ForEach(SettingsPage.allCases, id: \.self) { page in
                    Button { selection = page } label: {
                        VStack(spacing: 5) {
                            Image(systemName: page.icon).font(.system(size: 19)).frame(height: 24)
                            Text(page.rawValue).font(.callout.weight(.medium))
                        }.frame(width: 105, height: 57)
                        .background(selection == page ? Color.teal.opacity(0.23) : .clear, in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selection == page ? .isSelected : [])
                }
            }.padding(.vertical, 14)
    }
}

struct MacAccountSection: View {
    let name: String
    let privacy: () -> Void
    var body: some View {
        Section("Local only") {
            Label("On this Mac", systemImage: "person.crop.circle.fill").font(.headline)
            LabeledContent("macOS user", value: NSUserName())
            Text("\(name) stores preferences for this macOS user. No account data or preferences sync to a server.").fixedSize(horizontal: false, vertical: true)
            Button("Review Privacy Settings", action: privacy)
        }
    }
}

struct AppDiagnostics: View {
    let version: String
    let channel: String
    var body: some View {
        Section("Diagnostics") {
            Text("Copy the app version, update channel and macOS version. No account, paths or scan results are included.").font(.caption).foregroundStyle(.secondary)
            Button("Copy Diagnostics") {
                NSPasteboard.general.clearContents()
                let system = ProcessInfo.processInfo.operatingSystemVersionString
                let identifier = Bundle.main.bundleIdentifier ?? "App"
                NSPasteboard.general.setString("\(identifier) \(version)\n\(channel)\nmacOS \(system)", forType: .string)
            }
        }
    }
}
