import InterfaceStudio
import SwiftUI
import Darwin
import ImageIO

struct AtlasDisk: Identifiable {
    let entry: Entry
    let x, y, radius: CGFloat
    var id: URL { entry.url }
    var bounds: CGRect { CGRect(x: x-radius, y: y-radius, width: radius*2, height: radius*2) }
}

// Each circle keeps its area proportional to the selected metric. Try tangent
// positions on the existing frontier and minimize the enclosing display scale.
func packedDisks(_ entries: [Entry], allocated: Bool, size: CGSize) -> [AtlasDisk] {
    guard size.width > 0, size.height > 0 else { return [] }
    func amount(_ row: Entry) -> Int64 { allocated ? row.allocated : row.bytes }
    let top = entries.filter { amount($0) > 0 }.sorted {
        amount($0) == amount($1) ? $0.url.path < $1.url.path : amount($0) > amount($1)
    }.prefix(14)
    guard let first = top.first else { return [] }
    var result = [AtlasDisk(entry: first, x: 0, y: 0, radius: 1)]
    var bounds = result[0].bounds
    for entry in top.dropFirst() {
        let r = sqrt(CGFloat(amount(entry)) / CGFloat(amount(first)))
        var best: AtlasDisk?
        var cost = CGFloat.infinity
        for anchor in result {
            for i in 0..<48 {
                let angle = CGFloat(i) * .pi / 24
                let d = anchor.radius + r + 0.045
                let x = anchor.x + cos(angle)*d, y = anchor.y + sin(angle)*d
                guard result.allSatisfy({ hypot(x-$0.x, y-$0.y) >= r+$0.radius+0.044 }) else { continue }
                let candidate = AtlasDisk(entry: entry, x: x, y: y, radius: r)
                let box = bounds.union(candidate.bounds)
                let w = box.width/size.width, h = box.height/size.height
                let score = max(w,h) + 0.08*(w+h) + 0.01*hypot(x,y)/size.width
                if score < cost { best = candidate; cost = score }
            }
        }
        if let best { result.append(best); bounds = bounds.union(best.bounds) }
    }
    let scale = min(size.width/bounds.width, size.height/bounds.height)
    return result.map { AtlasDisk(entry: $0.entry, x: ($0.x-bounds.midX)*scale+size.width/2,
                                  y: ($0.y-bounds.midY)*scale+size.height/2, radius: $0.radius*scale) }
}

private final class FocusDisk: ObservableObject { @Published var url: URL? }
struct AtlasBubbles: View {
    let rows: [Entry]
    let allocated: Bool
    let open: (AtlasDisk, CGSize) -> Void
    @StateObject private var focus = FocusDisk()
    private let colors: [Color] = [.teal, .indigo, .blue, .purple, .orange, .pink, .mint]
    private func bubble(_ disk: AtlasDisk, index: Int, size: CGSize) -> some View {
        let item = disk.entry
        let color = colors[index % colors.count]
        let label = item.url.lastPathComponent
        let bytes = (allocated ? item.allocated : item.bytes).formatted(.byteCount(style: .file))
        let active = focus.url == item.url
        return Button { open(disk, size) } label: {
            Circle()
                .fill(RadialGradient(colors: [color.opacity(0.13), color.opacity(0.48)],
                                     center: .init(x: 0.4, y: 0.3), startRadius: 0, endRadius: disk.radius*1.25))
                .overlay(Circle().strokeBorder(color.opacity(active ? 1 : 0.65), lineWidth: active ? 3 : 1))
                .overlay {
                    VStack(spacing: 3) {
                        if disk.radius >= 18 {
                            Image(systemName: item.folder ? "folder.fill" : "doc.fill")
                                .font(.system(size: min(32, disk.radius*0.4))).foregroundStyle(color)
                        }
                        if disk.radius > 42 {
                            Text(label).font(.callout.bold()).lineLimit(1).truncationMode(.middle)
                            Text(bytes).font(.caption.monospacedDigit()).lineLimit(1)
                        }
                    }.frame(width: disk.radius*1.55)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frame(width: disk.radius*2, height: disk.radius*2)
        .help(label + " · " + bytes)
        .accessibilityLabel(label + ", " + bytes)
        .onHover { inside in
            if inside { focus.url = item.url } else if active { focus.url = nil }
        }
        .position(x: disk.x, y: disk.y)
    }
    var body: some View {
        GeometryReader { proxy in
            let disks = packedDisks(rows, allocated: allocated, size: proxy.size)
            ZStack {
                if disks.isEmpty { Text("No measured bytes").foregroundStyle(.secondary) }
                ForEach(Array(disks.enumerated()), id: \.element.id) { index, disk in
                    bubble(disk, index: index, size: proxy.size)
                }
            }.frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

struct VisualPhoto: Identifiable, Sendable {
    let url: URL
    let preview: Data
    let hash: UInt64
    let tones: [UInt8]
    /// From the stat of the bytes that were read. Without one the photo is shown but never moved.
    let ticket: TrashTicket?
    let blocked: String?
    let bytes: Int64
    let taken: Date?
    let modified: Date?
    var id: URL { url }
    func resembles(_ other: VisualPhoto) -> Bool {
        guard (hash ^ other.hash).nonzeroBitCount <= 6 else { return false }
        let delta = zip(tones, other.tones).reduce(0) { $0 + abs(Int($1.0)-Int($1.1)) }
        return delta <= 18 * tones.count
    }
}

private func localPhotoPath(_ url: URL) -> Bool {
    guard reviewAllowed(url) else { return false }
    var s = stat(), volume = statfs()
    return fstatat(AT_FDCWD, url.path, &s, AT_SYMLINK_NOFOLLOW_ANY) == 0 &&
        s.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0 &&
        statfs(url.path, &volume) == 0 && volume.f_flags & UInt32(MNT_LOCAL) != 0 &&
        !FileManager.default.isUbiquitousItem(at: url)
}

/// EXIF "2026:05:03 14:12:00", in the camera's local time. Cameras without a clock write zeros.
private func captureDate(_ props: [CFString: Any]) -> Date? {
    guard let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
          let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
    let n = text.split(whereSeparator: { $0 == ":" || $0 == " " }).compactMap { Int($0) }
    guard n.count == 6, n[0] > 0, (1...12).contains(n[1]), (1...31).contains(n[2]) else { return nil }
    return Calendar(identifier: .gregorian).date(from: DateComponents(year: n[0], month: n[1], day: n[2],
                                                                      hour: n[3], minute: n[4], second: n[5]))
}

private func visualPhoto(_ url: URL, info: stat) throws -> VisualPhoto? {
    guard info.st_size > 0, info.st_size <= 48 * 1024 * 1024, info.st_nlink == 1,
          info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG else { return nil }
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    func matches() -> Bool {
        var now = stat()
        return fstat(fd, &now) == 0 && now.st_ino == info.st_ino && now.st_dev == info.st_dev &&
            now.st_flags & UInt32(SF_DATALESS) == 0 && now.st_size == info.st_size &&
            now.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec &&
            now.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec
    }
    guard matches() else { return nil }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 131072)
    while data.count < info.st_size {
        try Task.checkCancellation()
        let count = read(fd, &buffer, min(buffer.count, Int(info.st_size)-data.count))
        guard count > 0 else { return nil }
        data.append(contentsOf: buffer.prefix(count))
    }
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                    kCGImageSourceThumbnailMaxPixelSize: 160]
    guard matches(), let src = CGImageSourceCreateWithData(data as CFData, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
          w > 0, h > 0, w <= 80_000_000/h,
          let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
          let context = CGContext(data: nil, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 9,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
          let pixels = context.data else { return nil }
    context.interpolationQuality = .high
    context.draw(thumb, in: CGRect(x: 0, y: 0, width: 9, height: 8))
    let tones = Array(UnsafeBufferPointer(start: pixels.assumingMemoryBound(to: UInt8.self), count: 72))
    var hash: UInt64 = 0
    for i in 0..<72 where i % 9 != 8 { hash = (hash << 1) | (tones[i] > tones[i+1] ? 1 : 0) }
    let preview = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(preview, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, thumb, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    var read = stat()
    guard matches(), fstat(fd, &read) == 0 else { return nil }
    let ticket = TrashTicket(url: url, info: read)
    let locked = read.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) != 0
    return VisualPhoto(url: url, preview: preview as Data, hash: hash, tones: tones, ticket: ticket,
                       blocked: ticket != nil ? nil : locked ? "Cannot be moved: locked file" : "Cannot be moved: protected file",
                       bytes: Int64(read.st_size), taken: captureDate(props),
                       modified: read.st_mtimespec.tv_sec > 0 ? Date(timeIntervalSince1970: TimeInterval(read.st_mtimespec.tv_sec)) : nil)
}

struct VisualReport: Sendable {
    var groups: [[VisualPhoto]] = []
    var checked = 0
    var skipped = 0
    var limited = false
}

func comparePhotos(_ root: URL) throws -> VisualReport {
    try Task.checkCancellation()
    guard root.hasDirectoryPath, localPhotoPath(root) else { throw CocoaError(.fileReadNoPermission) }
    var report = VisualReport()
    enum Limit: Error { case reached }
    do {
        let scan = try measure(root, include: { url in
            if !url.hasDirectoryPath && !["jpg","jpeg","png","heic","heif","webp","tiff","tif"].contains(url.pathExtension.lowercased()) { return false }
            return localPhotoPath(url)
        }, visitFile: { url, info in
            guard report.checked < 2000 else { throw Limit.reached }
            guard let photo = try autoreleasepool(invoking: { try visualPhoto(url, info: info) }) else {
                report.skipped += 1
                return
            }
            report.checked += 1
            if let i = report.groups.firstIndex(where: { photo.resembles($0[0]) }) {
                report.groups[i].append(photo)
            } else { report.groups.append([photo]) }
        })
        report.skipped += scan.skipped
    } catch Limit.reached { report.limited = true }
    report.groups.removeAll { $0.count < 2 }
    return report
}

/// Capture dates are compared only when every photo of the group has one, so two kinds of date never mix.
func photoDates(_ group: [VisualPhoto]) -> (taken: Bool, files: [DatedFile]) {
    let taken = group.allSatisfy { $0.taken != nil }
    return (taken, group.map { DatedFile(url: $0.url, date: taken ? $0.taken : $0.modified) })
}

private func photoCount(_ count: Int) -> String { count == 1 ? "1 photo" : "\(count) photos" }
private func byteText(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }

enum PhotoSheet: Identifiable {
    case larger(VisualPhoto)
    case move
    var id: String {
        if case .larger(let photo) = self { return photo.url.path }
        return "move"
    }
}

struct PhotoReceiptRow: Identifiable, Sendable {
    let outcome: TrashOutcome
    let bytes: Int64
    var id: URL { outcome.source }
}

@MainActor final class PhotoReview: ObservableObject {
    @Published var task: Task<VisualReport, Error>?
    @Published var report: VisualReport?
    @Published var message: String?
    @Published private(set) var folder = ""
    @Published private(set) var selection = Set<URL>()
    @Published var sheet: PhotoSheet?
    @Published private(set) var plan: KeepPlan?
    @Published private(set) var moving: Task<[TrashOutcome], Never>?
    @Published private(set) var movedSoFar = 0
    /// Running moves of every page, so nothing restarts the app halfway.
    private(set) static var moves = 0
    @Published private(set) var receipt = [PhotoReceiptRow]()

    var didMove: ([URL]) -> Void = { _ in }
    private let move: @Sendable (TrashTicket) throws -> URL
    private let records: Records

    init(records: Records = Records(), move: @escaping @Sendable (TrashTicket) throws -> URL = { try sendToTrash($0) }) {
        self.records = records
        self.move = move
    }

    var groups: [[VisualPhoto]] { report?.groups ?? [] }
    var selected: [VisualPhoto] { groups.joined().filter { selection.contains($0.url) } }

    func choose() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.prompt = "Compare Photos"
        guard picker.runModal() == .OK, let root = picker.url else { return }
        Task { await scan(root) }
    }

    func scan(_ root: URL) async {
        guard task == nil, moving == nil else { return }
        report = nil
        plan = nil
        sheet = nil
        receipt = []
        selection = []
        message = nil
        folder = root.lastPathComponent
        PhotoImages.cache.removeAllObjects()
        let work = Task.detached(priority: .userInitiated) { try comparePhotos(root) }
        task = work
        defer { task = nil }
        do {
            let found = try await work.value
            report = found
            let photos = found.groups.joined()
            records.record(ActivityRecord("Similar photo matches", photos.count, photos.reduce(0) { $0 + $1.bytes }))
        } catch is CancellationError { message = "Comparison stopped. No files moved." }
        catch { message = "Choose a readable, local photo folder outside protected locations." }
    }

    /// Nil when the photo can be selected, otherwise why not.
    func blocked(_ photo: VisualPhoto, in group: [VisualPhoto]) -> String? {
        if let reason = photo.blocked { return reason }
        if selection.contains(photo.url) { return nil }
        return group.contains { $0.url != photo.url && !selection.contains($0.url) } ? nil : "Stays: last one of this group"
    }

    func select(_ photo: VisualPhoto, _ on: Bool) {
        guard moving == nil, let group = groups.first(where: { $0.contains { $0.url == photo.url } }) else { return }
        message = nil
        if !on { selection.remove(photo.url) }
        else if blocked(photo, in: group) == nil { selection.insert(photo.url) }
    }

    func selectAll(but keep: KeepChoice) {
        guard moving == nil else { return }
        message = nil
        let movable = Set(groups.joined().filter { $0.ticket != nil }.map(\.url))
        selection = selectAllBut(keep, in: groups.map { photoDates($0).files }).intersection(movable)
    }

    func clearSelection() {
        message = nil
        selection = []
    }

    /// Asks the keep-one rule first. A refusal is shown as it is and nothing else happens.
    func review() {
        guard moving == nil, !selection.isEmpty else { return }
        let files = groups.map { $0.map { KeepFile(url: $0.url, ticket: $0.ticket) } }
        switch planKeepOne(groups: files, selected: selection, kind: .similar) {
        case .success(let planned):
            plan = planned
            message = nil
            sheet = .move
        case .failure(let refusal): message = refusal.message
        }
    }

    @discardableResult
    func confirmMove() -> Task<Void, Never>? {
        guard moving == nil, let planned = plan else { return nil }
        plan = nil
        receipt = []
        movedSoFar = 0
        let move = move
        let tick: @Sendable () -> Void = { [weak self] in Task { @MainActor in self?.movedSoFar += 1 } }
        // Stop cancels this handle itself: a detached task takes no cancel from the task that waits for it.
        let work = Task.detached(priority: .userInitiated) {
            moveKeepingOne(planned) { ticket in
                let target = try move(ticket)
                tick()
                return target
            }
        }
        moving = work
        Self.moves += 1
        return Task {
            finish(await work.value)
        }
    }

    func stop() { moving?.cancel() }

    func showReceipt() {
        plan = nil
        sheet = .move
    }

    private func finish(_ results: [TrashOutcome]) {
        let sizes = Dictionary(groups.joined().map { ($0.url, $0.bytes) }, uniquingKeysWith: { first, _ in first })
        receipt = results.map { PhotoReceiptRow(outcome: $0, bytes: sizes[$0.source] ?? 0) }
        let moved = receipt.filter { $0.outcome.destination != nil }
        let gone = Set(moved.map { $0.outcome.source })
        report?.groups = groups.map { group in
            group.filter { photo in
                var info = stat()
                return !gone.contains(photo.url) && !(lstat(photo.url.path, &info) != 0 && errno == ENOENT)
            }
        }.filter { $0.count > 1 }
        selection = []
        moving = nil
        Self.moves -= 1
        if !moved.isEmpty {
            records.record(ActivityRecord("Moved to Trash", moved.count, moved.reduce(0) { $0 + $1.bytes }))
            didMove(moved.map(\.outcome.source))
        }
    }
}

/// Larger thumbnails are decoded only for cards that are on screen and dropped under the limit.
enum PhotoImages {
    nonisolated(unsafe) static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 64 << 20
        return cache
    }()

    static func load(_ url: URL, pixels: Int) -> CGImage? {
        guard localPhotoPath(url) else { return nil }
        return try? withoutMaterializing {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 48 * 1024 * 1024,
                  let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: pixels]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
    }

    static let cardPixels = 520

    @discardableResult
    static func card(_ url: URL) -> CGImage? {
        if let image = cache.object(forKey: url.path as NSString) { return image }
        guard let image = load(url, pixels: cardPixels) else { return nil }
        cache.setObject(image, forKey: url.path as NSString, cost: image.bytesPerRow * image.height)
        return image
    }
}

@MainActor private final class LoadedImage: ObservableObject { @Published var image: CGImage? }

private struct PhotoImage: View {
    let photo: VisualPhoto
    var large = false
    @StateObject private var loaded = LoadedImage()

    var body: some View {
        Group {
            if let image = loaded.image ?? (large ? nil : PhotoImages.cache.object(forKey: photo.url.path as NSString)) {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if let image = NSImage(data: photo.preview) {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary)
            }
        }
        .task(id: photo.url) {
            let url = photo.url, large = large
            let work = Task.detached(priority: .utility) { () -> CGImage? in
                if Task.isCancelled { return nil }
                return large ? PhotoImages.load(url, pixels: 1600) : PhotoImages.card(url)
            }
            loaded.image = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        }
        .onDisappear { loaded.image = nil }
    }
}

private let photoAccent = Color(red: 0.39, green: 0.96, blue: 0.94)

private extension View {
    func photoSurface(_ radius: CGFloat, fill: Color = .white.opacity(0.05), edge: Color = .white.opacity(0.11),
                      width: CGFloat = 1) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(edge, lineWidth: width))
    }
}

private func photoDateText(_ photo: VisualPhoto, taken: Bool) -> String {
    guard let date = taken ? photo.taken : photo.modified else { return "No date" }
    return (taken ? "Taken " : "Modified ") + date.formatted(.dateTime.day().month().year().hour().minute().second())
}

struct PhotoGroupView: View {
    @ObservedObject var review: PhotoReview
    let number: Int
    let group: [VisualPhoto]

    var body: some View {
        let taken = photoDates(group).taken
        let chosen = group.filter { review.selection.contains($0.url) }.count
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Group \(number)").font(.title3.bold())
                Text("\(group.count) similar photos").foregroundStyle(.secondary)
                Spacer()
                if chosen > 0 {
                    Text("\(chosen) selected, \(group.count - chosen) \(group.count - chosen == 1 ? "stays" : "stay")")
                        .foregroundStyle(photoAccent)
                }
            }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 185, maximum: 300), spacing: 12, alignment: .top)],
                      alignment: .leading, spacing: 12) {
                ForEach(Array(group.enumerated()), id: \.element.id) { index, photo in
                    card(photo, "Photo \(index + 1) of \(group.count)", taken: taken)
                }
            }
        }.padding(14).photoSurface(16)
    }

    private func card(_ photo: VisualPhoto, _ position: String, taken: Bool) -> some View {
        let on = review.selection.contains(photo.url)
        let reason = review.blocked(photo, in: group)
        let name = photo.url.lastPathComponent
        let date = photoDateText(photo, taken: taken)
        let spoken = [position, name, date.prefix(1).lowercased() + date.dropFirst(), byteText(photo.bytes),
                      on ? "selected" : "not selected", reason].compactMap { $0 }.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 7) {
            Button { review.sheet = .larger(photo) } label: {
                Color.clear.aspectRatio(4 / 3, contentMode: .fit).overlay { PhotoImage(photo: photo) }
                    .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    .clipShape(RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Show larger · " + photo.url.path)
                .accessibilityLabel("Show larger: " + position + ", " + name)
            Text(name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
            VStack(alignment: .leading, spacing: 2) {
                Text(date).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Text(byteText(photo.bytes))
            }.font(.callout).foregroundStyle(.secondary)
            Group {
                if let reason {
                    Label(reason, systemImage: photo.blocked == nil ? "checkmark.shield" : "lock.fill")
                        .foregroundStyle(.secondary).accessibilityLabel(spoken)
                } else {
                    Toggle(on ? "Selected" : "Select", isOn: Binding(get: { on }, set: { review.select(photo, $0) }))
                        .toggleStyle(.checkbox).tint(photoAccent).disabled(review.moving != nil)
                        .accessibilityLabel(spoken)
                }
            }.font(.callout).lineLimit(2).frame(minHeight: 22, alignment: .leading)
        }.padding(9)
            .photoSurface(12, fill: on ? photoAccent.opacity(0.13) : .white.opacity(0.04),
                          edge: on ? photoAccent : .white.opacity(0.08), width: on ? 2 : 1)
    }
}

/// Confirmation, progress and receipt share one sheet.
struct PhotoMoveSheet: View {
    @ObservedObject var review: PhotoReview

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            if let plan = review.plan { confirmation(plan) }
            else if review.moving != nil { progress }
            else { receipt }
        }.padding(24).frame(width: 520)
    }

    @ViewBuilder private func confirmation(_ plan: KeepPlan) -> some View {
        let sources = Set(plan.sources)
        let photos = review.groups.joined().filter { sources.contains($0.url) }
        Text("Move \(photoCount(photos.count)) to Trash?").font(.title2.bold())
        Text(byteText(photos.reduce(0) { $0 + $1.bytes }) + " in total. " + cloneSpaceNotice)
            .fixedSize(horizontal: false, vertical: true)
        list(photos.count) {
            ForEach(photos) { photo in
                HStack(spacing: 10) {
                    PhotoImage(photo: photo).frame(width: 56, height: 42).accessibilityHidden(true)
                    row(photo.url, detail: byteText(photo.bytes))
                }
            }
        }
        Text("These photos are similar, not the same file. Restore them in Finder before you empty Trash.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack {
            Button("Cancel") { review.sheet = nil }.keyboardShortcut(.cancelAction)
            Spacer()
            Button("Move \(photoCount(photos.count)) to Trash", role: .destructive) { review.confirmMove() }
                .studioElement("photos.confirm", "Confirm move to Trash")
        }
    }

    @ViewBuilder private var progress: some View {
        Text("Moving to Trash").font(.title2.bold())
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("\(photoCount(review.movedSoFar)) moved so far")
        }
        Text("Each photo is checked again just before it moves. Stopping leaves finished moves in Trash.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Button("Stop") { review.stop() }.keyboardShortcut(.cancelAction).studioElement("photos.stopMove", "Stop moving")
    }

    @ViewBuilder private var receipt: some View {
        let moved = review.receipt.filter { $0.outcome.destination != nil }
        let kept = review.receipt.filter { $0.outcome.destination == nil }
        Text("Moved \(moved.count) of \(photoCount(review.receipt.count)) to Trash").font(.title2.bold())
            .studioElement("photos.receipt", "Receipt")
        list(review.receipt.count) {
            if !kept.isEmpty {
                Text("Kept").font(.headline).foregroundStyle(.orange)
                ForEach(kept) { item in
                    row(item.outcome.source, detail: item.outcome.failure ?? "Check Trash")
                }
            }
            if !moved.isEmpty {
                Text("Moved").font(.headline).padding(.top, kept.isEmpty ? 0 : 6)
                ForEach(moved) { item in
                    row(item.outcome.source, detail: byteText(item.bytes))
                }
            }
        }
        HStack {
            if !moved.isEmpty {
                Button("Show in Trash") {
                    NSWorkspace.shared.activateFileViewerSelecting(moved.compactMap(\.outcome.destination))
                }
            }
            Spacer()
            Button("Done") { review.sheet = nil }.keyboardShortcut(.defaultAction)
        }
    }

    /// Short lists take their own height, long ones scroll.
    @ViewBuilder private func list(_ count: Int, @ViewBuilder rows: () -> some View) -> some View {
        let content = VStack(alignment: .leading, spacing: 9, content: rows)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        if count > 5 { ScrollView { content }.frame(height: 260).photoSurface(10) }
        else { content.photoSurface(10) }
    }

    private func row(_ url: URL, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.help(url.path).accessibilityElement(children: .combine)
    }
}

struct PhotoLargerSheet: View {
    let photo: VisualPhoto
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PhotoImage(photo: photo, large: true).frame(width: 680, height: 460)
            Text(photo.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
            Text(photo.url.path).foregroundStyle(.secondary).font(.callout).textSelection(.enabled).lineLimit(2)
            HStack {
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([photo.url]) }
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
        }.frame(width: 680).padding(22)
    }
}

struct SimilarPane: View {
    @StateObject private var review: PhotoReview
    private let moved: ([URL]) -> Void

    init(moved: @escaping ([URL]) -> Void = { _ in }) {
        _review = StateObject(wrappedValue: PhotoReview())
        self.moved = moved
    }

    init(review: PhotoReview) {
        _review = StateObject(wrappedValue: review)
        moved = { _ in }
    }

    private var status: String {
        if review.task != nil { return "Comparing images in " + review.folder }
        guard let report = review.report else { return "Choose a local folder to compare up to 2,000 photos." }
        let count = report.groups.count
        return "\(count) \(count == 1 ? "group" : "groups") · \(report.checked) photos compared · " +
            (report.limited ? "Scan limit reached" : "\(report.skipped) \(report.skipped == 1 ? "entry" : "entries") skipped")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Similar Photos").font(.largeTitle.bold()).studioElement("photos.title", "Similar Photos")
                    Text(status).foregroundStyle(.secondary)
                }
                Spacer()
                if let task = review.task {
                    ProgressView().controlSize(.small)
                    Button("Stop") { task.cancel() }
                } else if review.groups.isEmpty {
                    Button("Choose Folder…", action: review.choose).buttonStyle(.borderedProminent).tint(.teal)
                        .studioElement("photos.folder", "Choose a folder")
                } else {
                    Button("Choose Folder…", action: review.choose).studioElement("photos.folder", "Choose a folder")
                }
            }
            if let message = review.message {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !review.groups.isEmpty {
                selectionBar
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(Array(review.groups.enumerated()), id: \.element.first?.url) { index, group in
                            PhotoGroupView(review: review, number: index + 1, group: group)
                        }
                    }
                }.studioElement("photos.groups", "Groups of similar photos")
            } else {
                Spacer()
                empty
                Spacer()
                if !review.receipt.isEmpty { Button("Last receipt") { review.showReceipt() } }
            }
        }
        .padding(24)
        .onAppear { review.didMove = moved }
        .onDisappear {
            review.task?.cancel()
            review.stop()
        }
        .sheet(item: $review.sheet) { sheet in
            switch sheet {
            case .larger(let photo): PhotoLargerSheet(photo: photo) { review.sheet = nil }
            case .move: PhotoMoveSheet(review: review).interactiveDismissDisabled(review.moving != nil)
            }
        }
    }

    private var selectionBar: some View {
        let count = review.selection.count
        let size = review.selected.reduce(Int64.zero) { $0 + $1.bytes }
        return VStack(alignment: .leading, spacing: 10) {
            Text("Similar photos are different files, so look at each one before you move it. Dates show when a photo was taken; if one photo of a group lacks that, the whole group uses the file's modified date.")
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: 560, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { choices(count); Spacer(minLength: 12); total(count, size); action(count) }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) { choices(count) }
                    HStack(spacing: 12) { action(count); total(count, size) }
                }
            }
        }
    }

    @ViewBuilder private func choices(_ count: Int) -> some View {
        Button("Select all but newest") { review.selectAll(but: .newest) }
            .studioElement("photos.newest", "Select all but newest")
        Button("Select all but oldest") { review.selectAll(but: .oldest) }
            .studioElement("photos.oldest", "Select all but oldest")
        Button("Clear selection") { review.clearSelection() }.disabled(count == 0)
            .studioElement("photos.clear", "Clear selection")
        if !review.receipt.isEmpty { Button("Last receipt") { review.showReceipt() } }
    }

    private func total(_ count: Int, _ size: Int64) -> some View {
        Text(count == 0 ? "Nothing selected" : byteText(size) + " selected").foregroundStyle(.secondary).fixedSize()
    }

    @ViewBuilder private func action(_ count: Int) -> some View {
        if count == 0 {
            Button("Move to Trash") {}.controlSize(.large).disabled(true)
                .studioElement("photos.move", "Move selected photos to Trash")
        } else {
            Button("Move \(photoCount(count)) to Trash", role: .destructive) { review.review() }
                .buttonStyle(.borderedProminent).tint(.teal).controlSize(.large)
                .studioElement("photos.move", "Move selected photos to Trash")
        }
    }

    private var empty: some View {
        let scanned = review.report != nil
        return VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled").font(.system(size: 52)).foregroundStyle(photoAccent)
                .accessibilityHidden(true)
            Text(!scanned ? "Compare light and shape" : review.receipt.isEmpty ? "No close matches found" : "No similar groups left")
                .font(.title2.bold())
            Text("JPEG, PNG, HEIC, TIFF and WebP up to 48 MiB and 80 megapixels. Photos libraries are left alone.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
        }.frame(maxWidth: .infinity)
    }
}
