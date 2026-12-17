import Foundation
import Darwin

private final class GitHubRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum Releases {
    static func repository(_ input: String?) -> String? {
        guard let input, input.hasPrefix("krosta-codes/") else { return nil }
        let name = input.dropFirst("krosta-codes/".count)
        guard (1...100).contains(name.utf8.count), name != ".", name != "..",
              !name.lowercased().hasSuffix(".git"),
              name.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || [45, 46, 95].contains($0) }) else { return nil }
        return input
    }

    private static var repo: String? {
        repository(Bundle.main.infoDictionary?["AtlasReleaseRepo"] as? String)
    }
    static var configured: Bool { repo != nil }

    static func page(version: String) -> URL? {
        page(version: version, source: repo)
    }

    static func page(version: String, source: String?) -> URL? {
        guard let slug = repository(source), AppVersion(version) != nil else { return nil }
        let tag = version.hasPrefix("v") ? version : "v" + version
        return URL(string: "https://github.com/\(slug)/releases/tag/\(tag)")
    }

    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
    }

    static func compare(_ data: Data, installed: String) -> UpdateResult {
        guard let current = AppVersion(installed),
              let release = try? JSONDecoder().decode(Release.self, from: data),
              !release.draft, !release.prerelease, release.tag_name.hasPrefix("v"),
              let newer = AppVersion(release.tag_name) else { return .unavailable }
        if newer > current { return .newer(String(release.tag_name.dropFirst())) }
        return newer == current ? .current : .ahead
    }

    static func request(source: String?, installed: String) -> URLRequest? {
        guard let slug = repository(source), AppVersion(installed) != nil,
              let url = URL(string: "https://api.github.com/repos/\(slug)/releases/latest") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("FolderAtlas/\(installed)", forHTTPHeaderField: "User-Agent")
        return request
    }

    static func check(installed: String) async -> UpdateResult {
        guard let slug = repo, let query = request(source: slug, installed: installed),
              !Task.isCancelled else { return .unavailable }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config, delegate: GitHubRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var result = UpdateResult.unavailable
        do {
            let (data, response) = try await session.data(for: query)
            try Task.checkCancellation()
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200: result = compare(data, installed: installed)
            case 404:
                if let payload = try await privateRelease(slug) { result = compare(payload, installed: installed) }
            default: break
            }
        } catch { result = .unavailable }
        if Task.isCancelled { return .unavailable }
        if result == .unavailable { NSLog("Folder Atlas release lookup unavailable.") }
        return result
    }

    // gh owns authentication. Never request a token or log response bodies.
    private static func privateRelease(_ slug: String) async throws -> Data? {
        try Task.checkCancellation()
        guard let executable = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = ["api", "--hostname", "github.com", "repos/\(slug)/releases/latest",
                          "--jq", "{tag_name, draft, prerelease}"]
        task.environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1",
            "GH_NO_EXTENSION_UPDATE_NOTIFIER": "1", "GH_TELEMETRY": "0"
        ]
        let output = Pipe()
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.standardOutput = output
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        try task.run()
        defer {
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            try? output.fileHandleForReading.close()
        }
        while task.isRunning {
            if clock.now >= deadline { return nil }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard task.terminationStatus == 0 else { return nil }
        return try output.fileHandleForReading.read(upToCount: 4096)
    }
}
