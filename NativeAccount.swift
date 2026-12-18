import SwiftUI
import AuthenticationServices
import CryptoKit
import Security

private final class IdentityRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

enum KrostaIdentity {
    enum Failure: Error { case invalid }
    static let issuer = "https://id.jurekkrosta.com"
    static let scheme = "local.folderatlas"
    static let callback = scheme + ":/oauth/callback"
    static func endpoint(_ text: String) throws -> URL {
        guard text.hasPrefix(issuer + "/"), let url = URL(string: text), url.host == "id.jurekkrosta.com",
              url.fragment == nil, url.query == nil else { throw Failure.invalid }
        return url
    }
    static func encode(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func decode(_ text: String) throws -> Data {
        guard let value = Data(base64Encoded: text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + String(repeating: "=", count: (4 - text.count % 4) % 4)) else { throw Failure.invalid }
        return value
    }
    static func random() -> String { encode(Data((0..<48).map { _ in UInt8.random(in: 0...255) })) }
    static func challenge(_ verifier: String) -> String { encode(Data(SHA256.hash(data: Data(verifier.utf8)))) }
    static func code(_ url: URL, state: String) throws -> String {
        guard url.absoluteString.hasPrefix(callback + "?"), url.fragment == nil,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.filter({ $0.name == "state" }).map(\.value) == [state],
              !items.contains(where: { $0.name == "error" }),
              items.filter({ $0.name == "code" }).count == 1,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else { throw Failure.invalid }
        return code
    }
    struct Discovery: Decodable { let issuer, authorization_endpoint, token_endpoint, jwks_uri: String }
    struct Token: Decodable { let id_token: String }
    struct Keys: Decodable { let keys: [Key] }
    struct Key: Decodable { let kid, kty: String; let n, e, use, alg: String? }
    struct Header: Decodable { let kid, alg: String }
    struct Claims: Decodable {
        let iss, sub, nonce: String
        let aud: String
        let name: String?
        let exp, iat: Double
        let groups: [String]
        func role(_ client: String, _ expected: String) throws -> String {
            let now = Date().timeIntervalSince1970
            guard iss == issuer, !sub.isEmpty, aud == client, nonce == expected, exp > now, iat <= now + 30, iat >= now - 600 else { throw Failure.invalid }
            if groups.contains("folder-atlas-admin") { return "Owner" }
            guard groups.contains("folder-atlas") else { throw Failure.invalid }
            return "Member"
        }
    }
    static func fetch<T: Decodable>(_ type: T.Type, _ address: String, body: [String:String]? = nil) async throws -> T {
        var request = URLRequest(url: try endpoint(address), timeoutInterval: 12)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.map { key,value in
                key + "=" + (value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
            }.joined(separator: "&").utf8)
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 15
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: IdentityRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 512000 else { throw Failure.invalid }
        return try JSONDecoder().decode(type, from: data)
    }
    static func der(_ tag: UInt8, _ data: Data) -> Data {
        let n = data.count
        let len: [UInt8] = n < 128 ? [UInt8(n)] : n < 256 ? [129,UInt8(n)] : [130,UInt8(n >> 8),UInt8(n & 255)]
        return Data([tag]+len) + data
    }
    static func verify(_ jwt: String, keys: Keys) throws -> Claims {
        let p = jwt.components(separatedBy: ".")
        guard p.count == 3 else { throw Failure.invalid }
        let h = try JSONDecoder().decode(Header.self, from: decode(p[0]))
        guard h.alg == "RS256", !h.kid.isEmpty,
              let match = keys.keys.first(where: { $0.kid == h.kid && $0.kty == "RSA" && ($0.use ?? "sig") == "sig" && ($0.alg ?? "RS256") == "RS256" }),
              let n = match.n, let e = match.e else { throw Failure.invalid }
        let modulus = try decode(n)
        guard (256...1024).contains(modulus.count), (modulus.first ?? 0) >= 128, e == "AQAB" else { throw Failure.invalid }
        let data = der(48, der(2, Data([0]) + modulus) + der(2, Data([1,0,1])))
        let attrs = [kSecAttrKeyType:kSecAttrKeyTypeRSA, kSecAttrKeyClass:kSecAttrKeyClassPublic] as CFDictionary
        guard let key = SecKeyCreateWithData(data as CFData, attrs, nil),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data((p[0]+"."+p[1]).utf8) as CFData, try decode(p[2]) as CFData, nil) else { throw Failure.invalid }
        return try JSONDecoder().decode(Claims.self, from: decode(p[1]))
    }
}

@MainActor final class NativeSession: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    typealias ID = KrostaIdentity
    @Published var identity: String?
    @Published var busy = false
    @Published var failed = false
    private var browser: ASWebAuthenticationSession?
    private var expiry: Task<Void, Never>?
    private weak var anchor: NSWindow?
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor ?? NSApp.mainWindow ?? NSWindow() }
    func logout() { expiry?.cancel(); identity = nil }
    func login(_ client: String) {
        guard !busy else { return }
        anchor = NSApp.keyWindow
        busy = true
        failed = false
        Task { [self] in
            defer { busy = false; browser = nil }
            do {
                let d = try await ID.fetch(ID.Discovery.self, ID.issuer + "/.well-known/openid-configuration")
                guard d.issuer == ID.issuer else { throw ID.Failure.invalid }
                let state = ID.random(), nonce = ID.random(), verifier = ID.random()
                var auth = URLComponents(url: try ID.endpoint(d.authorization_endpoint), resolvingAgainstBaseURL: false)!
                auth.queryItems = ["client_id":client,"response_type":"code","scope":"openid profile email groups","state":state,"nonce":nonce,"redirect_uri":ID.callback,"code_challenge_method":"S256","code_challenge":ID.challenge(verifier)].map { URLQueryItem(name:$0.key,value:$0.value) }
                guard let url = auth.url else { throw ID.Failure.invalid }
                let redirect: URL = try await withCheckedThrowingContinuation { continuation in
                    let session = ASWebAuthenticationSession(url: url, callbackURLScheme: ID.scheme) { result,_ in
                        if let result { continuation.resume(returning: result) }
                        else { continuation.resume(throwing: ID.Failure.invalid) }
                    }
                    browser = session
                    session.presentationContextProvider = self
                    session.prefersEphemeralWebBrowserSession = true
                    if !session.start() { continuation.resume(throwing: ID.Failure.invalid) }
                }
                let token = try await ID.fetch(ID.Token.self, d.token_endpoint, body: ["client_id":client,"grant_type":"authorization_code","code":try ID.code(redirect,state:state),"code_verifier":verifier,"redirect_uri":ID.callback])
                let keys = try await ID.fetch(ID.Keys.self, d.jwks_uri)
                let claims = try ID.verify(token.id_token, keys: keys)
                let role = try claims.role(client, nonce)
                identity = (claims.name ?? claims.sub) + " · " + role
                let seconds = max(0,min(3600,claims.exp-Date().timeIntervalSince1970))
                expiry = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(seconds))
                    if !Task.isCancelled { self?.identity = nil }
                }
            } catch { failed = true }
        }
    }
}

struct NativeAccountSection: View {
    @StateObject private var session = NativeSession()
    var body: some View {
        if let client = Bundle.main.infoDictionary?["KrostaPublicClientID"] as? String, !client.isEmpty {
            Section("Krosta ID") {
                if let identity = session.identity {
                    Text(identity)
                    Link("Manage Account", destination: URL(string: KrostaIdentity.issuer)!)
                    Button("Sign Out of This App") { session.logout() }
                } else {
                    Button(session.busy ? "Signing in…" : "Sign in with Krosta ID") { session.login(client) }.disabled(session.busy)
                    if session.failed { Text("Sign-in cancelled or unavailable. Check client registration and access.") }
                }
                Text("Optional identity verification only. Sessions last up to one hour in memory. Files and preferences stay local.").font(.caption)
            }
        }
    }
}
