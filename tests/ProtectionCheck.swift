// sources: Protection.swift Permissions.swift SystemCommand.swift
import Foundation

@main struct ProtectionCheck {
    static func main() throws {
        precondition(LocalProtection.executable("../freshclam") == nil)
        precondition(LocalProtection.executable("sh") == nil)
        precondition(!DefinitionUpdates.result(0).warning && DefinitionUpdates.result(1).warning)
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("--remove ; $(hello).bin")
        let bytes = Data("Synthetic unsigned data".utf8)
        try bytes.write(to: file)
        let args = LocalProtection.arguments(file)
        precondition(Array(args.suffix(2)) == ["--", file.path])
        precondition(args.contains("--follow-dir-symlinks=0") && args.contains("--follow-file-symlinks=0"))
        precondition(!args.dropLast().contains { $0.hasPrefix("--remove") || $0.hasPrefix("--move") })
        precondition(!LocalProtection.outcome(0).warning)
        precondition(LocalProtection.outcome(1).warning && LocalProtection.outcome(2).warning)
        precondition(LocalProtection.outcome(1).title != LocalProtection.outcome(2).title)
        precondition(LocalProtection.checkSignature(file).warning)
        let after = try Data(contentsOf: file)
        precondition(bytes == after)
        print("PASS scanner arguments, result classification and unsigned synthetic input")
    }
}
