// sources: Guide.swift
import Foundation

@main struct GuideCheck {
    static func main() async throws {
        let facts = "142 files · 301 MB · 2 unreadable entries."
        precondition(Guide.summary(facts) == facts)
        precondition(Guide.summary("private/name.txt") == "No storage totals available.")
        for word in ["How much allocated?", "What are file sizes?", "Why is space on disk lower?"] {
            precondition(Guide.offline(word, facts).contains("disk blocks"), word)
        }
        precondition(Guide.offline("duplicates", facts).contains("verified copy"))
        precondition(Guide.offline("help", "No storage scan yet.").contains("Smart Scan"))
        precondition(Guide.Provider.none.endpoint(nil) == nil)
        precondition(Guide.Provider.apple.endpoint(nil) == nil)
        precondition(Guide.Provider.openai.endpoint(nil)?.host == "api.openai.com")
        precondition(Guide.Provider.openrouter.endpoint(nil)?.host == "openrouter.ai")
        precondition(Guide.Provider.anthropic.endpoint(nil)?.path == "/v1/messages")
        precondition(Guide.Provider.ollama.endpoint("http://localhost:11434/v1")?.host == "127.0.0.1")
        precondition(Guide.Provider.openai.endpoint("https://api.openai.com@invalid.example/v1") == nil)
        precondition(Guide.Provider.ollama.endpoint("http://invalid.example/v1") == nil)
        let valid = #"{"answer":"Review the totals."}"#
        for text in ["bad", "{}", #"{"answer":" "}"#, #"{"answer":5}"#, #"{"answer":"ok","run":"task"}"#] {
            precondition(Guide.validated(text) == nil)
        }
        var count = 0
        let recovered = await Guide.attempt(fallback: "offline") {
            count += 1
            return count == 1 ? "invalid" : valid
        }
        precondition(count == 2 && recovered == "Review the totals.")
        count = 0
        let fallback = await Guide.attempt(fallback: "offline") { count += 1; return "invalid" }
        precondition(count == 2 && fallback == "offline")
        var tokens = -1
        let chat = Data(#"{"usage":{"total_tokens":12},"choices":[{"message":{"content":"sample"}}]}"#.utf8)
        precondition(Guide.decode(chat, anthropic: false, tokens: &tokens) == "sample" && tokens == 12)
        let messages = Data(#"{"usage":{"input_tokens":4,"output_tokens":5},"content":[{"text":"example"}]}"#.utf8)
        precondition(Guide.decode(messages, anthropic: true, tokens: &tokens) == "example" && tokens == 9)
        print("PASS offline answers, summary privacy, endpoint restrictions, provider decoding and retry limits")
    }
}
