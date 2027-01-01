import Foundation
import OSLog
#if canImport(FoundationModels)
import FoundationModels
#endif

private final class GuideRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum Guide {
    enum Provider: String {
        case none, apple, openai, openrouter, anthropic, ollama

        var defaults: (name: String, base: String, model: String) {
            switch self {
            case .none: ("Offline guide", "", "")
            case .apple: ("Apple on device", "", "system")
            case .openai: ("OpenAI", "https://api.openai.com/v1", "gpt-4o-mini")
            case .openrouter: ("OpenRouter", "https://openrouter.ai/api/v1", "openai/gpt-4o-mini")
            case .anthropic: ("Anthropic", "https://api.anthropic.com/v1", "claude-sonnet-4-6")
            case .ollama: ("Ollama", "http://127.0.0.1:11434/v1", "llama3.2")
            }
        }

        func endpoint(_ override: String?) -> URL? {
            guard self != .none, self != .apple else { return nil }
            let base = defaults.base
            if var proposed = override, !proposed.isEmpty {
                if proposed.hasSuffix("/") { proposed.removeLast() }
                guard proposed == base || (self == .ollama && proposed == "http://localhost:11434/v1") else { return nil }
            }
            return URL(string: base + (self == .anthropic ? "/messages" : "/chat/completions"))
        }
    }

    private static let provider = Provider(rawValue: ProcessInfo.processInfo.environment["AI_PROVIDER"] ?? "") ?? .none
    static var providerLabel: String { provider.defaults.name }
    private static let logger = Logger(subsystem: "local.folderatlas", category: "guide")

    static func summary(_ text: String) -> String {
        guard text != "No storage scan yet." else { return text }
        let pattern = #"^[0-9]+ files · (?:[0-9.,\p{Zs}]+|Zero)\s*(?:bytes?|[KMGTPEZY]?B) · [0-9]+ unreadable entries\.$"#
        guard text.utf8.count <= 160, text.range(of: pattern, options: .regularExpression) != nil else {
            return "No storage totals available."
        }
        return text
    }

    static func offline(_ question: String, _ facts: String) -> String {
        let q = question.lowercased()
        let tip: String
        if q.contains("duplicate") {
            tip = "Open Duplicates to compare matching files. Check each location and keep at least one verified copy."
        } else if q.contains("unreadable") || q.contains("permission") {
            tip = "Unreadable entries are missing from the totals. Select a smaller folder you can access and rescan."
        } else if q.contains("file size") || q.contains("on disk") || q.contains("allocated") || q.contains("logical") || q.contains("recover") {
            tip = "File sizes count the length of each file. Space on disk estimates the disk blocks it uses. Shared blocks mean neither predicts recovered space."
        } else if q.contains("clean") || q.contains("cache") {
            tip = "Open Cleanup and review candidates one at a time. Age alone cannot tell you whether a file is still needed."
        } else if facts == "No storage scan yet." {
            tip = "Start Smart Scan or choose a folder, then explore its largest sections in Space Map."
        } else {
            tip = "Open Largest files to inspect individual files, or Space Map to see which folders contribute most."
        }
        return facts + " " + tip
    }

    static func validated(_ text: String) -> String? {
        guard text.utf8.count <= 8192,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String],
              object.count == 1, let value = object["answer"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.count <= 800, !value.contains("://"), !value.contains("\u{0}") else { return nil }
        return value
    }

    static func answer(question: String, facts: String) async -> String {
        let clean = summary(facts)
        let query = String(question.prefix(800))
        let fallback = offline(query, clean)
        guard provider != .none else { return fallback }
        let unavailable = "Using offline guidance. " + fallback
        guard let path = Bundle.main.url(forResource: "storage", withExtension: "md"),
              let instructions = try? String(contentsOf: path, encoding: .utf8),
              let data = try? JSONEncoder().encode(["question": query, "summary": clean]),
              let input = String(data: data, encoding: .utf8) else { return unavailable }
        return await attempt(fallback: unavailable) {
            try await generate(provider, instructions, input)
        }
    }

    static func attempt(fallback: String, generate: () async throws -> String) async -> String {
        for _ in 0..<2 {
            guard !Task.isCancelled else { break }
            do {
                if let result = validated(try await generate()) { return result }
            } catch { break }
        }
        return fallback
    }

    private static func generate(_ source: Provider, _ prompt: String, _ input: String) async throws -> String {
        let env = ProcessInfo.processInfo.environment
        let override = env["AI_MODEL"] ?? ""
        let model = source == .apple || override.isEmpty ? source.defaults.model : override
        let start = ProcessInfo.processInfo.systemUptime
        var tokens = -1
        defer {
            let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            let count = tokens
            logger.info("provider=\(source.rawValue, privacy: .public) model=\(model, privacy: .private) tokens=\(count) ms=\(ms)")
        }
        #if canImport(FoundationModels)
        if source == .apple, #available(macOS 26, *), SystemLanguageModel.default.isAvailable {
            let session = LanguageModelSession(instructions: prompt)
            return try await session.respond(to: input).content
        }
        #endif
        guard let url = source.endpoint(env["AI_BASE_URL"]) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let user = ["role": "user", "content": input]
        var body: [String: Any] = ["model": model, "max_tokens": 400]
        if source != .ollama {
            guard let key = env["AI_API_KEY"], !key.isEmpty, key.rangeOfCharacter(from: .newlines) == nil else {
                throw URLError(.userAuthenticationRequired)
            }
            if source == .anthropic {
                request.setValue(key, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            } else {
                request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            }
        }
        if source == .anthropic {
            body["system"] = prompt
            body["messages"] = [user]
        } else {
            body["messages"] = [["role": "system", "content": prompt], user]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 35
        let session = URLSession(configuration: config, delegate: GuideRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw URLError(.badServerResponse) }
        var payload = Data()
        for try await byte in bytes {
            guard payload.count < 262144 else { throw URLError(.dataLengthExceedsMaximum) }
            payload.append(byte)
        }
        return decode(payload, anthropic: source == .anthropic, tokens: &tokens)
    }

    static func decode(_ payload: Data, anthropic: Bool, tokens: inout Int) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return "" }
        if let usage = json["usage"] as? [String: Any] {
            if let total = usage["total_tokens"] as? Int { tokens = total }
            else if let a = usage["input_tokens"] as? Int, let b = usage["output_tokens"] as? Int,
                    a >= 0, b >= 0, a <= Int.max - b { tokens = a + b }
        }
        if anthropic {
            return (json["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
        }
        let choices = json["choices"] as? [[String: Any]]
        return (choices?.first?["message"] as? [String: Any])?["content"] as? String ?? ""
    }
}
