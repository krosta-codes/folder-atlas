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
    let open: (Entry) -> Void
    @StateObject private var focus = FocusDisk()
    private let colors: [Color] = [.teal, .indigo, .blue, .purple, .orange, .pink, .mint]
    private func bubble(_ disk: AtlasDisk, index: Int) -> some View {
        let item = disk.entry
        let color = colors[index % colors.count]
        let label = item.url.lastPathComponent
        let bytes = (allocated ? item.allocated : item.bytes).formatted(.byteCount(style: .file))
        let active = focus.url == item.url
        return Button { open(item) } label: {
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
                    bubble(disk, index: index)
                }
            }.frame(width: proxy.size.width, height: proxy.size.height)
        }.padding(9).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 18))
    }
}

struct VisualPhoto: Identifiable, Sendable {
    let url: URL
    let preview: Data
    let hash: UInt64
    let tones: [UInt8]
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
    return VisualPhoto(url: url, preview: preview as Data, hash: hash, tones: tones)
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

@MainActor private final class PhotoReview: ObservableObject {
    @Published var task: Task<VisualReport, Error>?
    @Published var report: VisualReport?
    @Published var status = "Choose a local folder to compare up to 2,000 photos."
    func choose() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.prompt = "Compare Photos"
        guard picker.runModal() == .OK, let root = picker.url else { return }
        report = nil
        status = "Comparing images in " + root.lastPathComponent
        let work = Task.detached(priority: .userInitiated) { try comparePhotos(root) }
        task = work
        Task {
            defer { task = nil }
            do {
                let found = try await work.value
                report = found
                status = "\(found.groups.count) groups · \(found.checked) photos compared · " +
                    (found.limited ? "Scan limit reached" : "\(found.skipped) entries skipped")
            } catch is CancellationError { status = "Comparison stopped" }
            catch { status = "Choose a readable, local photo folder outside protected locations." }
        }
    }
}

struct SimilarPane: View {
    @StateObject private var review = PhotoReview()
    private func card(_ photo: VisualPhoto) -> some View {
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([photo.url])
        } label: {
            VStack {
                if let image = NSImage(data: photo.preview) {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 132, height: 100)
                }
                Text(photo.url.lastPathComponent).lineLimit(1).truncationMode(.middle).font(.caption)
            }.frame(width: 135).padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain).help("Reveal in Finder · " + photo.url.path)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Similar Photos").font(.largeTitle.bold()).studioElement("photos.title", "Similar Photos")
                    Text(review.status).foregroundStyle(.secondary)
                }
                Spacer()
                if let task = review.task {
                    ProgressView().controlSize(.small)
                    Button("Stop") { task.cancel() }
                } else {
                    Button("Choose Folder…", action: review.choose).buttonStyle(.borderedProminent).studioElement("photos.folder", "Choose a folder")
                }
            }
            Divider()
            if let report = review.report, !report.groups.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(report.groups.indices, id: \.self) { i in
                            Text("Group \(i+1) · \(report.groups[i].count) photos").font(.headline)
                            ScrollView(.horizontal) {
                                LazyHStack {
                                    ForEach(report.groups[i]) { photo in card(photo) }
                                }
                            }
                        }
                    }
                }
            } else {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled").font(.system(size: 52)).foregroundStyle(.teal)
                    Text(review.report == nil ? "Compare light and shape" : "No close matches found").font(.title2.bold())
                    Text("JPEG, PNG, HEIC, TIFF and WebP up to 48 MiB and 80 megapixels.")
                        .foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity)
                Spacer()
            }
            Text("Possible matches only. Click a thumbnail to reveal it in Finder. Originals stay untouched.")
                .font(.callout).foregroundStyle(.secondary)
        }.padding(24).onDisappear { review.task?.cancel() }
    }
}
