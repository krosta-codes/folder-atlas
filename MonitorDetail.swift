import InterfaceStudio
import SwiftUI

enum MonitorTopic: String, CaseIterable, Sendable {
    case disk, battery, memory, cpu, network

    var title: String { self == .cpu ? "CPU" : rawValue.capitalized }
    /// The value the top list is ordered by. Nil for topics without one.
    var metric: AppMetric? {
        switch self {
        case .memory: .memory
        case .cpu: .cpu
        case .battery: .energy
        case .disk, .network: nil
        }
    }
}

struct DetailApp: Identifiable {
    let id: String
    let name: String
    var icon: NSImage?
    let value: String
    /// Nil means no Quit button.
    var target: QuitTarget?
}

/// Asking to quit takes two steps. Only `confirm` hands out a target.
struct QuitFlow {
    private(set) var pending: DetailApp?
    private(set) var note: QuitNote?

    var busy: Bool { note?.result == nil && note != nil }

    mutating func request(_ app: DetailApp) {
        guard app.target != nil, !busy else { return }
        pending = app
        note = nil
    }
    mutating func cancel() { pending = nil }
    mutating func confirm() -> (name: String, target: QuitTarget)? {
        guard let app = pending, let target = app.target else { return nil }
        pending = nil
        note = QuitNote(name: app.name, result: nil)
        return (app.name, target)
    }
    mutating func finish(_ name: String, _ result: QuitResult) { note = QuitNote(name: name, result: result) }
}

struct QuitNote: Equatable {
    let name: String
    /// Nil while waiting for the app.
    let result: QuitResult?

    var sentence: String {
        switch result {
        case nil: "Asking \(name) to quit…"
        case .askedToQuit: "\(name) has quit."
        case .stillRunning: "\(name) is still running. It may be waiting for you to save or confirm something."
        case .notPossible: "\(name) could not be asked to quit."
        }
    }
}

/// Everything the detail view shows.
struct MonitorDetailData {
    var topic: MonitorTopic
    /// Until the first reading ends, a missing value reads "Reading…".
    var loading = false

    var disk: DiskReading?
    var categories: [FolderCategory]?

    var hasNoBattery = false
    var battery: BatteryReading?

    var memory: MemorySplit?
    var installedMemory: Int64?
    var pressure: MemoryPressure?
    var swap: SwapReading?

    var cpuPercent: Double?
    var load: LoadReading?
    var uptime: Double?

    /// Rows for these two are left out while there is nothing to show.
    var temperature: TemperatureReading?
    var devices: DeviceBatteryReading?

    var network: NetworkReading?
    var incoming: String?
    var outgoing: String?
    var speed = SpeedTest.Phase.idle

    /// Nil when the list could not be measured, or not yet.
    var apps: [DetailApp]?
    var someDenied = false
    var quit = QuitFlow()

    /// Whole percents that add up to 100. Free rounds down, so a disk never looks emptier than it is.
    static func diskShares(_ freePercent: Double?) -> (used: Int, free: Int)? {
        freePercent.map { let free = Int($0.rounded(.down)); return (100 - free, free) }
    }

    /// An interface that is only called what the connection is called says nothing new.
    var showsInterface: Bool { network.map { $0.name != $0.kind.rawValue } ?? true }

    var missing: String { loading ? "Reading…" : "Not available" }
    /// The only way a value that may be absent gets on screen.
    func text(_ value: String?) -> String { value ?? missing }

    /// Takes over what the menu already samples; its placeholder words are not values.
    mutating func apply(_ live: MonitorSnapshot) {
        func value(_ text: String) -> String? { text == "Sampling…" || text == "Unavailable" ? nil : text }
        cpuPercent = value(live.cpu).flatMap { Double($0.replacingOccurrences(of: "%", with: "")) }
        incoming = value(live.incoming)
        outgoing = value(live.outgoing)
        hasNoBattery = live.battery == "No battery" && battery == nil
    }

    static func degrees(_ value: Double?) -> String? { value.map { String(format: "%.0f °C", $0) } }

    static func levels(_ device: DeviceBattery) -> String {
        device.levels.map { ($0.part == .single ? "" : $0.part.label + " ") + "\($0.percent)%" }.joined(separator: " · ")
    }

    static func duration(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60), hours = minutes / 60, days = hours / 24
        if days > 0 { return "\(days) d \(hours % 24) h" }
        if hours > 0 { return "\(hours) h \(minutes % 60) min" }
        return "\(minutes) min"
    }

    static func appValue(_ app: AppUsage, _ metric: AppMetric) -> String? {
        switch metric {
        case .memory: Int64(clamping: app.memory).formatted(.byteCount(style: .memory))
        case .cpu: app.cpuPercent.map { String(format: "%.0f%%", $0) }
        case .energy: app.watts.map { $0 < 0.1 ? "< 0.1 W" : String(format: "%.1f W", $0) }
        }
    }
}

struct MonitorDetailActions {
    var back: () -> Void = {}
    var refresh: () -> Void = {}
    var reviewStorage: () -> Void = {}
    var requestQuit: (DetailApp) -> Void = { _ in }
    var confirmQuit: () -> Void = {}
    var cancelQuit: () -> Void = {}
    var startSpeedTest: () -> Void = {}
    var stopSpeedTest: () -> Void = {}
}

/// Where the values come from, so tests never read the Mac or quit an app.
struct MonitorDetailSources {
    var disk: () async -> DiskReading?
    var battery: () async -> BatteryReading?
    var memory: () -> MemorySplit?
    var installedMemory: () -> Int64?
    var pressure: () -> MemoryPressure?
    var swap: () -> SwapReading?
    var load: () -> LoadReading?
    var uptime: () -> Double?
    var temperature: () async -> TemperatureReading?
    var devices: () async -> DeviceBatteryReading?
    var network: () -> NetworkReading?
    var apps: () async throws -> TopAppsReading
    var target: @MainActor (AppUsage) -> QuitTarget?
    var icon: @MainActor (AppUsage) -> NSImage?
    var quit: @MainActor (QuitTarget) async -> QuitResult

    static var system: MonitorDetailSources {
        MonitorDetailSources(
            disk: { await DiskReading.read() }, battery: { await BatteryReading.read() },
            memory: { MemorySplit.read() },
            installedMemory: { Int64(ProcessInfo.processInfo.physicalMemory) },
            pressure: { MemoryPressure.read() }, swap: { SwapReading.read() }, load: { LoadReading.read() },
            uptime: { Uptime.read() },
            temperature: { await TemperatureReading.read() }, devices: { await DeviceBattery.readWithStatus() },
            network: { NetworkReading.read() },
            apps: { try await TopApps.measure() },
            target: { AppQuit.target(for: $0) }, icon: { $0.icon },
            quit: { await AppQuit.quit($0) })
    }
}

/// Reads once when the panel opens and again on Refresh. Nothing repeats.
@MainActor final class MonitorDetailModel: ObservableObject {
    @Published private(set) var data: MonitorDetailData
    let speed: SpeedTest
    private let sources: MonitorDetailSources
    private var work: Task<Void, Never>?
    private var generation = 0

    init(topic: MonitorTopic, folders: FolderIndex? = nil, sources: MonitorDetailSources = .system,
         speed: SpeedTest? = nil) {
        var first = MonitorDetailData(topic: topic, loading: true)
        if topic == .disk { first.categories = FolderCategory.group(folders) }
        data = first
        self.sources = sources
        self.speed = speed ?? SpeedTest()
    }

    func load(noBattery: Bool = false) async {
        generation += 1
        let number = generation
        var next = data
        switch data.topic {
        case .disk:
            next.disk = await sources.disk()
            next.temperature = await sources.temperature()
        case .battery:
            next.battery = await sources.battery()
            next.temperature = await sources.temperature()
        case .memory:
            next.memory = sources.memory()
            next.installedMemory = sources.installedMemory()
            next.pressure = sources.pressure()
            next.swap = sources.swap()
        case .cpu:
            next.load = sources.load()
            next.uptime = sources.uptime()
            next.temperature = await sources.temperature()
        case .network:
            next.network = sources.network()
        }
        guard number == generation, !Task.isCancelled else { return }
        next.loading = false
        next.quit = data.quit
        // The values above are shown at once; the app list needs a second sample.
        let metric = data.topic.metric
        let wantsApps = metric != nil && !(data.topic == .battery && next.battery == nil && noBattery)
        next.loading = wantsApps && next.apps == nil
        data = next
        if wantsApps, let metric { await loadApps(metric, number) }
        guard data.topic == .battery, number == generation, !Task.isCancelled else { return }
        // Slow, so it comes last and never holds up the rest.
        let devices = await sources.devices()
        guard number == generation, !Task.isCancelled else { return }
        data.devices = devices
    }

    private func loadApps(_ metric: AppMetric, _ number: Int) async {
        let reading = try? await sources.apps()
        guard number == generation, !Task.isCancelled else { return }
        data.loading = false
        data.someDenied = reading?.someDenied ?? false
        let rows = TopApps.top(reading?.apps ?? [], by: metric).compactMap { app in
            MonitorDetailData.appValue(app, metric).map {
                DetailApp(id: app.id, name: app.name, icon: sources.icon(app), value: $0, target: sources.target(app))
            }
        }
        data.apps = rows.isEmpty ? nil : rows
    }

    func refresh(noBattery: Bool = false) {
        work?.cancel()
        work = Task { [weak self] in await self?.load(noBattery: noBattery) }
    }

    func requestQuit(_ app: DetailApp) { data.quit.request(app) }
    func cancelQuit() { data.quit.cancel() }

    @discardableResult func confirmQuit() -> Task<Void, Never>? {
        guard let request = data.quit.confirm() else { return nil }
        return Task { [weak self, sources] in
            let result = await sources.quit(request.target)
            guard let self else { return }
            data.quit.finish(request.name, result)
            if result == .askedToQuit { data.apps?.removeAll { $0.target == request.target } }
        }
    }

    /// Ends measuring and a running speed test.
    func leave() {
        generation += 1
        work?.cancel()
        speed.stop()
        data.quit.cancel()
    }
}

/// The detail panel as the menu uses it. The menu owns the model, so it can stop it when the panel closes.
struct MonitorDetail: View {
    let live: MonitorSnapshot
    let maxHeight: CGFloat
    let back: () -> Void
    let reviewStorage: () -> Void
    @ObservedObject private var model: MonitorDetailModel
    @ObservedObject private var speed: SpeedTest

    /// Give the view an `id` per model, so another panel starts scrolled to the top.
    init(model: MonitorDetailModel, live: MonitorSnapshot, maxHeight: CGFloat = 720,
         back: @escaping () -> Void, reviewStorage: @escaping () -> Void) {
        self.live = live
        self.maxHeight = maxHeight
        self.back = back
        self.reviewStorage = reviewStorage
        self.model = model
        speed = model.speed
    }

    /// Room under the menu bar, never more than the panel needs on a large screen.
    static func height(visible: CGFloat?) -> CGFloat { min(720, (visible ?? 736) - 16) }

    private var data: MonitorDetailData {
        var data = model.data
        data.apply(live)
        data.speed = speed.phase
        return data
    }

    var body: some View {
        let noBattery = live.battery == "No battery"
        MonitorDetailView(data: data, maxHeight: maxHeight, actions: MonitorDetailActions(
            back: { model.leave(); back() },
            refresh: { model.refresh(noBattery: noBattery) },
            reviewStorage: reviewStorage,
            requestQuit: model.requestQuit,
            confirmQuit: { model.confirmQuit() },
            cancelQuit: model.cancelQuit,
            startSpeedTest: { model.speed.start() },
            stopSpeedTest: { model.speed.stop() }))
            .onDisappear { model.leave() }
    }
}

/// Lets content take its own height up to a limit, then the scroll view inside scrolls.
private struct FitHeight: Layout {
    let limit: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, limit))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

struct MonitorDetailView: View {
    let data: MonitorDetailData
    var maxHeight: CGFloat = 720
    /// Off only for offscreen images, which cannot draw what a scroll view holds.
    var scrolls = true
    var actions = MonitorDetailActions()

    private let aqua = Color(red: 0.30, green: 0.94, blue: 0.85)
    private let orange = Color(red: 1, green: 0.73, blue: 0.45)
    private let ink = Color(red: 0.02, green: 0.15, blue: 0.18)
    private let quiet = Color.white.opacity(0.72)

    var body: some View {
        VStack(spacing: 10) {
            header
            if scrolls {
                // Header, spacing and padding take 68 points of the height.
                FitHeight(limit: maxHeight - 68) { ScrollView { content } }
            } else {
                content
            }
        }
        .padding(15).frame(width: 408)
        .foregroundStyle(.white)
        .background {
            ZStack {
                LinearGradient(colors: [Color(red: 0.08, green: 0.13, blue: 0.23), Color(red: 0.07, green: 0.07, blue: 0.15)], startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [aqua.opacity(0.11), .clear], center: .topLeading, startRadius: 0, endRadius: 345)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private var header: some View {
        ZStack {
            Text(data.topic.title).font(.system(size: 19, weight: .bold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
            HStack {
                Button(action: actions.back) {
                    Label("Back", systemImage: "chevron.left").font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 11).frame(height: 28)
                        .background(.white.opacity(0.09), in: Capsule()).contentShape(Capsule())
                }
                .buttonStyle(.plain)
                // While a quit question is open, Escape answers it instead.
                .keyboardShortcut(data.quit.pending == nil ? .cancelAction : nil)
                .studioElement("detail.back", "Back")
                Spacer()
                Button(action: actions.refresh) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 12.5, weight: .semibold))
                        .frame(width: 28, height: 28).background(.white.opacity(0.09), in: Circle()).contentShape(Circle())
                }
                .buttonStyle(.plain).help("Refresh").accessibilityLabel("Refresh")
                .studioElement("detail.refresh", "Refresh")
            }
        }.frame(height: 28)
    }

    private var content: some View {
        VStack(spacing: 10) {
            switch data.topic {
            case .disk: disk
            case .battery: battery
            case .memory: memory
            case .cpu: cpu
            case .network: network
            }
        }
    }

    // MARK: Parts

    private func fileSize(_ bytes: Int64?) -> String? { bytes.map { $0.formatted(.byteCount(style: .file)) } }
    private func memorySize(_ bytes: Int64?) -> String? { bytes.map { $0.formatted(.byteCount(style: .memory)) } }
    private func number(_ value: Double?) -> String? { value.map { String(format: "%.2f", $0) } }

    private func level(_ rating: AtlasRating) -> Color {
        switch rating.level {
        case .good: aqua
        case .warning: orange
        case .fair, nil: .white
        }
    }

    private func card(_ label: String, _ value: String?, _ rating: AtlasRating, note: String? = nil) -> some View {
        // A value that cannot be shown is not rated either.
        let rating = value == nil ? AtlasRating.unavailable : rating
        return VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 13, weight: .semibold)).foregroundStyle(quiet)
            Text(data.text(value))
                .font(.system(size: value == nil ? 15 : 20, weight: .semibold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6)
            if value != nil, rating.level != nil {
                Label(rating.title, systemImage: rating.level == .warning ? "exclamationmark.triangle.fill" : "circle.fill")
                    .labelStyle(RatingLabel()).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(level(rating))
            }
            if value != nil || !data.loading {
                Text(rating.sentence).font(.system(size: 12)).foregroundStyle(quiet).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note {
                Text(note).font(.system(size: 11)).foregroundStyle(.white.opacity(0.62))
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 3)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(13)
        .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(rating.level == .warning ? orange.opacity(0.7) : .white.opacity(0.10)))
        .accessibilityElement(children: .combine)
    }

    private func cards(_ left: some View, _ right: some View) -> some View {
        HStack(spacing: 10) { left; right }.fixedSize(horizontal: false, vertical: true)
    }

    private func ring(_ fraction: Double?, _ label: String, caption: String, color: Color) -> some View {
        let percent = fraction.map { Int(($0 * 100).rounded()) }
        return ZStack {
            Circle().stroke(.white.opacity(0.11), lineWidth: 11)
            if let fraction {
                Circle().trim(from: 0, to: min(1, max(0, fraction)))
                    .stroke(color, style: StrokeStyle(lineWidth: 11, lineCap: .round)).rotationEffect(.degrees(-90))
            }
            VStack(spacing: 0) {
                if let percent {
                    Text("\(percent)%").font(.system(size: 25, weight: .bold, design: .rounded)).monospacedDigit()
                    Text(caption).font(.system(size: 11.5)).foregroundStyle(quiet)
                } else {
                    Text(data.missing).font(.system(size: 11.5, weight: .semibold))
                        .multilineTextAlignment(.center).frame(width: 74)
                }
            }
        }
        .frame(width: 98, height: 98).padding(6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(data.text(percent.map { "\($0) percent \(caption)" }))
    }

    private func fact(_ label: String, _ value: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(quiet).fixedSize()
            Spacer(minLength: 0)
            Text(data.text(value)).fontWeight(.semibold).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6).layoutPriority(1)
        }
        .font(.system(size: 12.5))
        // Without this the value shrinks when a stack is short of height.
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    /// Left out when macOS gives no value: many Macs have no such sensor.
    @ViewBuilder private func temperature(_ label: String, _ value: Double?) -> some View {
        if let text = MonitorDetailData.degrees(value) { fact(label, text) }
    }

    private func hero(_ picture: some View, @ViewBuilder facts: () -> some View) -> some View {
        HStack(spacing: 18) {
            picture
            VStack(alignment: .leading, spacing: 9) { facts() }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.horizontal, 6).padding(.vertical, 6)
    }

    private func panel(_ title: String, note: String? = nil, @ViewBuilder _ rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .bold, design: .rounded)).accessibilityAddTraits(.isHeader)
                if let note {
                    Text(note).font(.system(size: 11.5)).foregroundStyle(quiet).fixedSize(horizontal: false, vertical: true)
                }
            }
            rows()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(13)
        .background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func line(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(quiet).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }

    private func pill(_ title: String, strong: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12.5, weight: .bold)).padding(.horizontal, 15).frame(height: 30)
                .foregroundStyle(strong ? ink : .white)
                .background(strong ? aqua : .white.opacity(0.13), in: Capsule()).contentShape(Capsule())
        }.buttonStyle(.plain)
    }

    // MARK: Disk

    @ViewBuilder private var disk: some View {
        let disk = data.disk
        let free = AtlasRating.rate(.diskFree, disk?.freePercent)
        let shares = MonitorDetailData.diskShares(disk?.freePercent)
        let used = shares.map { Double($0.used) / 100 }
        hero(ring(used, "Startup disk used", caption: "used", color: free.level == .warning ? orange : aqua)) {
            fact("Used", fileSize(disk?.capacity.flatMap { total in disk?.free.map { total - $0 } }))
            fact("Free", fileSize(disk?.free))
            fact("Capacity", fileSize(disk?.capacity))
            fact("Format", disk?.fileSystem)
            temperature("Temperature", data.temperature?.disk)
        }
        cards(card("Free space", shares.map { "\($0.free)%" }, free),
              card("SMART status", disk?.smartStatus, Self.smartRating(disk?.smartStatus)))
        panel("Space by folder", note: data.categories == nil ? nil : "From the last scan of the startup disk") {
            if let categories = data.categories, !categories.isEmpty {
                let largest = categories.map(\.bytes).max() ?? 1
                ForEach(categories, id: \.kind) { item in
                    VStack(spacing: 4) {
                        fact(item.kind.rawValue, fileSize(item.bytes))
                        GeometryReader { geo in
                            Capsule().fill(aqua.opacity(0.75))
                                .frame(width: max(4, geo.size.width * Double(item.bytes) / Double(largest)))
                        }.frame(height: 4).accessibilityHidden(true)
                    }
                }
            } else {
                line("A scan of the startup disk shows which folders take the space.")
            }
        }
        pill("Review storage", action: actions.reviewStorage).studioElement("detail.review", "Review storage")
    }

    /// macOS gives a word, not a number, so it has its own sentences.
    static func smartRating(_ word: String?) -> AtlasRating {
        switch word {
        case nil: .unavailable
        case "Verified": AtlasRating(title: "No problem", level: .good, sentence: "The disk reports no problem.")
        case "Failing": AtlasRating(title: "Failing", level: .warning, sentence: "The disk reports a fault, so back up now.")
        default: AtlasRating(title: "No verdict", level: .fair, sentence: "This disk does not say how healthy it is.")
        }
    }

    // MARK: Battery

    @ViewBuilder private var battery: some View {
        if data.hasNoBattery {
            panel("No battery") { line("This Mac has no battery. It runs on the power cord.") }
            devices
        } else {
            let battery = data.battery
            let state: String? = switch battery?.state {
            case .charging: "Charging"
            case .full: "Fully charged"
            case .pluggedIn: "Plugged in, not charging"
            case .onBattery: "On battery"
            case nil: nil
            }
            hero(ring(battery?.percent.map { Double($0) / 100 }, "Battery charge", caption: "charged", color: aqua)) {
                Text(data.text(state)).font(.system(size: 17, weight: .semibold, design: .rounded))
                    .fixedSize(horizontal: false, vertical: true)
                if battery?.state != .full && battery?.state != .pluggedIn {
                    fact(battery?.state == .charging ? "Until full" : "Time remaining",
                         battery?.minutesRemaining.map { MonitorDetailData.duration(Double($0) * 60) })
                }
                fact("Adapter", battery?.state == .onBattery ? "Not connected" : battery?.adapterWatts.map { "\($0) W" })
                temperature("Temperature", data.temperature?.battery)
            }
            cards(card("Health", battery?.healthPercent.map { "\($0)%" },
                       AtlasRating.rate(.batteryHealth, battery?.healthPercent.map(Double.init)),
                       note: "Of design capacity. macOS may show a slightly different number."),
                  card("Charge cycles", battery?.cycles.map { $0.formatted() },
                       AtlasRating.rate(.batteryCycles, battery?.cycles.map(Double.init))))
            devices
            appList("Using the most energy", note: "Average power while measuring")
        }
    }

    @ViewBuilder private var devices: some View {
        if let reading = data.devices, !reading.devices.isEmpty {
            panel("Connected devices", note: reading.mayBeIncomplete ? "Some devices may be missing from this list." : nil) {
                ForEach(reading.devices) { device in
                    // Several levels take their own line, so the name stays readable.
                    let layout = device.levels.count > 1
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                        : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                    layout {
                        Text(device.name).foregroundStyle(quiet).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(MonitorDetailData.levels(device)).fontWeight(.semibold).monospacedDigit().fixedSize()
                    }
                    .font(.system(size: 12.5)).accessibilityElement(children: .combine)
                }
            }
        }
    }

    // MARK: Memory

    @ViewBuilder private var memory: some View {
        let split = data.memory
        let parts: [(String, Int64?, Color)] = [
            ("App", split?.app, aqua),
            ("Wired", split?.wired, Color(red: 0.16, green: 0.58, blue: 0.60)),
            ("Compressed", split?.compressed, Color(red: 0.76, green: 0.98, blue: 0.95)),
            ("Cached files", split?.cached, .white.opacity(0.38)),
            ("Free", split?.free, .white.opacity(0.15)),
        ]
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(data.text(memorySize(split?.used))).font(.system(size: 23, weight: .bold, design: .rounded)).monospacedDigit()
                if split != nil {
                    Text("used of \(data.text(memorySize(data.installedMemory)))").font(.system(size: 12.5)).foregroundStyle(quiet)
                }
            }.lineLimit(1).minimumScaleFactor(0.6)
            GeometryReader { geo in
                let total = max(1, parts.compactMap(\.1).reduce(0, +))
                HStack(spacing: 2) {
                    ForEach(parts, id: \.0) { part in
                        if let bytes = part.1, bytes > 0 {
                            part.2.frame(width: max(2, (geo.size.width - 8) * Double(bytes) / Double(total)))
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
                .background(.white.opacity(0.11))
                .clipShape(Capsule())
            }
            .frame(height: 16)
            .accessibilityElement()
            .accessibilityLabel("Memory by use")
            .accessibilityValue(parts.map { "\($0.0) \(data.text(memorySize($0.1)))" }.joined(separator: ", "))
            if split == nil {
                if !data.loading { line("macOS did not provide how the memory is used.") }
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 22), GridItem(.flexible())], spacing: 7) {
                    ForEach(parts, id: \.0) { part in
                        HStack(spacing: 7) {
                            RoundedRectangle(cornerRadius: 3).fill(part.2).frame(width: 9, height: 9).accessibilityHidden(true)
                            fact(part.0, memorySize(part.1))
                        }
                    }
                }
            }
        }.padding(.horizontal, 6).padding(.vertical, 6)
        let swapShare = data.swap.flatMap { swap in data.installedMemory.map { Double(swap.used) / Double($0) } }
        cards(card("Pressure", data.pressure.map { $0 == .normal ? "Low" : $0 == .elevated ? "Medium" : "High" },
                   AtlasRating.rate(.memoryPressure, data.pressure.map { Double($0.rawValue) })),
              card("Swap used", memorySize(data.swap?.used), AtlasRating.rate(.swap, swapShare)))
        appList("Using the most memory")
    }

    // MARK: CPU

    @ViewBuilder private var cpu: some View {
        let load = data.load
        hero(ring(data.cpuPercent.map { $0 / 100 }, "CPU usage", caption: "in use", color: aqua)) {
            fact("Cores", load.map { "\($0.cores)" })
            fact("Load, 1 min", number(load?.one))
            fact("Load, 5 min", number(load?.five))
            fact("Load, 15 min", number(load?.fifteen))
            temperature("Chip temperature", data.temperature?.cpu)
        }
        cards(card("Load per core", number(load?.perCore), AtlasRating.rate(.cpuLoad, load?.perCore)),
              card("Uptime", data.uptime.map(MonitorDetailData.duration),
                   AtlasRating.rate(.uptime, data.uptime.map { $0 / 86_400 })))
        appList("Using the most CPU", note: "100% means one core, so an app can show more.")
    }

    // MARK: Network

    @ViewBuilder private var network: some View {
        let network = data.network
        hero(Image(systemName: network?.kind == .wifi ? "wifi" : network == nil ? "network" : "cable.connector")
            .font(.system(size: 34, weight: .medium)).foregroundStyle(aqua)
            .frame(width: 98, height: 98).background(.white.opacity(0.07), in: Circle()).padding(6)
            .accessibilityHidden(true)) {
            fact("Connection", network?.kind.rawValue)
            if data.showsInterface { fact("Interface", network?.name) }
            fact("Local address", network?.address)
        }
        cards(rate("Download now", data.incoming, "Arriving on this Mac at this moment."),
              rate("Upload now", data.outgoing, "Leaving this Mac at this moment."))
        speedTest
    }

    private func rate(_ label: String, _ value: String?, _ sentence: String) -> some View {
        card(label, value, AtlasRating(title: "", level: nil, sentence: sentence))
    }

    private var speedTest: some View {
        panel("Speed test") {
            switch data.speed {
            case .idle: EmptyView()
            case .running:
                Label("Measuring, about 30 seconds", systemImage: "hourglass")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(aqua)
            case .stopped:
                line("Stopped. There is no result.")
            case .failed(let sentence):
                Label(sentence, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(orange)
                    .fixedSize(horizontal: false, vertical: true)
            case .finished(let result, let date):
                results(result, date)
            }
            if data.speed == .running {
                pill("Stop", strong: false, action: actions.stopSpeedTest)
            } else {
                line(SpeedTest.notice)
                pill(data.speed == .idle ? "Start speed test" : "Run again", action: actions.startSpeedTest)
                    .studioElement("detail.speed", "Speed test start")
            }
        }
    }

    private func speedValue(_ label: String, _ value: Double?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 12)).foregroundStyle(quiet)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value.map { String(format: $0 < 10 ? "%.1f" : "%.0f", $0) } ?? "Not available")
                    .font(.system(size: value == nil ? 15 : 26, weight: .bold, design: .rounded)).monospacedDigit()
                if value != nil { Text("Mbps").font(.system(size: 12)).foregroundStyle(quiet) }
            }.lineLimit(1).minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func results(_ result: SpeedResult, _ date: Date) -> some View {
        HStack(spacing: 10) {
            speedValue("Download", result.download)
            speedValue("Upload", result.upload)
        }
        fact("Idle latency", result.idleLatency.map { String(format: "%.0f ms", $0) })
        fact("Measured at", date.formatted(date: .omitted, time: .shortened))
        let uses = SpeedUse.list(for: result)
        if !uses.isEmpty {
            Text("Good for").font(.system(size: 13, weight: .bold)).padding(.top, 5).accessibilityAddTraits(.isHeader)
            ForEach(uses, id: \.name) { use in
                HStack(spacing: 8) {
                    Image(systemName: use.good ? "checkmark.circle.fill" : "minus.circle")
                        .foregroundStyle(use.good ? aqua : .white.opacity(0.55)).accessibilityHidden(true)
                    Text(use.name).foregroundStyle(use.good ? .white : quiet)
                    Spacer(minLength: 0)
                    Text(use.good ? "Yes" : "Not enough").foregroundStyle(use.good ? .white : quiet)
                }
                .font(.system(size: 12.5, weight: .medium))
                .accessibilityElement(children: .combine)
            }
        }
        line("Latency is measured to Apple's servers, not to a game or call server.")
    }

    // MARK: Apps

    private func appList(_ title: String, note: String? = nil) -> some View {
        panel(title, note: note) {
            if let quit = data.quit.note {
                Label(quit.sentence, systemImage: quit.result == .askedToQuit ? "checkmark.circle.fill"
                      : quit.result == nil ? "hourglass" : "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(quit.result == .askedToQuit ? aqua : quit.result == nil ? .white : orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let apps = data.apps {
                VStack(spacing: 0) {
                    ForEach(apps) { app in
                        if app.id != apps.first?.id { Rectangle().fill(.white.opacity(0.09)).frame(height: 1) }
                        if data.quit.pending?.id == app.id { question(app) } else { row(app) }
                    }
                }
            } else {
                line(data.loading ? "Measuring…" : data.missing)
            }
            if data.someDenied { line("Processes of other users are not included.") }
        }
    }

    private func icon(_ app: DetailApp) -> some View {
        Group {
            if let icon = app.icon { Image(nsImage: icon).resizable().scaledToFit() }
            else { Image(systemName: "app.dashed").resizable().scaledToFit().padding(2).foregroundStyle(quiet) }
        }.frame(width: 24, height: 24).accessibilityHidden(true)
    }

    private func row(_ app: DetailApp) -> some View {
        HStack(spacing: 9) {
            icon(app)
            Text(app.name).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle).help(app.name)
            Spacer(minLength: 4)
            Text(app.value).font(.system(size: 12.5, weight: .semibold)).monospacedDigit().fixedSize()
            // The column stays when there is no button, so the values line up.
            Group {
                if app.target != nil {
                    Button { actions.requestQuit(app) } label: {
                        Text("Quit").font(.system(size: 12, weight: .semibold)).frame(width: 46, height: 24)
                            .background(.white.opacity(0.11), in: Capsule()).contentShape(Capsule())
                    }
                    .buttonStyle(.plain).disabled(data.quit.busy).accessibilityLabel("Quit \(app.name)")
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            }.frame(width: 46, height: 24)
        }
        .frame(height: 38)
        .accessibilityElement(children: .contain)
    }

    private func question(_ app: DetailApp) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                icon(app)
                Text("Quit \(app.name)?").font(.system(size: 13, weight: .bold)).fixedSize(horizontal: false, vertical: true)
            }
            line("The app gets a normal request to quit and can ask you to save your work.")
            HStack(spacing: 8) {
                Spacer()
                pill("Cancel", strong: false, action: actions.cancelQuit).keyboardShortcut(.cancelAction)
                pill("Quit app", action: actions.confirmQuit).accessibilityLabel("Quit \(app.name)")
            }
        }
        .padding(11)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(aqua.opacity(0.55)))
        .padding(.vertical, 6)
    }
}

/// A small mark in front of the rating word.
private struct RatingLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.imageScale(.small).scaleEffect(0.75)
            configuration.title
        }
    }
}
