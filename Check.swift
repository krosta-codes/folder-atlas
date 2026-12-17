import Foundation
@main struct Check {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = root.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data(count: 21).write(to: nested.appendingPathComponent(".hidden"))
        try Data(count: 8).write(to: root.appendingPathComponent("small"))
        try fm.createSymbolicLink(at: nested.appendingPathComponent("loop"), withDestinationURL: root)
        let result = try measure(root)
        precondition(result.total == 29 && result.files == 2 && result.skipped == 1)
        precondition(result.rows.first?.bytes == 21)
        let task = Task { withUnsafeCurrentTask { $0?.cancel() }; return try measure(root) }
        do { _ = try await task.value; fatalError() } catch is CancellationError {}
        print("PASS: sizes, order, hidden files, symlink cycle, cancellation")
    }
}
