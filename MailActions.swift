import AppKit

// MARK: - Unsubscribe input

enum UnsubscribeMethod: Equatable, Sendable {
    /// The https link of a List-Unsubscribe header that may be posted to (RFC 8058).
    case oneClick(URL)
    /// A link for the person to open in the browser.
    case web(URL)
    /// A mail the person sends.
    case mail(address: String, subject: String, body: String)
}

struct UnsubscribeRequest: Equatable, Sendable {
    var sender: String
    var method: UnsubscribeMethod
    /// True only when the mail also had `List-Unsubscribe-Post: List-Unsubscribe=One-Click`.
    var hasPostHeader = false
    var seenOnlyInJunk: Bool
}

enum MailUnsubscribeRefusal: Equatable, Sendable {
    case junkOnly, noPostHeader, notHTTPS, notWebLink, userInfo, noHost, badHost, ipAddress, localName
    case singleLabel, port, privateAddress, blocked, unresolved, badAddress

    var text: String {
        switch self {
        case .junkOnly: return "This sender was only seen in Junk. Contacting it would confirm your address, so nothing is sent."
        case .noPostHeader: return "The mail does not offer one-click unsubscribe."
        case .notHTTPS: return "The unsubscribe link is not encrypted (https)."
        case .notWebLink: return "The unsubscribe link is not a web page."
        case .userInfo: return "The unsubscribe link contains a user name."
        case .noHost: return "The unsubscribe link names no server."
        case .badHost: return "The server name in the unsubscribe link has unusual characters."
        case .ipAddress: return "The unsubscribe link points to a number address, not a server name."
        case .localName: return "The unsubscribe link points into your own computer or network."
        case .singleLabel: return "The server name in the unsubscribe link is not a public name."
        case .port: return "The unsubscribe link uses an unusual port."
        case .privateAddress: return "The server name leads to a private network address."
        case .blocked: return "Your network blocks this server, for example a DNS filter or ad blocker."
        case .unresolved: return "The server name could not be looked up."
        case .badAddress: return "The unsubscribe mail address is not a plain address."
        }
    }
}

/// What may be done for one sender, decided without any network use.
enum MailUnsubscribeStep: Equatable, Sendable {
    case post(URL)
    case openInBrowser(URL)
    case compose(URL)
    case refused(MailUnsubscribeRefusal)
}

enum MailUnsubscribeOutcome: Equatable, Sendable {
    case accepted(status: Int)
    case redirected(status: Int)
    case rejected(status: Int)
    case serverError(status: Int)
    case unexpected(status: Int)
    case notSent
    case unknown
    case refused(MailUnsubscribeRefusal)

    var text: String {
        switch self {
        case .accepted: return "The sender's server accepted the request. That is not proof that the mail will stop."
        case .redirected(let status):
            return "The server answered with a redirect (status \(status)). It was not followed, so you are probably still subscribed."
        case .rejected(let status): return "The server refused the request (status \(status))."
        case .serverError(let status):
            return "The server had an error (status \(status)). The request may not have been processed."
        case .unexpected(let status): return "The server gave an unexpected answer (status \(status))."
        case .notSent: return "The request was not sent because no secure connection could be made."
        case .unknown: return "No answer arrived. It is not known whether the server received the request."
        case .refused(let reason): return reason.text + " Nothing was sent."
        }
    }

    /// Whether it makes sense to offer the same page in the browser.
    var offersBrowser: Bool {
        switch self {
        case .redirected, .rejected, .serverError, .unexpected, .unknown: return true
        case .accepted, .notSent, .refused: return false
        }
    }
}

struct MailConfirmation: Equatable, Sendable {
    let question: String
    let detail: String
    let button: String
}

// MARK: - Unsubscribe rules

enum MailUnsubscribeRules {
    static let body = "List-Unsubscribe=One-Click"
    static let userAgent = "Mozilla/5.0"

    static func step(_ item: UnsubscribeRequest) -> MailUnsubscribeStep {
        if item.seenOnlyInJunk { return .refused(.junkOnly) }
        switch item.method {
        case .oneClick(let url):
            guard url.scheme?.lowercased() == "https" else { return .refused(.notHTTPS) }
            if let refusal = refusal(host: url) { return .refused(refusal) }
            guard url.port == nil || url.port == 443 else { return .refused(.port) }
            guard item.hasPostHeader else { return .refused(.noPostHeader) }
            return .post(url)
        case .web(let url):
            guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return .refused(.notWebLink) }
            if let refusal = refusal(host: url) { return .refused(refusal) }
            return .openInBrowser(url)
        case .mail(let address, let subject, let body):
            guard let url = mailto(address: address, subject: subject, body: body) else { return .refused(.badAddress) }
            return .compose(url)
        }
    }

    static func host(_ url: URL) -> String {
        var host = (url.host ?? "").lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }

    private static func refusal(host url: URL) -> MailUnsubscribeRefusal? {
        guard url.user == nil, url.password == nil else { return .userInfo }
        let host = host(url)
        guard !host.isEmpty else { return .noHost }
        var number = in_addr()
        if host.contains(":") || inet_aton(host, &number) != 0 { return .ipAddress }
        guard host.utf8.allSatisfy({ "abcdefghijklmnopqrstuvwxyz0123456789-._".utf8.contains($0) }) else { return .badHost }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let local = ["local", "internal", "localhost", "localdomain", "lan", "home.arpa"]
        if local.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return .localName }
        guard labels.count > 1 else { return .singleLabel }
        guard !labels.contains(where: \.isEmpty) else { return .badHost }
        if labels.last!.allSatisfy(\.isNumber) || labels.last!.hasPrefix("0x") { return .ipAddress }
        return nil
    }

    /// Four or sixteen address bytes. True only for an address on the public internet.
    static func isPublic(_ a: [UInt8]) -> Bool {
        if a.count == 4 {
            switch (a[0], a[1], a[2]) {
            case (0, _, _), (10, _, _), (127, _, _), (169, 254, _), (192, 168, _), (192, 0, 0), (192, 0, 2),
                 (198, 18, _), (198, 19, _), (198, 51, 100), (203, 0, 113): return false
            case (100, 64...127, _), (172, 16...31, _): return false
            default: return a[0] < 224
            }
        }
        guard a.count == 16 else { return false }
        // IPv4 carried inside IPv6: mapped, NAT64 and 6to4.
        if a[0..<10].allSatisfy({ $0 == 0 }), a[10] == 0xff, a[11] == 0xff { return isPublic(Array(a[12...])) }
        if Array(a[0..<12]) == [0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0] { return isPublic(Array(a[12...])) }
        if a[0] == 0x20, a[1] == 0x02 { return isPublic(Array(a[2..<6])) }
        if Array(a[0..<4]) == [0x20, 0x01, 0x0d, 0xb8] { return false }
        return a[0] & 0xe0 == 0x20
    }

    /// Only address, subject and body. Everything outside letters, digits and `-._~` is percent-encoded,
    /// so nothing in the text can add a header.
    static func mailto(address: String, subject: String, body: String) -> URL? {
        let atext = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-/=?^_`{|}~.")
        let domainCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.")
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard address.utf8.count <= 254, parts.count == 2, !parts[0].isEmpty, parts[0].allSatisfy(atext.contains),
              parts[1].contains("."), parts[1].allSatisfy(domainCharacters.contains) else { return nil }
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        func encode(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }
        let line = printable(subject, limit: 200)
        let lines = body.replacingOccurrences(of: "\r\n", with: "\n")
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { printable(String($0), limit: 1000) }
        let text = String(lines.joined(separator: "\r\n").prefix(2000))
        var query: [String] = []
        if !line.isEmpty { query.append("subject=" + encode(line)) }
        if !text.isEmpty { query.append("body=" + encode(text)) }
        return URL(string: "mailto:\(encode(String(parts[0])))@\(parts[1])" + (query.isEmpty ? "" : "?" + query.joined(separator: "&")))
    }

    /// One line without control or direction characters.
    static func printable(_ text: String, limit: Int) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars.prefix(limit) {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: result.append(" ")
            case .format where scalar.value != 0x200d: continue
            default: result.append(scalar)
            }
        }
        return String(result)
    }

    /// Plain comparison of names. Not a judgement: mailing services use their own domains.
    static func belongs(host: String, toSender sender: String) -> Bool {
        guard let at = sender.lastIndex(of: "@") else { return false }
        let domain = sender[sender.index(after: at)...].lowercased()
        return !domain.isEmpty && (host == domain || host.hasSuffix("." + domain) || domain.hasSuffix("." + host))
    }

    /// Nil when nothing may be done; `step` then says why.
    static func confirmation(_ item: UnsubscribeRequest) -> MailConfirmation? {
        let sender = printable(item.sender, limit: 254)
        func about(_ host: String) -> String {
            belongs(host: host, toSender: item.sender) ? ""
                : " \(host) does not belong to the sender's domain. Mailing services often do this."
        }
        switch step(item) {
        case .post(let url):
            let host = host(url)
            return MailConfirmation(
                question: "Send an unsubscribe request to \(host)?",
                detail: "Sender: \(sender). One request goes to \(host).\(about(host)) It tells the sender that your address is in use.",
                button: "Send request")
        case .openInBrowser(let url):
            let host = host(url)
            return MailConfirmation(
                question: "Open \(host) in your browser?",
                detail: "Sender: \(sender). The page is on \(host).\(about(host)) Opening it can tell the sender that your address is in use.",
                button: "Open page")
        case .compose:
            guard case .mail(let address, _, _) = item.method else { return nil }
            let domain = address.split(separator: "@").last.map { $0.lowercased() } ?? ""
            return MailConfirmation(
                question: "Prepare an unsubscribe mail to \(address)?",
                detail: "Sender: \(sender). The mail goes to \(address).\(about(domain)) You send it yourself. It tells the sender that your address is in use.",
                button: "Prepare mail")
        case .refused: return nil
        }
    }
}

// MARK: - The one request

struct MailUnsubscriber: Sendable {
    /// Address bytes of a host name. Empty when it could not be looked up.
    typealias Resolver = @Sendable (String) async -> [[UInt8]]

    let resolve: Resolver
    /// Only tests fill this, to answer requests without a network.
    private let protocols: Protocols
    private struct Protocols: @unchecked Sendable { let classes: [AnyClass] }

    init(resolve: @escaping Resolver, protocolClasses: [AnyClass] = []) {
        self.resolve = resolve
        protocols = Protocols(classes: protocolClasses)
    }

#if HEALTH_TEST
    /// Test builds never reach the network through the shared instance.
    static let shared = MailUnsubscriber(resolve: { _ in [] })
#else
    static let shared = MailUnsubscriber(resolve: { await MailUnsubscriber.systemResolve($0) })
#endif

    static func systemResolve(_ host: String) async -> [[UInt8]] {
        await Task.detached(priority: .userInitiated) {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &list) == 0 else { return [] }
            defer { freeaddrinfo(list) }
            var result: [[UInt8]] = []
            var next = list
            while let info = next?.pointee {
                if info.ai_family == AF_INET {
                    info.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { address in
                        withUnsafeBytes(of: address.pointee.sin_addr) { result.append(Array($0)) }
                    }
                } else if info.ai_family == AF_INET6 {
                    info.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { address in
                        withUnsafeBytes(of: address.pointee.sin6_addr) { result.append(Array($0)) }
                    }
                }
                next = info.ai_next
            }
            return result
        }.value
    }

    static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = Data(MailUnsubscribeRules.body.utf8)
        request.httpShouldHandleCookies = false
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(MailUnsubscribeRules.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        // Without this URLSession would send the languages of this Mac.
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        return request
    }

    func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 15
        if !protocols.classes.isEmpty { config.protocolClasses = protocols.classes }
        return config
    }

    /// Sends one request when every rule allows it. Call only after the person has confirmed.
    func send(_ item: UnsubscribeRequest) async -> MailUnsubscribeOutcome {
        let url: URL
        switch MailUnsubscribeRules.step(item) {
        case .post(let value): url = value
        case .refused(let reason): return .refused(reason)
        case .openInBrowser, .compose: return .refused(.noPostHeader)
        }
        let addresses = await resolve(MailUnsubscribeRules.host(url))
        guard !addresses.isEmpty else { return .refused(.unresolved) }
        // DNS filters answer with 0.0.0.0 or ::, which is no address at all.
        guard !addresses.allSatisfy({ $0.allSatisfy { $0 == 0 } }) else { return .refused(.blocked) }
        guard addresses.allSatisfy(MailUnsubscribeRules.isPublic) else { return .refused(.privateAddress) }
        return await post(Self.request(url))
    }

    /// The transport alone. `send` is the only caller in the app, after its checks.
    func post(_ request: URLRequest) async -> MailUnsubscribeOutcome {
        let post = OnePost()
        let session = URLSession(configuration: configuration(), delegate: post, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return await withCheckedContinuation { continuation in
            post.continuation = continuation
            session.dataTask(with: request).resume()
        }
    }

    static func outcome(status: Int) -> MailUnsubscribeOutcome {
        switch status {
        case 200..<300: return .accepted(status: status)
        case 300..<400: return .redirected(status: status)
        case 400..<500: return .rejected(status: status)
        case 500..<600: return .serverError(status: status)
        default: return .unexpected(status: status)
        }
    }

    /// Only errors that happen before anything could have been sent count as not sent.
    static func outcome(error: Error?) -> MailUnsubscribeOutcome {
        switch (error as? URLError)?.code {
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet, .secureConnectionFailed,
             .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRequired, .clientCertificateRejected,
             .appTransportSecurityRequiresSecureConnection, .dataNotAllowed, .internationalRoamingOff:
            return .notSent
        default: return .unknown
        }
    }
}

/// Takes the status and nothing else: redirects are refused and the body is never read.
private final class OnePost: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // Set before the task starts, then used only on the session's serial delegate queue.
    var continuation: CheckedContinuation<MailUnsubscribeOutcome, Never>?
    private var status: Int?

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        status = response.statusCode
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let server = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(server ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        continuation?.resume(returning: status.map(MailUnsubscriber.outcome(status:)) ?? MailUnsubscriber.outcome(error: error))
        continuation = nil
    }
}

// MARK: - Moving mails to Trash

struct MailMessageRef: Hashable, Sendable {
    /// The account's folder name, a UUID.
    var accountID: String
    var mailbox: [String]
    /// The file number, which Mail uses as the message's `id`.
    var number: Int
    /// The Message-ID header.
    var messageID: String
}

enum MailSkipReason: String, Sendable {
    case invalid, listedTwice, noAccount, noMailbox, noTrash, trashOff, trashErased, labelOnly, inTrash, notFound, different
    case refusedByMail, mailError, noAnswer, notTried

    var text: String {
        switch self {
        case .invalid: return "The information about this message is incomplete."
        case .listedTwice: return "Listed twice."
        case .noAccount: return "Mail has no account for this message, for example a mailbox kept only on this Mac."
        case .noMailbox: return "The mailbox was not found in Mail."
        case .noTrash: return "Mail shows no Trash for this account, so deleting could be final."
        case .trashOff: return "This account does not move deleted messages to Trash, so deleting would be final."
        case .trashErased: return "This account empties its Trash when Mail quits, so deleting would be final."
        case .labelOnly:
            return "Mail cannot reach the Trash of this Gmail account. It would only add a label, and the mail would stay in All Mail. "
                + "In Gmail on the web, open Settings, Labels, and turn on Show in IMAP for Trash (also called Bin). Then quit and reopen Mail."
        case .inTrash: return "Already in Trash or deleted."
        case .notFound: return "The message was not found in this mailbox."
        case .different: return "Another message is stored under this number now."
        case .refusedByMail: return "Mail did not move it."
        case .mailError: return "Mail reported an error before anything was done."
        case .noAnswer: return "Mail did not answer in time, before anything was done."
        case .notTried: return "Not tried."
        }
    }
}

enum MailMoveState: Equatable, Sendable {
    /// Gone from its mailbox and seen in Trash.
    case moved
    /// Mail took the request and it left the mailbox, but it was not seen in Trash.
    case accepted
    case skipped(MailSkipReason)
    case unknown

    var text: String {
        switch self {
        case .moved: return "Moved to Trash."
        case .accepted: return "Mail accepted the move. It could not be confirmed in Trash."
        case .skipped(let reason): return reason.text
        case .unknown: return "It is not known whether this was moved. Check in Mail."
        }
    }
}

enum MailMoveProblem: Equatable, Sendable {
    case permissionRefused, mailNotRunning, timedOut, couldNotRun, failed, stopped, notConfirmed

    var text: String {
        switch self {
        case .permissionRefused:
            return "macOS did not allow Folder Atlas to control Mail. You can allow it in System Settings, Privacy & Security, Automation."
        case .mailNotRunning: return "Mail is not open."
        case .timedOut: return "Mail did not answer in time."
        case .couldNotRun: return "The request to Mail could not be started."
        case .failed: return "The request to Mail ended with an error."
        case .stopped: return "Stopped."
        case .notConfirmed: return "Mail took the requests, but the mails still seem to be where they were. Folder Atlas stopped, so nothing more was tried."
        }
    }
}

struct MailMoveResult: Equatable, Sendable {
    let message: MailMessageRef
    var state: MailMoveState
}

struct MailMoveReport: Equatable, Sendable {
    var results: [MailMoveResult]
    var problem: MailMoveProblem?

    var moved: Int { results.filter { $0.state == .moved }.count }
    var accepted: Int { results.filter { $0.state == .accepted }.count }
    var unknown: Int { results.filter { $0.state == .unknown }.count }
    var skipped: Int { results.count - moved - accepted - unknown }

    var text: String {
        var parts = ["\(moved) moved to Trash"]
        if accepted > 0 { parts.append("\(accepted) accepted by Mail but not confirmed in Trash") }
        if skipped > 0 { parts.append("\(skipped) not moved") }
        if unknown > 0 { parts.append("\(unknown) unknown, check in Mail") }
        return parts.joined(separator: ", ") + "." + (problem.map { " " + $0.text } ?? "")
    }
}

/// Constant AppleScript. Mail data reaches it only as `argv`.
enum MailMoveScript {
    /// Every decision. It talks to Mail only through the handlers in `mail`, so a test can replace those.
    static let core = #"""
    -- What was looked up in this run. One run is one small group, so the Trash settings are read again for the next.
    property knownAccounts : {}
    property knownBoxes : {}

    on run argv
        if item 1 of argv is not "move" then error "unknown request"
        if not my mailRunning() then
            if item 2 of argv is not "yes" then return "notRunning"
        end if
        set wanted to {}
        set k to 3
        repeat while k is less than or equal to (count of argv)
            set partCount to (item (k + 3) of argv) as integer
            set parts to {}
            repeat with p from 1 to partCount
                set end of parts to item (k + 3 + p) of argv
            end repeat
            set end of wanted to {acct:item k of argv, num:(item (k + 1) of argv) as number, mid:item (k + 2) of argv, parts:parts}
            set k to k + 4 + partCount
        end repeat
        set states to {}
        repeat (count of wanted) times
            set end of states to "notTried"
        end repeat
        set waiting to {}
        repeat with i from 1 to count of wanted
            try
                set item i of states to my moveOne(item i of wanted, i, waiting)
            on error errorText number errorNumber
                if errorNumber is -1743 then
                    -- What was moved before this must still be reported.
                    if (count of waiting) is 0 then error errorText number errorNumber
                    set item i of states to "notAllowed"
                    exit repeat
                end if
                if errorNumber is -1712 then
                    set item i of states to "noAnswer"
                else
                    set item i of states to "mailError"
                    if errorNumber is -600 or errorNumber is -609 then exit repeat
                end if
            end try
            -- One line on the error stream per message, for the counter.
            log "."
            if item i of states is "noAnswer" or item i of states is "lost" then exit repeat
        end repeat
        repeat with entry in waiting
            set {i, theMessage, trashBoxes, mid, countBefore, complained} to contents of entry
            set state to "unknown"
            try
                if my isGone(theMessage) then
                    if not complained then
                        set state to "accepted"
                        if countBefore is not -1 then
                            if my trashCount(trashBoxes, mid) > countBefore then set state to "moved"
                        end if
                    end if
                else if complained then
                    set state to "refusedByMail"
                end if
            end try
            set item i of states to state
        end repeat
        set output to ""
        repeat with i from 1 to count of states
            set state to item i of states
            set output to output & i & " " & state & linefeed
        end repeat
        return output & "end"
    end run

    on moveOne(wish, i, waiting)
        set theAccount to my accountOf(acct of wish)
        if refusal of theAccount is not "" then return refusal of theAccount
        set trashBoxes to trashBoxes of theAccount
        if not gmailTrash of theAccount and (gmail of theAccount or my isGmailFolder(item 1 of parts of wish)) then return "labelOnly"
        set theBox to my boxOf(acct of wish, parts of wish)
        if theBox is {} then return "noMailbox"
        if (trashNames of theAccount) contains (item 2 of theBox) then return "inTrash"
        set found to my findMessage(item 1 of theBox, num of wish)
        if found is {} then return "notFound"
        set theMessage to item 1 of found
        if my isDeleted(theMessage) then return "inTrash"
        set countBefore to my trashCount(trashBoxes, mid of wish)
        if not my sameMessage(my messageIDOf(theMessage), mid of wish) then return "different"
        set complained to false
        try
            my deleteMessage(theMessage)
        on error errorText number errorNumber
            if errorNumber is -1743 then error errorText number errorNumber
            if errorNumber is -1712 or errorNumber is -600 or errorNumber is -609 then return "lost"
            set complained to true
        end try
        set end of waiting to {i, theMessage, trashBoxes, mid of wish, countBefore, complained}
        return "unknown"
    end moveOne

    on accountOf(accountID)
        repeat with entry in knownAccounts
            if acct of entry is accountID then return contents of entry
        end repeat
        set entry to {acct:accountID, refusal:"", trashBoxes:{}, trashNames:{}, gmail:false, gmailTrash:false}
        set values to my accountValues(accountID)
        if values is {} then
            set refusal of entry to "noAccount"
        else
            set {movesToTrash, emptiesOnQuit, daysKept} to values
            if movesToTrash is not true then
                set refusal of entry to "trashOff"
            else if emptiesOnQuit is not false or daysKept is 0 then
                set refusal of entry to "trashErased"
            else
                set boxes to my trashBoxesOf(accountID)
                if (count of boxes) is 0 then set refusal of entry to "noTrash"
                repeat with trashBox in boxes
                    set end of trashNames of entry to my mailboxName(contents of trashBox)
                    if my isGmailFolder(my containerName(contents of trashBox)) then set gmailTrash of entry to true
                end repeat
                set trashBoxes of entry to boxes
                set gmail of entry to my isGmail(accountID)
            end if
        end if
        set end of knownAccounts to entry
        return entry
    end accountOf

    -- Gmail's real Trash sits in this folder. Elsewhere it is a label, and "deleted" mail stays in All Mail.
    on isGmailFolder(folderName)
        return folderName is "[Gmail]" or folderName is "[Google Mail]"
    end isGmailFolder

    on boxOf(accountID, parts)
        considering case, diacriticals, hyphens, punctuation and white space
            repeat with entry in knownBoxes
                if acct of entry is accountID and parts of entry is parts then return found of entry
            end repeat
        end considering
        set theBox to my findMailbox(accountID, parts)
        if theBox is {} then return {}
        set found to {item 1 of theBox, my mailboxName(item 1 of theBox)}
        set end of knownBoxes to {acct:accountID, parts:parts, found:found}
        return found
    end boxOf

    on sameMessage(actual, expected)
        considering case, diacriticals, hyphens, punctuation and white space
            return actual is expected or actual is ("<" & expected & ">")
        end considering
    end sameMessage
    """#

    /// The only statements that touch Mail. Lists of zero or one item stand for "not found".
    static let mail = #"""
    on mailRunning()
        return application id "com.apple.mail" is running
    end mailRunning

    on accountValues(accountID)
        with timeout of 60 seconds
            tell application id "com.apple.mail"
                set matches to (every account whose id is accountID)
                if (count of matches) is 0 then return {}
                set theAccount to item 1 of matches
                return {move deleted messages to trash of theAccount, empty trash on quit of theAccount, empty trash frequency of theAccount}
            end tell
        end timeout
    end accountValues

    on trashBoxesOf(accountID)
        set matches to {}
        with timeout of 60 seconds
            tell application id "com.apple.mail"
                repeat with candidate in (every mailbox of trash mailbox)
                    try
                        if (id of account of candidate) is accountID then set end of matches to contents of candidate
                    end try
                end repeat
            end tell
        end timeout
        return matches
    end trashBoxesOf

    on isGmail(accountID)
        with timeout of 60 seconds
            tell application id "com.apple.mail"
                try
                    set serverName to server name of (first account whose id is accountID)
                    return serverName ends with "gmail.com" or serverName ends with "googlemail.com"
                on error errorText number errorNumber
                    -- Some kinds of account have no server name. No answer at all is something else.
                    if errorNumber is in {-1743, -1712, -600, -609} then error errorText number errorNumber
                    return false
                end try
            end tell
        end timeout
    end isGmail

    on containerName(theBox)
        with timeout of 60 seconds
            tell application id "com.apple.mail"
                try
                    set outer to name of container of theBox
                    if outer is missing value then return ""
                    return outer
                on error errorText number errorNumber
                    if errorNumber is in {-1743, -1712, -600, -609} then error errorText number errorNumber
                    return ""
                end try
            end tell
        end timeout
    end containerName

    on findMailbox(accountID, parts)
        with timeout of 60 seconds
            tell application id "com.apple.mail"
                set theAccount to first account whose id is accountID
                set theBox to a reference to mailbox (item 1 of parts) of theAccount
                if not (exists theBox) then return {}
                repeat with p from 2 to count of parts
                    set theBox to a reference to mailbox (item p of parts) of theBox
                    if not (exists theBox) then return {}
                end repeat
                return {theBox}
            end tell
        end timeout
    end findMailbox

    on mailboxName(theBox)
        with timeout of 60 seconds
            tell application id "com.apple.mail" to return name of theBox
        end timeout
    end mailboxName

    on findMessage(theBox, theNumber)
        with timeout of 60 seconds
            tell application id "com.apple.mail"
                try
                    set direct to a reference to «class mssg» id theNumber of theBox
                    if (id of direct) is theNumber then return {direct}
                end try
                set matches to (every message of theBox whose id is theNumber)
                if (count of matches) is not 1 then return {}
                return {a reference to (first message of theBox whose id is theNumber)}
            end tell
        end timeout
    end findMessage

    on isDeleted(theMessage)
        with timeout of 60 seconds
            tell application id "com.apple.mail" to return deleted status of theMessage
        end timeout
    end isDeleted

    on messageIDOf(theMessage)
        with timeout of 60 seconds
            tell application id "com.apple.mail" to return message id of theMessage
        end timeout
    end messageIDOf

    on trashCount(trashBoxes, mid)
        set total to 0
        try
            with timeout of 30 seconds
                tell application id "com.apple.mail"
                    repeat with trashBox in trashBoxes
                        set total to total + (count of (every message of (contents of trashBox) whose message id is mid))
                    end repeat
                end tell
            end timeout
        on error
            return -1
        end try
        return total
    end trashCount

    on deleteMessage(theMessage)
        with timeout of 60 seconds
            tell application id "com.apple.mail" to delete theMessage
        end timeout
    end deleteMessage

    on isGone(theMessage)
        with timeout of 60 seconds
            tell application id "com.apple.mail"
                if not (exists theMessage) then return true
                return deleted status of theMessage
            end tell
        end timeout
    end isGone
    """#

    static let text = core + "\n\n" + mail
}

struct MailMover: Sendable {
    /// The second value takes the number of messages handled so far in this call.
    typealias Runner = @Sendable (CommandInvocation, @escaping @Sendable (Int) -> Void) async -> CommandResult

    /// Small, so that Stop acts soon, Trash settings are read again often, and a Mac that sleeps loses little.
    static let chunkSize = 25
    static let trashNames: Set<String> = ["trash", "deleted messages", "deleted items", "bin", "deleted", "papierkorb",
                                          "gelöschte elemente", "gelöschte objekte", "corbeille", "papelera"]

    let run: Runner
    let mailIsRunning: @Sendable () -> Bool

#if HEALTH_TEST
    /// Test builds never send an Apple event through the shared instance.
    static let shared = MailMover(run: { _, _ in .couldNotLaunch }, mailIsRunning: { false })
#else
    static let shared = MailMover(
        run: { await SystemCommand.run($0, timeout: .seconds(600), onErrorLines: $1) },
        mailIsRunning: { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty })
#endif

    static func normalized(_ messageID: String) -> String {
        var text = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<"), text.hasSuffix(">") { text = String(text.dropFirst().dropLast()) }
        return text
    }

    /// Why a message is never sent to Mail at all.
    static func refusal(_ message: MailMessageRef) -> MailSkipReason? {
        let values = message.mailbox + [message.messageID]
        guard UUID(uuidString: message.accountID) != nil, message.number > 0, !message.mailbox.isEmpty,
              message.mailbox.count <= 32, !message.mailbox.contains(""), !normalized(message.messageID).isEmpty,
              !values.contains(where: { $0.utf8.contains(0) || $0.utf8.count > 1000 }) else { return .invalid }
        if message.mailbox.contains(where: { trashNames.contains($0.lowercased()) }) { return .inTrash }
        return nil
    }

    static func invocation(_ messages: [MailMessageRef], mayStartMail: Bool) -> CommandInvocation {
        var arguments = ["-e", MailMoveScript.text, "move", mayStartMail ? "yes" : "no"]
        for message in messages {
            arguments += [message.accountID, String(message.number), normalized(message.messageID), String(message.mailbox.count)]
            arguments += message.mailbox
        }
        return CommandInvocation(tool: "/usr/bin/osascript", arguments: arguments)
    }

    func confirmation(count: Int) -> MailConfirmation {
        let what = count == 1 ? "1 mail" : "\(count) mails"
        var detail = "Apple Mail moves \(count == 1 ? "it" : "them") to the Trash of the account. Folder Atlas never empties Trash, "
            + "but your mail account or provider may erase old Trash by itself."
        if !mailIsRunning() { detail += " Mail is not open and will be opened." }
        detail += " macOS may ask whether Folder Atlas may control Mail."
        return MailConfirmation(question: "Move \(what) to Trash?", detail: detail, button: "Move \(what)")
    }

    /// Call only after the person has confirmed. `mayStartMail` is true only when they were told Mail will open.
    /// `progress` runs with the number handled, for each message and after each chunk. Returning false after a
    /// chunk stops before the next one. A chunk in which Mail took requests but nothing moved also ends it.
    /// Cancelling the task also stops between chunks, never inside one.
    func move(_ messages: [MailMessageRef], mayStartMail: Bool,
              progress: @Sendable (_ done: Int, _ total: Int) async -> Bool = { _, _ in true }) async -> MailMoveReport {
        var report = MailMoveReport(results: messages.map { MailMoveResult(message: $0, state: .skipped(.notTried)) })
        var seen: Set<MailMessageRef> = []
        var wanted: [Int] = []
        for (index, message) in messages.enumerated() {
            if let reason = Self.refusal(message) { report.results[index].state = .skipped(reason) }
            else if !seen.insert(message).inserted { report.results[index].state = .skipped(.listedTwice) }
            else { wanted.append(index) }
        }
        if wanted.isEmpty { return report }
        if !mayStartMail && !mailIsRunning() {
            report.problem = .mailNotRunning
            return report
        }
        var done = messages.count - wanted.count
        for start in stride(from: 0, to: wanted.count, by: Self.chunkSize) {
            if Task.isCancelled {
                report.problem = .stopped
                break
            }
            let chunk = Array(wanted[start..<min(start + Self.chunkSize, wanted.count)])
            let invocation = Self.invocation(chunk.map { messages[$0] }, mayStartMail: mayStartMail)
            // Its own task, so cancelling does not end the tool in the middle of a chunk.
            let (ticks, feed) = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .bufferingNewest(1))
            let work = Task { [run] in
                let result = await run(invocation) { feed.yield($0) }
                feed.finish()
                return result
            }
            for await handled in ticks { _ = await progress(done + min(handled, chunk.count), messages.count) }
            let result = await work.value
            let (states, problem) = Self.read(result, count: chunk.count)
            for (position, index) in chunk.enumerated() { report.results[index].state = states[position] }
            done += chunk.count
            if let problem {
                report.problem = problem
                break
            }
            if states.contains(.unknown), !states.contains(.moved), !states.contains(.accepted) {
                report.problem = .notConfirmed
                break
            }
            if !(await progress(done, messages.count)) {
                if start + Self.chunkSize < wanted.count { report.problem = .stopped }
                break
            }
        }
        return report
    }

    /// Anything unclear after the script may have started counts as unknown, never as moved or untouched.
    static func read(_ result: CommandResult, count: Int) -> ([MailMoveState], MailMoveProblem?) {
        func all(_ state: MailMoveState) -> [MailMoveState] { Array(repeating: state, count: count) }
        switch result {
        case .couldNotLaunch: return (all(.skipped(.notTried)), .couldNotRun)
        case .timedOut: return (all(.unknown), .timedOut)
        case .cancelled, .passwordCancelled: return (all(.unknown), .stopped)
        case .exited(let status, let output):
            guard status == 0 else {
                let error = output.errorText.trimmingCharacters(in: .whitespacesAndNewlines)
                if error.hasSuffix("(-1743)") { return (all(.skipped(.notTried)), .permissionRefused) }
                if error.hasSuffix("(-1712)") { return (all(.unknown), .timedOut) }
                if error.hasSuffix("(-600)") { return (all(.unknown), .mailNotRunning) }
                return (all(.unknown), .failed)
            }
            let lines = output.text.split(separator: "\n").map(String.init)
            if lines == ["notRunning"] { return (all(.skipped(.notTried)), .mailNotRunning) }
            guard !output.truncated, lines.count == count + 1, lines.last == "end" else { return (all(.unknown), .failed) }
            var states: [MailMoveState] = []
            var problem: MailMoveProblem?
            for (index, line) in lines.dropLast().enumerated() {
                let parts = line.split(separator: " ")
                guard parts.count == 2, Int(parts[0]) == index + 1 else { return (all(.unknown), .failed) }
                let code = String(parts[1])
                if code == "moved" { states.append(.moved) }
                else if code == "accepted" { states.append(.accepted) }
                else if code == "lost" {
                    states.append(.unknown)
                    problem = .timedOut
                } else if code == "notAllowed" {
                    states.append(.skipped(.notTried))
                    problem = .permissionRefused
                } else if let reason = MailSkipReason(rawValue: code) {
                    states.append(.skipped(reason))
                    if reason == .noAnswer { problem = .timedOut }
                    if reason == .notTried && problem == nil { problem = .failed }
                } else { states.append(.unknown) }
            }
            return (states, problem)
        }
    }
}
