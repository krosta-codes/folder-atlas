import Foundation

struct AppVersion: Equatable, Comparable {
    private let parts: [Int]
    init?(_ string: String) {
        let value = string.hasPrefix("v") ? string.dropFirst() : string[...]
        let tokens = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(tokens.count) else { return nil }
        var values: [Int] = []
        for token in tokens {
            guard !token.isEmpty, token.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(token), String(number) == token else { return nil }
            values.append(number)
        }
        parts = values + Array(repeating: 0, count: 3 - values.count)
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}

enum UpdateResult: Equatable {
    case unavailable, current, ahead, newer(String), deferred
    static func check(installed: String, checkout: URL, busy: Bool) -> Self {
        guard !busy else { return .deferred }
        let source = checkout.appendingPathComponent("VERSION")
        guard let old = AppVersion(installed),
              let metadata = try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              metadata.isRegularFile == true, metadata.isSymbolicLink == false, (metadata.fileSize ?? 100) < 64,
              let version = try? String(contentsOf: source, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let new = AppVersion(version) else { return .unavailable }
        if new > old { return .newer(version) }
        return new == old ? .current : .ahead
    }
    var message: String {
        switch self {
        case .unavailable: "Local version unavailable. Check that the source checkout is present."
        case .current: "This app matches the local source version."
        case .ahead: "This app is newer than the local source."
        case .newer(let version): "Version \(version) is available in your local checkout."
        case .deferred: "A scan is running. Check again when it finishes."
        }
    }
}
