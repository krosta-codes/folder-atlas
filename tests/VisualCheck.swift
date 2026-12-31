// sources: Scan.swift Rules.swift SafeTrash.swift Duplicates.swift KeepOne.swift Review.swift Records.swift Visual.swift AtlasPanel.swift
import Foundation
import ImageIO

@main struct VisualCheck {
    static func main() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let rows = (1...24).map { i in
            Entry(url: root.appendingPathComponent(String(i)), folder: false, bytes: Int64(i*i), allocated: Int64(25-i))
        }
        for allocated in [true, false] {
            let frame = CGRect(x: 0, y: 0, width: 570, height: 280)
            let disks = packedDisks(rows, allocated: allocated, size: frame.size)
            precondition(disks.count == 14 && disks.first?.entry.url == (allocated ? rows.first : rows.last)?.url)
            for (i,d) in disks.enumerated() {
                precondition(frame.insetBy(dx: -0.001, dy: -0.001).contains(d.bounds))
                for other in disks.prefix(i) {
                    precondition(hypot(d.x-other.x,d.y-other.y) >= d.radius+other.radius)
                }
            }
        }
        func render(_ url: URL, level: CGFloat) {
            let c = CGContext(data: nil, width: 90, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            c.setFillColor(gray: level, alpha: 1)
            c.fill(CGRect(x: 0,y: 0,width: 45,height: 80))
            let dest = CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil)!
            CGImageDestinationAddImage(dest,c.makeImage()!,nil)
            precondition(CGImageDestinationFinalize(dest))
        }
        let a = root.appendingPathComponent("a.png")
        render(a, level: 1)
        let before = try Data(contentsOf: a)
        render(root.appendingPathComponent("b.png"), level: 0.96)
        render(root.appendingPathComponent("c.png"), level: 0.1)
        try fm.createSymbolicLink(at: root.appendingPathComponent("alias.png"), withDestinationURL: a)
        let cloud = root.appendingPathComponent("CloudStorage", isDirectory: true)
        try fm.createDirectory(at: cloud, withIntermediateDirectories: false)
        render(cloud.appendingPathComponent("cloud.png"), level: 1)
        let library = root.appendingPathComponent("Sample.photoslibrary", isDirectory: true)
        try fm.createDirectory(at: library, withIntermediateDirectories: false)
        render(library.appendingPathComponent("inside.png"), level: 1)
        let result = try comparePhotos(root)
        precondition(result.groups[0].allSatisfy { $0.ticket != nil && $0.bytes > 0 && $0.modified != nil && $0.taken == nil })
        do { _ = try comparePhotos(library); fatalError("A Photos library was compared") } catch is CocoaError {}
        precondition(result.checked == 3 && result.groups.count == 1 && result.groups[0].count == 2)
        let after = try Data(contentsOf: a)
        precondition(before == after)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try comparePhotos(root)
        }
        do { _ = try await cancelled.value; fatalError("Expected cancellation") } catch is CancellationError {}
        print("PASS circle bounds, spacing, sort, perceptual match, tickets, exclusions, Photos libraries, cancellation and original bytes")
    }
}
