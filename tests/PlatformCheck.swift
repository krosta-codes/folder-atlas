// sources: Version.swift PlatformKit.swift
import Foundation
@main struct PlatformCheck {
    static func main() throws {
        precondition(SignedUpdate.compatible("1.0", "1.1", "1.1"))
        precondition(!SignedUpdate.compatible("1.1","1.1","1.1"))
        precondition(!SignedUpdate.compatible("2","1.1","1.1"))
        precondition(!SignedUpdate.compatible("1","1.1","1.2"))
        precondition(SignedUpdate.requirement("test\" or true", "0123456789") == nil)
        let rule = SignedUpdate.requirement("local.fixture", "0123456789")!
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a")
        let b = dir.appendingPathComponent("b")
        try Data([1]).write(to: a)
        try Data([2]).write(to: b)
        do { try SignedUpdate.verify(a, rule); fatalError() } catch {}
        try SignedUpdate.swap(a, b)
        let new = try Data(contentsOf: a), old = try Data(contentsOf: b)
        precondition(new == Data([2]) && old == Data([1]))
        print("PASS signed update requirements, unsigned rejection, versions and atomic fixture replacement")
    }
}
