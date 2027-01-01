// sources: MailActions.swift SystemCommand.swift
import AppKit

#if !HEALTH_TEST
#error("Build with -D HEALTH_TEST, so the shared instances cannot reach this Mac or the network")
#endif

func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

// MARK: - A pretend server

struct Reply: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var error: URLError.Code?
}

struct Seen: Sendable {
    var url: URL
    var method: String
    var headers: [String: String]
    var body: String
    var handlesCookies: Bool
}

final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var replies = Reply()
    private var seen: [Seen] = []
    func reset(_ reply: Reply) { lock.withLock { replies = reply; seen = [] } }
    func add(_ value: Seen) -> Reply { lock.withLock { seen.append(value); return replies } }
    var requests: [Seen] { lock.withLock { seen } }
}
let server = Box()

final class FakeServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[0..<count]) }
            stream.close()
        }
        let reply = server.add(Seen(url: request.url!, method: request.httpMethod ?? "",
                                    headers: request.allHTTPHeaderFields ?? [:],
                                    body: String(decoding: body, as: UTF8.self), handlesCookies: request.httpShouldHandleCookies))
        if let code = reply.error { client?.urlProtocol(self, didFailWithError: URLError(code)); return }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: reply.headers)!
        if let location = reply.headers["Location"] {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: location)!), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 65, count: 200_000))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// A listener on this Mac's loopback only, to see the bytes URLSession really sends.
final class Loopback: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [String] = []
    let port: UInt16
    var requests: [String] { lock.withLock { received } }

    init() {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        expect(bound, "loopback listener")
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { return }
                var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
                while !String(decoding: data, as: UTF8.self).contains(MailUnsubscribeRules.body) {
                    let count = read(client, &buffer, buffer.count)
                    if count <= 0 { break }
                    data.append(contentsOf: buffer[0..<count])
                }
                lock.withLock { received.append(String(decoding: data, as: UTF8.self)) }
                let reply = "HTTP/1.1 302 Found\r\nLocation: /again\r\nSet-Cookie: id=1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = reply.withCString { write(client, $0, strlen($0)) }
                close(client)
            }
        }
    }
}

// MARK: - A pretend Mail

/// Replaces only the handlers that talk to Mail. The script's own decisions run unchanged.
/// The account's last digit and the message number choose what happens.
let fakeMail = #"""
property removed : {}
property gone : {}
property asked : {}
property oddID : "q\"uote\\back" & linefeed & "line 😀@example.test"

on mailRunning()
    return true
end mailRunning

on accountValues(accountID)
    -- A second look in the same run would show as "no account".
    if asked contains accountID then return {}
    set end of asked to accountID
    if accountID ends with "8" or accountID ends with "9" then return {true, false, -1}
    if accountID ends with "1" then return {true, false, -1}
    if accountID ends with "2" then return {false, false, -1}
    if accountID ends with "3" then return {true, true, -1}
    if accountID ends with "4" then return {true, false, 0}
    if accountID ends with "5" then return {true, false, 30}
    if accountID ends with "6" then error "Not authorized to send Apple events to Mail." number -1743
    return {}
end accountValues

on trashBoxesOf(accountID)
    if accountID ends with "5" then return {}
    if accountID ends with "8" then return {{boxName:"Deleted Messages", outer:""}}
    return {{boxName:"Gone Things", outer:"[Gmail]"}}
end trashBoxesOf

on isGmail(accountID)
    return accountID ends with "8" or accountID ends with "9"
end isGmail

on containerName(theBox)
    return outer of theBox
end containerName

on findMailbox(accountID, parts)
    if item -1 of parts is "Missing" then return {}
    return {{boxName:item -1 of parts}}
end findMailbox

on mailboxName(theBox)
    return boxName of theBox
end mailboxName

on findMessage(theBox, theNumber)
    if theNumber is 404 then return {}
    if theNumber is 502 then error "timed out" number -1712
    return {{num:theNumber}}
end findMessage

on isDeleted(theMessage)
    return num of theMessage is 600
end isDeleted

on idFor(n)
    if n is 401 then return "other@example.test"
    if n is 402 then return "M402@example.test"
    if n is 900 then return oddID
    return "m" & n & "@example.test"
end idFor

on messageIDOf(theMessage)
    return my idFor(num of theMessage)
end messageIDOf

on trashCount(trashBoxes, mid)
    set total to 0
    repeat with entry in removed
        if (contents of entry) is mid then set total to total + 1
    end repeat
    return total
end trashCount

on deleteMessage(theMessage)
    set n to num of theMessage
    if n is 500 then error "no" number -10000
    if n is 501 then error "timed out" number -1712
    if n is 702 then return
    set end of gone to n
    if n is not 701 then set end of removed to my idFor(n)
end deleteMessage

on isGone(theMessage)
    return gone contains (num of theMessage)
end isGone
"""#

final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [CommandInvocation] = []
    func add(_ value: CommandInvocation) { lock.withLock { list.append(value) } }
    var all: [CommandInvocation] { lock.withLock { list } }
}

/// Runs the real decisions of the script against the pretend Mail. No Apple event leaves osascript.
func pretend(_ calls: Calls) -> MailMover.Runner {
    { invocation, handled in
        calls.add(invocation)
        expect(invocation.tool == "/usr/bin/osascript" && invocation.arguments[0] == "-e"
               && invocation.arguments[1] == MailMoveScript.text, "fixed script")
        var arguments = invocation.arguments
        arguments[1] = MailMoveScript.core + "\n" + fakeMail
        expect(!arguments[1].contains("com.apple.mail"), "the pretend script never names Mail")
        return await SystemCommand.run(CommandInvocation(tool: invocation.tool, arguments: arguments), timeout: .seconds(15),
                                       onErrorLines: handled)
    }
}

func account(_ digit: Int) -> String { "00000000-0000-0000-0000-00000000000\(digit)" }
func message(_ number: Int, account digit: Int = 1, box: [String] = ["INBOX"], id: String? = nil) -> MailMessageRef {
    MailMessageRef(accountID: account(digit), mailbox: box, number: number, messageID: id ?? "<m\(number)@example.test>")
}

extension MailMessageRef {
    func at(box: String) -> MailMessageRef {
        var copy = self
        copy.mailbox = [box]
        return copy
    }
}

// MARK: - Checks

enum Checks {
    static func link(_ text: String) -> URL { URL(string: text)! }

    static func request(_ url: String, post: Bool = true, junk: Bool = false, sender: String = "news@shop.example.com") -> UnsubscribeRequest {
        UnsubscribeRequest(sender: sender, method: .oneClick(link(url)), hasPostHeader: post, seenOnlyInJunk: junk)
    }

    static func refusals() {
        func refused(_ url: String, _ reason: MailUnsubscribeRefusal, line: UInt = #line) {
            let step = MailUnsubscribeRules.step(request(url))
            expect(step == .refused(reason), "\(url) gave \(step)", line: line)
        }
        refused("http://shop.example.com/u", .notHTTPS)
        refused("ftp://shop.example.com/u", .notHTTPS)
        refused("https://name:secret@shop.example.com/u", .userInfo)
        refused("https://name@shop.example.com/u", .userInfo)
        refused("https:///u", .noHost)
        for url in ["https://127.0.0.1/u", "https://10.1.2.3/u", "https://8.8.8.8/u", "https://[::1]/u", "https://[2001:4860::1]/u",
                    "https://2130706433/u", "https://0x7f.0.0.1/u", "https://127.1/u"] { refused(url, .ipAddress) }
        for url in ["https://localhost/u", "https://LocalHost./u", "https://printer.local/u", "https://db.internal/u",
                    "https://a.localhost/u", "https://nas.home.arpa/u"] { refused(url, .localName) }
        refused("https://intranet/u", .singleLabel)
        refused("https://shop.example.com:8443/u", .port)
        expect(MailUnsubscribeRules.step(request("https://shop.example.com:443/u")) == .post(link("https://shop.example.com:443/u")), "443")
        expect(MailUnsubscribeRules.step(request("https://shop.example.com/u", post: false)) == .refused(.noPostHeader), "no header")
        let junk: [UnsubscribeMethod] = [.oneClick(link("https://shop.example.com/u")), .web(link("https://shop.example.com/u")),
                                         .mail(address: "off@shop.example.com", subject: "s", body: "")]
        for method in junk {
            let item = UnsubscribeRequest(sender: "x@shop.example.com", method: method, hasPostHeader: true, seenOnlyInJunk: true)
            expect(MailUnsubscribeRules.step(item) == .refused(.junkOnly), "junk")
            expect(MailUnsubscribeRules.confirmation(item) == nil, "junk has no button")
        }
        for url in ["file:///etc/hosts", "javascript:alert(1)", "https://192.168.0.1/", "https://router.local/"] {
            let item = UnsubscribeRequest(sender: "x@shop.example.com", method: .web(link(url)), seenOnlyInJunk: false)
            guard case .refused = MailUnsubscribeRules.step(item) else { expect(false, "web \(url)"); return }
        }
        let page = link("https://shop.example.com/prefs?u=1")
        expect(MailUnsubscribeRules.step(UnsubscribeRequest(sender: "x@shop.example.com", method: .web(page), seenOnlyInJunk: false))
               == .openInBrowser(page), "web passes through")
        for address in [["10.0.0.1"], ["127.0.0.1"], ["169.254.1.1"], ["172.20.0.1"], ["192.168.1.1"], ["100.64.0.1"], ["0.0.0.0"],
                        ["224.0.0.1"], ["::1"], ["::"], ["fe80::1"], ["fd00::1"], ["::ffff:192.168.1.1"], ["64:ff9b::a00:1"]].flatMap({ $0 }) {
            expect(!MailUnsubscribeRules.isPublic(bytes(address)), "private \(address)")
        }
        for address in ["93.184.216.34", "2606:4700::1", "::ffff:8.8.8.8", "64:ff9b::808:808"] {
            expect(MailUnsubscribeRules.isPublic(bytes(address)), "public \(address)")
        }
    }

    static func bytes(_ text: String) -> [UInt8] {
        var four = in_addr(), six = in6_addr()
        if inet_pton(AF_INET, text, &four) == 1 { return withUnsafeBytes(of: four) { Array($0) } }
        expect(inet_pton(AF_INET6, text, &six) == 1, "address \(text)")
        return withUnsafeBytes(of: six) { Array($0) }
    }

    static func requests() async {
        let open: MailUnsubscriber.Resolver = { _ in [[93, 184, 216, 34]] }
        let sender = MailUnsubscriber(resolve: open, protocolClasses: [FakeServer.self])
        let item = request("https://shop.example.com/u?id=abc")
        func send(_ reply: Reply) async -> MailUnsubscribeOutcome {
            server.reset(reply)
            return await sender.send(item)
        }

        var outcome = await send(Reply(status: 200, headers: ["Set-Cookie": "session=1; Path=/"]))
        expect(outcome == .accepted(status: 200) && outcome.text.contains("not proof") && !outcome.offersBrowser, "2xx")
        expect(server.requests.count == 1, "one request")
        let seen = server.requests[0]
        expect(seen.method == "POST" && seen.url.absoluteString == "https://shop.example.com/u?id=abc", "POST to the link")
        expect(seen.body == "List-Unsubscribe=One-Click", "body \(seen.body)")
        expect(seen.headers["Content-Type"] == "application/x-www-form-urlencoded", "content type")
        expect(seen.headers["User-Agent"] == "Mozilla/5.0" && seen.headers["Accept-Language"] == "en", "neutral")
        expect(!seen.handlesCookies && !seen.headers.keys.contains { ["cookie", "referer", "authorization"].contains($0.lowercased()) },
               "no cookie, referrer or login")
        outcome = await send(Reply(status: 204))
        expect(outcome == .accepted(status: 204) && server.requests[0].headers["Cookie"] == nil, "no cookie on the next request")

        let config = sender.configuration()
        expect(config.httpCookieStorage == nil && config.urlCredentialStorage == nil && config.urlCache == nil
               && !config.httpShouldSetCookies && config.timeoutIntervalForRequest == 15
               && config.timeoutIntervalForResource == 15, "session settings")

        for status in [301, 302, 303, 307, 308] {
            outcome = await send(Reply(status: status, headers: ["Location": "https://elsewhere.example.net/x"]))
            expect(outcome == .redirected(status: status) && outcome.offersBrowser, "redirect \(status) gave \(outcome)")
            expect(server.requests.count == 1, "redirect not followed")
        }
        for (status, wanted) in [(404, MailUnsubscribeOutcome.rejected(status: 404)), (401, .rejected(status: 401)),
                                 (500, .serverError(status: 500)), (503, .serverError(status: 503))] {
            outcome = await send(Reply(status: status))
            expect(outcome == wanted && outcome.offersBrowser && server.requests.count == 1, "status \(status) gave \(outcome)")
        }
        outcome = await send(Reply(error: .timedOut))
        expect(outcome == .unknown && server.requests.count == 1, "timeout is unknown, sent once")
        outcome = await send(Reply(error: .networkConnectionLost))
        expect(outcome == .unknown && server.requests.count == 1, "lost connection is unknown, sent once")
        outcome = await send(Reply(error: .cannotConnectToHost))
        expect(outcome == .notSent && server.requests.count == 1, "not sent")

        server.reset(Reply())
        for (addresses, wanted) in [([[10, 0, 0, 1]], MailUnsubscribeRefusal.privateAddress),
                                    ([[0, 0, 0, 0], [UInt8](repeating: 0, count: 16)], .blocked), ([[0, 0, 0, 0]], .blocked),
                                    ([[0, 0, 0, 0], [93, 184, 216, 34]], .privateAddress), ([[0, 0, 0, 1]], .privateAddress),
                                    ([[93, 184, 216, 34], [127, 0, 0, 1]], .privateAddress), ([], .unresolved)] as [([[UInt8]], MailUnsubscribeRefusal)] {
            let other = MailUnsubscriber(resolve: { _ in addresses }, protocolClasses: [FakeServer.self])
            let result = await other.send(item)
            expect(result == .refused(wanted), "resolver \(addresses)")
        }
        outcome = await sender.send(request("http://shop.example.com/u"))
        expect(outcome == .refused(.notHTTPS), "http is never posted")
        outcome = await sender.send(request("https://shop.example.com/u", junk: true))
        expect(outcome == .refused(.junkOnly), "junk is never posted")
        outcome = await MailUnsubscriber.shared.send(item)
        expect(outcome == .refused(.unresolved), "shared instance is inert in tests")
        expect(server.requests.isEmpty, "nothing sent for refusals")

        // The real bytes, over loopback.
        let listener = Loopback()
        let plain = MailUnsubscriber(resolve: open)
        let local = MailUnsubscriber.request(link("http://127.0.0.1:\(listener.port)/u"))
        for _ in 0..<2 {
            outcome = await plain.post(local)
            expect(outcome == .redirected(status: 302), "loopback gave \(outcome)")
        }
        expect(listener.requests.count == 2, "one request per send, redirect not followed")
        for wire in listener.requests {
            let lower = wire.lowercased()
            expect(wire.hasPrefix("POST /u HTTP/1.1\r\n") && wire.hasSuffix("\r\n\r\nList-Unsubscribe=One-Click"), "wire line and body")
            expect(lower.contains("user-agent: mozilla/5.0\r\n") && lower.contains("accept-language: en\r\n"), "wire headers")
            expect(!lower.contains("cookie:") && !lower.contains("referer:") && !lower.contains("authorization:"), "wire carries nothing else")
        }
    }

    static func wording() {
        let other = MailUnsubscribeRules.confirmation(request("https://click.mailer.example.net/u"))!
        expect(other.question.contains("click.mailer.example.net") && other.detail.contains("news@shop.example.com")
               && other.detail.contains("does not belong") && other.detail.contains("address is in use"), other.detail)
        let own = MailUnsubscribeRules.confirmation(request("https://example.com/u"))!
        expect(!own.detail.contains("does not belong"), "parent domain is the same sender")
        expect(!MailUnsubscribeRules.belongs(host: "badexample.com", toSender: "a@example.com"), "suffix is not enough")
        let turned = MailUnsubscribeRules.confirmation(request("https://example.com/u", sender: "a\u{202E}\n@example.com"))!
        expect(!turned.detail.contains("\u{202E}") && !turned.detail.contains("\n"), "sender is cleaned")
    }

    static func mailto() {
        let url = MailUnsubscribeRules.mailto(address: "off+a1@list.example.com",
                                              subject: "stop\r\nBcc: x@evil.test&cc=y@evil.test?#%0A \"q\" 😀",
                                              body: "line one\nBcc: z@evil.test\r\n&attach=/etc/hosts")!.absoluteString
        expect(url.hasPrefix("mailto:off%2Ba1@list.example.com?subject=stop"), url)
        expect(!url.contains("\r") && !url.contains("\n") && url.filter { $0 == "?" }.count == 1
               && url.filter { $0 == "&" }.count == 1, "only two fields: \(url)")
        let parts = URLComponents(string: url)!
        expect(parts.queryItems?.map(\.name) == ["subject", "body"], "names")
        expect(parts.queryItems?[0].value == "stop  Bcc: x@evil.test&cc=y@evil.test?#%0A \"q\" 😀", "subject is one line")
        expect(parts.queryItems?[1].value == "line one\r\nBcc: z@evil.test\r\n&attach=/etc/hosts", "body stays body")
        for address in ["a@b.test,c@d.test", "a@b.test?cc=x@y.test", "a@b.test\r\nBcc:x@y.test", "a b@c.test", "<a@b.test>", "a@b", "@b.test", "a@@b.test"] {
            expect(MailUnsubscribeRules.mailto(address: address, subject: "", body: "") == nil, "address \(address)")
        }
        expect(MailUnsubscribeRules.mailto(address: "a@b.test", subject: "", body: "")?.absoluteString == "mailto:a@b.test", "bare")
    }

    static func arguments() async {
        let odd = "q\"uote\\back\nline 😀@example.test"
        let names = ["[Gmail]", "All \"Mail\" \\ \n 📬", "-e"]
        let wanted = message(900, box: names, id: "<\(odd)>")
        let calls = Calls()
        let report = await MailMover(run: pretend(calls), mailIsRunning: { true }).move([wanted], mayStartMail: false)
        expect(calls.all.count == 1, "one call")
        expect(Array(calls.all[0].arguments.dropFirst(2)) == ["move", "no", account(1), "900", odd, "3"] + names, "argument array")
        for value in [odd, names[1], account(1), "example.test"] {
            expect(!MailMoveScript.text.contains(value), "data is never in the script")
        }
        // Moved only if the id arrived in the script character for character.
        expect(report.results[0].state == .moved, "odd id arrives unchanged: \(report.results[0].state)")
        let near = await MailMover(run: pretend(Calls()), mailIsRunning: { true })
            .move([message(900, id: odd.replacingOccurrences(of: "\\", with: "/"))], mayStartMail: false)
        expect(near.results[0].state == .skipped(.different), "one other character")
    }

    static func decisions() async {
        let list: [(MailMessageRef, MailMoveState)] = [
            (message(1), .moved),
            (message(1), .skipped(.listedTwice)),
            (message(401, id: "m401@example.test"), .skipped(.different)),
            (message(402, id: "m402@example.test"), .skipped(.different)),
            (message(2, account: 2), .skipped(.trashOff)),
            (message(3, account: 3), .skipped(.trashErased)),
            (message(4, account: 4), .skipped(.trashErased)),
            (message(5, account: 5), .skipped(.noTrash)),
            (message(7, account: 7), .skipped(.noAccount)),
            (message(8, box: ["Missing"]), .skipped(.noMailbox)),
            (message(30, account: 8), .skipped(.labelOnly)),
            (message(31, account: 8, box: ["[Gmail]", "All Mail"]), .skipped(.labelOnly)),
            (message(32, account: 9, box: ["[Gmail]", "All Mail"]), .moved),
            (message(9, box: ["Gone Things"]), .skipped(.inTrash)),
            (message(10, box: ["Trash"]), .skipped(.inTrash)),
            (message(11, box: ["[Gmail]", "Bin"]), .skipped(.inTrash)),
            (message(600), .skipped(.inTrash)),
            (message(404), .skipped(.notFound)),
            (message(500), .skipped(.refusedByMail)),
            (message(701), .accepted),
            (message(702), .unknown),
            (message(0), .skipped(.invalid)),
            (MailMessageRef(accountID: "x\" & quit", mailbox: ["INBOX"], number: 12, messageID: "a@b"), .skipped(.invalid)),
            (message(13, id: "<>"), .skipped(.invalid)),
            (message(14, box: []), .skipped(.invalid)),
            (message(15), .moved),
        ]
        let calls = Calls()
        let report = await MailMover(run: pretend(calls), mailIsRunning: { true }).move(list.map(\.0), mayStartMail: false)
        for (result, (ref, state)) in zip(report.results, list) {
            expect(result.message == ref && result.state == state, "\(ref.number) gave \(result.state), wanted \(state)")
        }
        expect(report.moved == 3 && report.accepted == 1 && report.unknown == 1 && report.skipped == 21, report.text)
        expect(report.moved + report.accepted + report.unknown + report.skipped == list.count && report.problem == nil, "adds up")
        expect(!calls.all[0].arguments.contains("m10@example.test"), "a Trash mailbox is not even sent")

        func run(_ refs: [MailMessageRef]) async -> MailMoveReport {
            await MailMover(run: pretend(Calls()), mailIsRunning: { true }).move(refs, mayStartMail: false)
        }
        var other = await run([message(20, account: 6), message(21)])
        expect(other.problem == .permissionRefused && other.results.allSatisfy { $0.state == .skipped(.notTried) }, "refused: \(other.text)")
        other = await run([message(25), message(20, account: 6), message(26)])
        expect(other.results.map(\.state) == [.moved, .skipped(.notTried), .skipped(.notTried)] && other.problem == .permissionRefused,
               "permission lost after a move: \(other.text)")
        other = await run([message(22), message(501), message(23)])
        expect(other.results.map(\.state) == [.moved, .unknown, .skipped(.notTried)] && other.problem == .timedOut, "delete timeout: \(other.text)")
        other = await run([message(502), message(24)])
        expect(other.results.map(\.state) == [.skipped(.noAnswer), .skipped(.notTried)] && other.problem == .timedOut, "lookup timeout")
    }

    static func chunks() async {
        let many = (1...51).map { message($0) }
        var calls = Calls()
        let progress = Calls()
        var report = await MailMover(run: pretend(calls), mailIsRunning: { true }).move(many, mayStartMail: false) { done, total in
            progress.add(CommandInvocation(tool: "\(done)", arguments: ["\(total)"]))
            return true
        }
        expect(calls.all.count == 3 && report.moved == 51 && report.problem == nil, "three chunks: \(report.text)")
        let seen = progress.all.compactMap { Int($0.tool) }
        expect(seen == seen.sorted() && seen.last == 51 && seen.contains(25) && seen.contains(50), "progress \(seen)")
        expect(calls.all[2].arguments.count == calls.all[2].arguments.prefix(4).count + 5, "the last chunk holds one message")

        // Each message is reported while the call still runs.
        let live = Calls()
        report = await MailMover(run: { invocation, handled in
            for n in 1...3 {
                handled(n)
                try? await Task.sleep(for: .milliseconds(40))
            }
            expect(live.all.count == 3, "no word before the end")
            return .exited(status: 0, output: CommandOutput(stdout: Data("1 moved\n2 moved\n3 moved\nend\n".utf8)))
        }, mailIsRunning: { true }).move((1...3).map { message($0) }, mayStartMail: false) { done, _ in
            live.add(CommandInvocation(tool: "\(done)", arguments: []))
            return true
        }
        expect(live.all.map(\.tool) == ["1", "2", "3", "3"] && report.moved == 3, "live \(live.all.map(\.tool))")

        // Mail says yes but nothing leaves its mailbox: the next chunk is never sent.
        calls = Calls()
        let stuck = (0..<40).map { message(702, id: "<m702@example.test>").at(box: "Box \($0)") }
        report = await MailMover(run: pretend(calls), mailIsRunning: { true }).move(stuck, mayStartMail: false)
        expect(calls.all.count == 1 && report.unknown == 25 && report.skipped == 15 && report.problem == .notConfirmed,
               "went on without a confirmed move: \(calls.all.count) \(report.text)")

        calls = Calls()
        report = await MailMover(run: pretend(calls), mailIsRunning: { true }).move(many, mayStartMail: false) { _, _ in false }
        expect(calls.all.count == 1 && report.moved == 25 && report.skipped == 26 && report.problem == .stopped, "stop: \(report.text)")

        calls = Calls()
        let mover = MailMover(run: pretend(calls), mailIsRunning: { true })
        report = await Task {
            await mover.move(many, mayStartMail: false) { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }.value
        expect(calls.all.count == 1 && report.moved == 25 && report.problem == .stopped, "cancel: \(report.text)")
    }

    static func tool() async {
        let one = [message(1), message(2)]
        func output(_ status: Int32, _ out: String = "", _ error: String = "") -> CommandResult {
            .exited(status: status, output: CommandOutput(stdout: Data(out.utf8), stderr: Data(error.utf8)))
        }
        func run(_ result: CommandResult) async -> MailMoveReport {
            await MailMover(run: { _, _ in result }, mailIsRunning: { true }).move(one, mayStartMail: false)
        }
        for (result, state, problem) in [
            (output(1, "", "execution error: no (-1743)\n"), MailMoveState.skipped(.notTried), MailMoveProblem.permissionRefused),
            (output(1, "", "execution error: AppleEvent timed out. (-1712)\n"), .unknown, .timedOut),
            (output(1, "", "execution error: other (-10000)\n"), .unknown, .failed),
            (.timedOut, .unknown, .timedOut),
            (.couldNotLaunch, .skipped(.notTried), .couldNotRun),
            (output(0, "1 moved\n"), .unknown, .failed),
            (output(0, "1 moved\n1 moved\nend\n"), .unknown, .failed),
            (output(0, "notRunning\n"), .skipped(.notTried), .mailNotRunning),
        ] {
            let report = await run(result)
            expect(report.results.map(\.state) == [state, state] && report.problem == problem, "\(result) gave \(report.text)")
        }
        let calls = Calls()
        let closed = MailMover(run: pretend(calls), mailIsRunning: { false })
        let report = await closed.move(one, mayStartMail: false)
        expect(calls.all.isEmpty && report.problem == .mailNotRunning && report.skipped == 2, "Mail is not started unasked")
        expect(closed.confirmation(count: 2).detail.contains("will be opened"), "the person is told first")
        expect(!MailMover(run: pretend(calls), mailIsRunning: { true }).confirmation(count: 1).detail.contains("will be opened"), "open")
        expect(MailMover.invocation(one, mayStartMail: true).arguments[3] == "yes", "may start")
        let inert = await MailMover.shared.move(one, mayStartMail: true)
        expect(inert.problem == .couldNotRun && inert.skipped == 2, "shared instance is inert in tests")
    }

    /// Compiles the real script, Mail words included, without running it.
    static func compiles() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mail-actions-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("move.applescript")
        try? MailMoveScript.text.write(to: source, atomically: true, encoding: .utf8)
        let before = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty
        let result = await SystemCommand.run(CommandInvocation(tool: "/usr/bin/osacompile", arguments: [
            "-o", folder.appendingPathComponent("move.scpt").path, source.path]), timeout: .seconds(15))
        if case .exited(let status, let output) = result, status != 0 { print(output.errorText) }
        expect(result.succeeded, "the script compiles")
        let after = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty
        expect(before || !after, "compiling did not open Mail")
    }
}

@main struct MailActionsCheck {
    static func main() async {
        Checks.refusals()
        Checks.wording()
        Checks.mailto()
        await Checks.requests()
        await Checks.compiles()
        await Checks.arguments()
        await Checks.decisions()
        await Checks.chunks()
        await Checks.tool()
        print("PASS mail actions: refusals, one POST, no redirect, mailto, fixed script with argv, Message-ID check, Trash rules, chunks, stopping")
    }
}
