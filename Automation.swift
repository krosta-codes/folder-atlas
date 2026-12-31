import InterfaceStudio
import SwiftUI
import UserNotifications
import Charts
import OSLog

@MainActor final class Sentinel: ObservableObject {
    static let shared = Sentinel()
    @Published var note = ""
    @Published var free: Int64?
    @Published var running: Task<Report, Error>?
    private var timer: Timer?
    private weak var model: Model?
    private let prefs = UserDefaults.standard
    func configure(_ owner: Model) {
        model = owner
        Logger(subsystem: "local.folderatlas", category: "schedule").notice("Schedule configured")
        timer?.invalidate()
        timer = nil
        refresh()
        guard prefs.integer(forKey: "interval") > 0 || prefs.integer(forKey: "warnGB") > 0 || prefs.bool(forKey: "freshDaily") else { return }
        let tick = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { _ in
            Task { @MainActor in Sentinel.shared.check() }
        }
        tick.tolerance = 120
        timer = tick
        check()
    }
    func refresh() {
        free = (try? startupDisk.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init)
    }
    private var requesting = false
    private var warningPending = false
    func authorize() {
        guard !requesting else { return }
        requesting = true
        Task {
            do {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                note = allowed ? "Notifications enabled" : "Allow notifications in System Settings."
            } catch { note = error.localizedDescription }
            requesting = false
            check()
        }
    }
    private func notify(_ message: String, warning: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = "Folder Atlas"
        content.body = message
        if warning { warningPending = true }
        Task {
            defer { if warning { warningPending = false } }
            let center = UNUserNotificationCenter.current()
            let permission = await center.notificationSettings().authorizationStatus
            guard permission == .authorized || permission == .provisional else {
                note = "Allow notifications in System Settings to receive alerts."
                return
            }
            do {
                try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
                if warning { prefs.set(Date().timeIntervalSince1970, forKey: "lastWarning") }
            } catch { note = "Alert unavailable. " + error.localizedDescription }
        }
    }
    func check() {
        refresh()
        let now = Date().timeIntervalSince1970
        if !requesting, !warningPending, let free, SchedulePolicy.warn(free: free, threshold: prefs.integer(forKey: "warnGB"), last: prefs.double(forKey: "lastWarning"), now: now) {
            note = free.formatted(.byteCount(style: .file)) + " available on the startup disk."
            notify(note, warning: true)
        }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled, let model, !model.busy, running == nil else { return }
        if prefs.bool(forKey: "freshDaily"), SchedulePolicy.due(hours: 24, last: prefs.double(forKey: "lastFresh"), now: now) {
            DefinitionUpdates.shared.start()
        }
        guard SchedulePolicy.due(hours: prefs.integer(forKey: "interval"), last: prefs.double(forKey: "lastScheduled"), now: now) else { return }
        prefs.set(now, forKey: "lastScheduled")
        let scan = Task.detached(priority: .background) { try measure(startupDisk) }
        running = scan
        Task {
            defer { running = nil }
            do {
                let report = try await scan.value
                guard !scan.isCancelled else { note = "Scheduled scan stopped"; return }
                Records().record(ActivityRecord("Startup disk", report.files, report.total))
                note = "Scheduled scan measured \(report.files.formatted()) files. \(report.unreadable) unreadable entries."
                if prefs.bool(forKey: "scanNotice") { notify(note) }
            } catch { note = error is CancellationError ? "Scheduled scan stopped" : error.localizedDescription }
        }
    }
}

struct AutomationPane: View {
    @ObservedObject var model: Model
    @ObservedObject var reminder: CleaningReminder
    @ObservedObject private var monitor = Sentinel.shared
    @AppStorage("interval") var hours = 0
    @AppStorage("warnGB") var threshold = 0
    @AppStorage("scanNotice") var notice = false
    @AppStorage("atlasMonitor") var menu = true
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label("Storage watch", systemImage: "waveform.path.ecg").font(.title.bold()).foregroundStyle(.mint).studioElement("watch.title", "Storage watch")
                Text(monitor.free.map { $0.formatted(.byteCount(style: .file)) + " available" } ?? "Capacity unavailable").font(.title2)
                Picker("Alert below", selection: $threshold) {
                    Text("Off").tag(0)
                    ForEach([5,10,20,50], id: \.self) { Text("\($0) GB").tag($0) }
                }.pickerStyle(.segmented)
                Text("Checks free space every 15 minutes while Folder Atlas runs. Sends at most one low space alert per day.").foregroundStyle(.secondary)
                Divider()
                Picker("Startup disk scan", selection: $hours) {
                    Text("Off").tag(0)
                    Text("Daily").tag(24)
                    Text("Weekly").tag(168)
                }.pickerStyle(.segmented)
                Text("Turning this on starts a metadata scan when due, including the first time. Results go to Activity if history is enabled. Scans wait during Low Power Mode. No files are moved.").foregroundStyle(.secondary)
                Toggle("Notify when a scheduled scan finishes", isOn: $notice).studioElement("watch.notify", "Notifications")
                Toggle("Keep the monitor in the menu bar", isOn: $menu).studioElement("watch.menu", "Menu bar toggle")
                if let job = monitor.running { HStack { ProgressView().controlSize(.small); Button("Stop scheduled scan") { job.cancel() } } }
                Text(monitor.note).foregroundStyle(.secondary)
                Button("Notification permissions") { monitor.authorize() }.studioElement("watch.permissions", "Permissions")
                Divider()
                CleaningReminderSection(reminder: reminder)
            }.padding(24).atlasPanel()
        }
        .onAppear { monitor.refresh() }
        .onChange(of: threshold) { _, n in if n > 0 { monitor.authorize() }; monitor.configure(model) }
        .onChange(of: hours) { _, n in if n == 0 { monitor.running?.cancel() }; monitor.configure(model) }
        .onChange(of: notice) { _, n in if n { monitor.authorize() } }
    }
}

struct DiskTrend: View {
    let records: [ActivityRecord]
    var body: some View {
        Chart(records.reversed()) { sample in
            LineMark(x: .value("Time", sample.time), y: .value("GB", Double(sample.bytes) / 1e9))
                .foregroundStyle(.mint).symbol(.circle)
        }.chartYScale(domain: .automatic(includesZero: false)).frame(height: 95)
        .accessibilityLabel("Startup disk logical size in gigabytes")
    }
}
