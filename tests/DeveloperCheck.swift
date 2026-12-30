// sources: Scan.swift Developer.swift
import Foundation

@main struct DeveloperCheck {
    static func main() throws {
        let home = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: home) }
        let roots = try developerStores(home: home)
        precondition(roots.count == 5 && roots.allSatisfy { $0.allocated == nil })
        for store in roots {
            try fm.createDirectory(at: store.url, withIntermediateDirectories: true)
            try Data(repeating: 3, count: 10000).write(to: store.url.appendingPathComponent("cache"))
        }
        let loaded = try developerStores(home: home)
        precondition(loaded.allSatisfy { ($0.allocated ?? 0) > 0 })
        precondition(loaded.filter(\.canReview).map(\.name) == ["Xcode caches"])
        let alias = home.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: home)
        let linked = try developerStores(home: alias)
        precondition(linked.allSatisfy { $0.allocated == nil })
        precondition(DeveloperCommand.npm.invocation(home: home, confirmed: false) == nil)
        precondition(DeveloperCommand.npm.arguments(home: home).contains("--offline"))
        precondition(DeveloperCommand.brew.arguments(home: home) == ["cleanup", "--dry-run"])
        precondition(DeveloperCommand.brew.environment(home: home)["HOMEBREW_NO_AUTO_UPDATE"] == "1")
        let docker = DeveloperCommand.docker.arguments(home: home)
        precondition(docker[1].hasPrefix("unix://") && Array(docker.suffix(2)) == ["system", "df"])
        print("PASS developer store discovery, missing roots, protected stores and alias rejection")
    }
}
