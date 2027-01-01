// sources: MailSenders.swift
import Darwin
import Foundation
import SQLite3

#if !HEALTH_TEST
#error("Build with -D HEALTH_TEST, so a scan cannot reach real mail")
#endif

func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

let fm = FileManager.default
let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mail-check-\(UUID().uuidString)")
let account = "11111111-2222-3333-4444-555555555555"
let store = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
let marker = "BODYMARKER-7f3a"
let trap = "List-Unsubscribe: <https://trap.example/\(marker)>\nList-Unsubscribe-Post: List-Unsubscribe=One-Click\nFrom: Trap <trap@trap.example>\n"

func messages(_ root: URL, _ box: String, sub: String = "") -> URL {
    let mailbox = box.split(separator: "/").map { "\($0).mbox" }.joined(separator: "/")
    return root.appendingPathComponent("V10/\(account)/\(mailbox)/\(store)/Data\(sub)/Messages")
}

func emlx(_ message: Data) -> Data {
    var out = Data("\(message.count)      \n".utf8)
    out += message
    out += Data("<?xml version=\"1.0\"?><plist><dict><key>subject</key><string>\(marker)</string></dict></plist>\n".utf8)
    return out
}

@discardableResult
func put(_ folder: URL, _ name: String, _ data: Data) -> URL {
    try! fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    expect(fm.createFile(atPath: url.path, contents: data), "write fixture")
    return url
}

var nextNumber = 0
@discardableResult
func mail(_ folder: URL, _ headers: [String], crlf: Bool = false, partial: Bool = false, body: String = trap) -> URL {
    nextNumber += 1
    var text = headers.joined(separator: "\n") + "\n\n\(marker)\n\n" + body
    if crlf { text = text.replacingOccurrences(of: "\n", with: "\r\n") }
    return put(folder, "\(nextNumber)\(partial ? ".partial" : "").emlx", emlx(Data(text.utf8)))
}

func header(_ from: String, id: String? = nil, day: Int = 1, _ extra: [String] = []) -> [String] {
    ["From: \(from)", "Subject: secret subject", "To: someone@recipient.example",
     "Date: Mon, \(day) Jan 2024 10:00:00 +0100"] + (id.map { ["Message-ID: <\($0)>"] } ?? []) + extra
}

let oneClick = ["List-Unsubscribe: <mailto:leave@list.example?subject=stop>,", " <https://list.example/u?t=1>",
                "List-Unsubscribe-Post: List-Unsubscribe=One-Click"]

func sender(_ scan: MailScan, _ address: String, line: UInt = #line) -> MailSender {
    guard let found = scan.senders.first(where: { $0.address == address }) else {
        expect(false, "sender \(address) missing", line: line)
        exit(1)
    }
    return found
}

// MARK: - Parsers

func parserChecks() {
    func from(_ value: String, _ name: String, _ address: String, line: UInt = #line) {
        let found = MailHeader.mailbox(value)
        expect(found?.name == name && found?.address == address, "From \(value) gave \(String(describing: found))", line: line)
    }
    from("Shop <News@Shop.Example>", "Shop", "news@shop.example")
    from(" plain@shop.example ", "", "plain@shop.example")
    from("\"Doe, Jane\" <jane@a.example>", "Doe, Jane", "jane@a.example")
    from("Doe, John <john@a.example>", "Doe, John", "john@a.example")
    from("\"A \\\"B\\\" <x@y.example>\" <real@a.example>", "A \"B\" <x@y.example>", "real@a.example")
    from("old@a.example (Old (nested) Style)", "Old (nested) Style", "old@a.example")
    from("Team: First <one@a.example>, two@a.example;", "First", "one@a.example")
    from("one@a.example, Two <two@a.example>", "", "one@a.example")
    from("=?utf-8?Q?Gr=C3?= =?UTF-8?Q?=BC=C3=9Fe_Laden?= <g@a.example>", "Grüße Laden", "g@a.example")
    from("=?utf-8?B?R3LDvMOfZQ==?= <b@a.example>", "Grüße", "b@a.example")
    from("=?ISO-8859-1?Q?Caf=E9?= Berlin <c@a.example>", "Café Berlin", "c@a.example")
    from("=?windows-1252?Q?=93Sale=94?= <w@a.example>", "“Sale”", "w@a.example")
    from("=?utf-8*de?Q?Hallo?= <h@a.example>", "Hallo", "h@a.example")
    from("=?utf-8?Q?Bank=0D=0ABcc:_x=E2=80=AEfdp?= <f@a.example>", "Bank Bcc: xfdp", "f@a.example")
    from("Evil\u{202E}\u{2028}Name\u{0007} <e@a.example>", "Evil Name", "e@a.example")
    from("<@relay.example:route@a.example>", "", "route@a.example")
    for bad in ["", "undisclosed-recipients:;", "Nobody", "<a b@c.example>", "<@>", "<x@\u{202E}a.example>"] {
        expect(MailHeader.mailbox(bad) == nil, "no address in \(bad)")
    }
    expect(MailHeader.cleanName(String(repeating: "n", count: 500)).count == 80, "long name is cut")

    for bad in ["http://list.example/u", "HTTP://list.example/u", "https://user:pw@list.example/", "https://user@list.example/",
                "https://127.0.0.1/u", "https://2130706433/u", "https://0x7f.0.0.1/", "https://[::1]/u", "https://localhost/u",
                "https://a.localhost/u", "https://printer.local/u", "https://printer.local./u", "https://intranet/u",
                "https:///u", "https://list.example\\@evil.example/", "https://list%2eexample/u", "ftp://list.example/u",
                "javascript:alert(1)", "file:///etc/hosts"] {
        expect(MailHeader.webTarget(bad) == nil, "\(bad) must be refused")
    }
    expect(MailHeader.webTarget("https://list.example:8443/u?a=1&b=%20")?.host == "list.example", "https is offered")

    let target = MailHeader.mailTarget("mailto:Leave%40list.example?subject=un%20sub%0D%0ABcc:x&body=a%0D%0Ab&cc=c@d.example&bcc=e@f.example")
    expect(target == MailtoTarget(address: "leave@list.example", subject: "un sub Bcc:x", body: "a\nb"), "mailto \(String(describing: target))")
    expect(MailHeader.mailTarget("mailto:a@b.example,c@d.example") == nil, "two recipients refused")

    let date = MailHeader.date("Tue, 2 Jan 2024 10:30:00 -0500 (EST)")
    expect(date == Date(timeIntervalSince1970: 1_704_209_400), "date \(String(describing: date))")
    expect(MailHeader.date("2 Jan 24 15:30 GMT") == date, "short date")
    expect(MailHeader.date("yesterday") == nil, "bad date")

    for (names, box) in [(["INBOX"], MailboxClass.ordinary), (["[Gmail]", "Alle Nachrichten"], .archive),
                         (["[Gmail]", "All Mail"], .archive), (["[Gmail]", "Spam"], .junk), (["Junk"], .junk),
                         (["Werbung"], .junk), (["[Gmail]", "Papierkorb"], .trash), (["Deleted Messages"], .trash),
                         (["Sent Messages"], .sent), (["Gesendet"], .sent), (["Sent", "2020"], .sent),
                         (["Entwu\u{308}rfe"], .drafts), (["Outbox"], .outbox), (["Archive", "Trash"], .trash),
                         (["Spam reports"], .ordinary), (["Presents"], .ordinary)] {
        expect(MailSenders.classify(names) == box, "class of \(names)")
    }
}

// MARK: - Where the headers end

func borderChecks() {
    let folder = base.appendingPathComponent("border")
    for newline in ["\n", "\r\n"] {
        for target in [4095, 4096, 4097, 4098, 4099, 8191, 8192, 8193] {
            var fill = target - 200
            var file = Data(), expected = ""
            // The empty line ends at byte `target` of the file.
            for _ in 0..<5 {
                expected = "From: a@a.example\(newline)X-Fill: \(String(repeating: "x", count: fill))\(newline)"
                file = emlx(Data((expected + newline + marker + newline + trap).utf8))
                let end = file.range(of: Data((newline + newline).utf8))!.upperBound
                if end == target { break }
                fill += target - end
            }
            expect(file.range(of: Data((newline + newline).utf8))!.upperBound == target, "fixture reaches \(target)")
            let kept = MailSenders.headerBlock(of: put(folder, "b.emlx", file))
            expect(kept == Array(expected.utf8), "header block at \(target) has \(kept?.count ?? -1) bytes, not \(expected.utf8.count)")
        }
    }
    let empty = MailSenders.headerBlock(of: put(folder, "e.emlx", emlx(Data("\n\(marker)\n\n".utf8))))
    expect(empty == [], "no headers means nothing is kept")
    // The property list behind a message without an empty line is not read as part of it.
    expect(MailSenders.headerBlock(of: put(folder, "m.emlx", emlx(Data("From: a@a.example\n\(marker)\n".utf8)))) == nil,
           "missing empty line")
}

// MARK: - What the receiving server said about the signature

func signatureChecks() {
    func passed(_ result: String) -> Bool? {
        MailHeader(Array("""
            List-Unsubscribe: <https://list.example/u>
            List-Unsubscribe-Post: List-Unsubscribe=One-Click
            DKIM-Signature: v=1; d=list.example; h=from:list-unsubscribe:list-unsubscribe-post; b=abc
            Authentication-Results: \(result)

            """.utf8)).unsubscribe?.dkim.serverReportedPass
    }
    for good in ["r.example; dkim=pass header.d=list.example",
                 "r.example; dmarc=pass (p=NONE) header.from=\"list.example\"; dkim=pass header.d=\"list.example\" header.s=\"k\"; spf=pass",
                 "r.example; dkim=pass header.i=@list.example header.s=k",
                 "r.example; dkim=pass header.i=\"news@list.example\""] {
        expect(passed(good) == true, "reported pass: \(good)")
    }
    for bad in ["r.example; dkim=fail header.d=\"list.example\"",
                "r.example; dkim=pass header.d=\"other.example\"",
                "r.example; dkim=pass header.d=\"list.example.other.example\"",
                "r.example; dkim=none; spf=pass smtp.mailfrom=\"x; dkim=pass header.d=list.example\"",
                "r.example; dkim=none; spf=pass smtp.mailfrom=\"x; dkim=pass header.d=list.example ;\"",
                "r.example; dkim=none; spf=pass smtp.mailfrom=\"x\\\"; dkim=pass header.d=list.example ;\"",
                "r.example; dkim=pass reason=\"x header.d=list.example y\" header.d=other.example",
                "r.example; dkim=pass header.d=\"list.example"] {
        expect(passed(bad) == false, "no reported pass: \(bad)")
    }
}

// MARK: - A whole tree

func treeChecks() async throws {
    let root = base.appendingPathComponent("Mail")
    let inbox = messages(root, "INBOX"), deep = messages(root, "INBOX", sub: "/1/2")
    let all = messages(root, "[Gmail]/Alle Nachrichten"), spam = messages(root, "[Gmail]/Spam")
    let trash = messages(root, "Trash"), sent = messages(root, "Sent Messages"), drafts = messages(root, "Drafts")

    // An older store and a lower number that sorts later as text.
    for old in ["V9", "V2"] {
        mail(root.appendingPathComponent("\(old)/\(account)/INBOX.mbox/\(store)/Data/Messages"), header("old@old.example"))
    }

    let signed = ["DKIM-Signature: v=1; a=rsa-sha256; d=list.example; s=k;",
                  "\th=from:subject:list-unsubscribe:list-unsubscribe-post; b=abc"]
    let passed = ["Authentication-Results: mx.receiver.example; spf=pass;", " dkim=pass header.d=list.example"]
    mail(inbox, passed + signed + header("Old Name <News@List.example>", id: "n1", day: 2, ["List-Unsubscribe: <https://list.example/old>"]))
    mail(deep, passed + signed + header("New Name <news@list.example>", id: "n2", day: 5, oneClick), crlf: true, partial: true)
    mail(all, passed + signed + header("New Name <news@list.example>", id: "n2", day: 5, oneClick))
    mail(trash, header("Trash Name <news@list.example>", id: "n3", day: 9, ["List-Unsubscribe: <https://list.example/trash>"]))
    mail(spam, header("Forged Name <news@list.example>", id: "n4", day: 10, ["List-Unsubscribe: <https://list.example/junk>"]))
    mail(inbox, header("news@list.example", id: "n5", day: 8))

    mail(spam, header("Junk <only@junk.example>", id: "j1", oneClick))
    mail(messages(root, "Junk"), header("Junk <only@junk.example>", id: "j2", oneClick))
    // Also in junk, so the copy in the inbox gives no offer either.
    mail(inbox, header("both@junk.example", id: "j3", oneClick))
    mail(spam, header("both@junk.example", id: "j3", oneClick))

    mail(inbox, header("web@web.example", ["List-Unsubscribe: (a comment <https://no.example/>) <http://web.example/u>,  <https://web.ex\n ample/u>",
                                          "List-Unsubscribe-Post: something else"]))
    mail(inbox, header("mail@mail.example", ["List-Unsubscribe: <mailto:off@mail.example?subject=Unsubscribe>",
                                            "List-Unsubscribe-Post: List-Unsubscribe=One-Click"]))
    mail(inbox, header("plain@http.example", ["List-Unsubscribe: <http://http.example/u>",
                                             "List-Unsubscribe-Post: List-Unsubscribe=One-Click"]))
    // Body lines that look like headers, with and without a carriage return.
    mail(inbox, header("body@body.example"), crlf: true)
    mail(inbox, ["From: nodate@date.example", "Date: not a date"])
    mail(inbox, ["From: future@date.example", "Date: 1 Jan 2099 00:00:00 +0000"])

    // Own mail: the sent box, a draft, and the copies in All Mail.
    mail(sent, header("Me <me@own.example>", id: "s1"))
    mail(drafts, header("alias@own.example", id: "s2"))
    mail(all, header("Me <me@own.example>", id: "s1"))
    mail(inbox, header("me@own.example", id: "s9"))
    // A redirected mail keeps its author, who stays a sender.
    mail(sent, header("body@body.example", id: "r1", ["Resent-From: me@own.example"]))

    // Broken files.
    put(inbox, "900.emlx", emlx(Data("From: cut@cut.example\n\(marker)\n".utf8)))
    put(inbox, "901.emlx", emlx(Data(("From: long@long.example\nX: " + String(repeating: "y", count: 300_000) + "\n\n\(marker)").utf8)))
    put(inbox, "902.emlx", Data("\(marker)\nFrom: nolength@a.example\n\n".utf8))
    put(inbox, "903.emlx", Data())
    put(inbox, "904.emlx", emlx(Data("Subject: nobody\n\n\(marker)".utf8)))
    // A broken block: nothing after the first line that is no header field counts.
    put(inbox, "905.emlx", emlx(Data("Subject: x\n\(marker) text\nFrom: hidden@a.example\n\n".utf8)))
    mail(inbox, ["From: big@big.example", "X: " + String(repeating: "y", count: 200_000)])
    put(inbox, "notes.txt", Data(marker.utf8))

    // Links are not followed.
    let outside = base.appendingPathComponent("outside")
    let secret = put(outside.appendingPathComponent("\(store)/Data/Messages"), "1.emlx",
                     emlx(Data("From: linked@link.example\n\n".utf8)))
    try fm.createSymbolicLink(at: inbox.appendingPathComponent("950.emlx"), withDestinationURL: secret)
    try fm.createSymbolicLink(at: root.appendingPathComponent("V10/\(account)/Linked.mbox"), withDestinationURL: outside)

    let locked = messages(root, "Locked")
    mail(locked, header("locked@locked.example"))
    chmod(locked.path, 0)
    defer { chmod(locked.path, 0o700) }

    let scan = try await MailSenders.scan(root: root)
    expect(scan.access == .readable, "readable")

    let addresses = Set(scan.senders.map(\.address))
    expect(addresses == ["news@list.example", "only@junk.example", "both@junk.example", "web@web.example",
                         "mail@mail.example", "plain@http.example", "body@body.example", "nodate@date.example",
                         "future@date.example", "big@big.example"], "senders \(addresses.sorted())")

    let news = sender(scan, "news@list.example")
    expect(news.name == "New Name" || news.name == "", "name is \(news.name)")
    expect(news.name == "New Name", "newest name outside junk and trash")
    expect(news.messageCount == 5 && news.messages.count == 6, "duplicates \(news.messageCount)/\(news.messages.count)")
    expect(news.counts == [.ordinary: 3, .archive: 1, .trash: 1, .junk: 1], "counts \(news.counts)")
    expect(!news.onlyInJunk, "not only junk")
    expect(news.unsubscribe == .oneClick(URL(string: "https://list.example/u?t=1")!), "offer \(news.unsubscribe)")
    expect(news.unsubscribeDKIM == MailDKIM(signatureCoversUnsubscribe: true, serverReportedPass: true), "dkim")
    expect(news.messages.first?.box == .junk && news.newestDate == news.messages.first?.date, "newest first")
    let partial = news.messages.first { $0.mailbox == ["INBOX"] && $0.messageID == "n2" }
    expect(partial != nil && partial?.account == account && partial!.number > 0 && !partial!.dateFromFile, "partial file")
    var sizes: [String: Int64] = [:]
    for message in news.messages { sizes[message.messageID!] = max(sizes[message.messageID!] ?? 0, message.bytes) }
    expect(news.totalSize == sizes.values.reduce(0, +), "size counted once per mail")

    let junk = sender(scan, "only@junk.example")
    expect(junk.onlyInJunk && junk.unsubscribe == .none && junk.messageCount == 2, "junk only gets no offer")
    expect(sender(scan, "both@junk.example").unsubscribe == .none, "a junk copy disqualifies")
    expect(sender(scan, "web@web.example").unsubscribe == .web(URL(string: "https://web.example/u")!), "web offer")
    expect(sender(scan, "web@web.example").unsubscribeDKIM == MailDKIM(), "unsigned")
    expect(sender(scan, "mail@mail.example").unsubscribe
           == .mail(MailtoTarget(address: "off@mail.example", subject: "Unsubscribe", body: "")), "mail offer")
    expect(sender(scan, "plain@http.example").unsubscribe == .none, "http is not offered")
    let body = sender(scan, "body@body.example")
    expect(body.unsubscribe == .none && body.messageCount == 1, "body lines are not headers, a redirect does not make its author own")
    for address in ["nodate@date.example", "future@date.example"] {
        let message = sender(scan, address).messages[0]
        expect(message.dateFromFile && abs(message.date.timeIntervalSinceNow) < 600, "file date for \(address)")
    }

    let skipped: [MailSkip: Int] = [.headerIncomplete: 1, .headerTooLong: 1, .malformed: 2, .noSender: 2,
                                    .notRegularFile: 1, .ownMail: 5]
    expect(scan.skipped == skipped, "skipped \(scan.skipped)")
    expect(scan.foldersSkipped == 2, "locked and linked folder, got \(scan.foldersSkipped)")
    let found = nextNumber - 3 /* older stores and the locked box */ + 6 /* broken */ + 1 /* link */
    expect(scan.filesRead + scan.skipped.values.reduce(0, +) == found, "every file is accounted for")

    var text = String(describing: scan)
    dump(scan, to: &text)
    for leak in [marker, "trap", "secret subject", "recipient.example", "hidden@"] {
        expect(!text.contains(leak), "output contains \(leak)")
    }
}

// MARK: - Access, cancellation, speed

func accessChecks() async throws {
    let missing = try await MailSenders.scan(root: base.appendingPathComponent("nothing"))
    expect(missing.access == .noMail && missing.senders.isEmpty, "no Mail folder")
    let bare = base.appendingPathComponent("bare")
    try fm.createDirectory(at: bare, withIntermediateDirectories: true)
    let empty = try await MailSenders.scan(root: bare)
    expect(empty.access == .noMail, "Mail folder without data")
    let closed = base.appendingPathComponent("closed")
    mail(messages(closed, "INBOX"), header("a@a.example"))
    for path in [closed.appendingPathComponent("V10"), closed] {
        chmod(path.path, 0)
        let denied = try await MailSenders.scan(root: closed)
        chmod(path.path, 0o700)
        expect(denied.access == .noAccess && denied.senders.isEmpty, "no access at \(path.lastPathComponent)")
    }
    let live = try await MailSenders.scan()
    expect(live.access == .noMail, "test builds do not reach real mail")
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [MailScanProgress] = []
    func add(_ value: MailScanProgress) { lock.lock(); values.append(value); lock.unlock() }
    var all: [MailScanProgress] { lock.lock(); defer { lock.unlock() }; return values }
}

func speedChecks() async throws {
    let root = base.appendingPathComponent("large")
    let padding = (0..<30).map { "X-Trace-\($0): " + String(repeating: "t", count: 110) }
    let body = String(repeating: "z", count: 6000)
    for box in 0..<20 {
        let folder = messages(root, "Box\(box)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for item in 0..<1000 {
            let text = (padding + header("Sender \(item % 700) <s\(item % 700)@bulk.example>", id: "\(box).\(item)", day: item % 28 + 1, oneClick))
                .joined(separator: "\n") + "\n\n" + body
            let data = emlx(Data(text.utf8))
            let file = open(folder.path + "/\(box * 1000 + item + 1).emlx", O_WRONLY | O_CREAT, 0o600)
            _ = data.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
            close(file)
        }
    }
    func peak() -> Int { var use = rusage(); getrusage(RUSAGE_SELF, &use); return use.ru_maxrss / 1_048_576 }
    let before = peak()
    let seen = Counter()
    let start = Date()
    let scan = try await MailSenders.scan(root: root) { seen.add($0) }
    let seconds = Date().timeIntervalSince(start)
    expect(scan.filesRead == 20_000 && scan.senders.count == 700, "large scan \(scan.filesRead)")
    let steps = seen.all
    expect(steps.last == MailScanProgress(done: 20_000, total: 20_000) && steps.count == 100
           && zip(steps, steps.dropFirst()).allSatisfy { $0.done < $1.done }, "progress")
    expect(seconds < 10, "scan took \(seconds) s")
    print(String(format: "20000 files in %.2f s, peak memory %d MB (%d MB before the scan)", seconds, peak(), before))

    let early = Task { try await MailSenders.scan(root: root) }
    early.cancel()
    do { _ = try await early.value; expect(false, "cancelled before the start") } catch is CancellationError {}

    let steady = Counter()
    do {
        _ = try await MailSenders.scan(root: root) { value in
            steady.add(value)
            withUnsafeCurrentTask { $0?.cancel() }
        }
        expect(false, "cancelled during the scan")
    } catch is CancellationError {}
    expect(steady.all.count == 1, "stops after cancellation")
}

/// Invented databases with only the columns that are read.
func database(_ file: URL, _ sql: String) {
    var handle: OpaquePointer?
    try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    expect(sqlite3_open(file.path, &handle) == SQLITE_OK && sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK, "fixture database")
    sqlite3_close(handle)
}

func indexChecks() async throws {
    let root = base.appendingPathComponent("Indexed"), other = "22222222-2222-3333-4444-555555555555"
    let inbox = messages(root, "INBOX")
    let second = root.appendingPathComponent("V10/\(other)/INBOX.mbox/\(store)/Data/Messages")
    for n in 1...5 { put(inbox, "\(n).emlx", emlx(Data("From: a@a.example\nMessage-ID: <i\(n)>\n\n".utf8))) }
    put(second, "6.emlx", emlx(Data("From: a@a.example\nMessage-ID: <i6>\n\n".utf8)))
    put(second, "3.emlx", emlx(Data("From: a@a.example\nMessage-ID: <i3b>\n\n".utf8)))
    let index = root.appendingPathComponent("V10/MailData/Envelope Index")
    func numbers(_ scan: MailScan) -> [Int] { scan.senders.flatMap(\.messages).map(\.number).sorted() }

    var scan = try await MailSenders.scan(root: root)
    expect(numbers(scan) == [1, 2, 3, 3, 4, 5, 6] && scan.skipped.isEmpty && scan.accounts.isEmpty, "without an index every file counts")

    // 4 and 5 are left over. 3 is listed, but only for the first account.
    database(index, """
        CREATE TABLE mailboxes (url TEXT); CREATE TABLE messages (mailbox INTEGER);
        INSERT INTO mailboxes VALUES ('imap://\(account)/INBOX'), ('ews://\(other)/Inbox');
        INSERT INTO messages (ROWID, mailbox) VALUES (1, 1), (2, 1), (3, 1), (6, 2), (99, 1);
        """)
    let before = try Data(contentsOf: index)
    scan = try await MailSenders.scan(root: root)
    expect(numbers(scan) == [1, 2, 3, 6] && scan.skipped == [.notListed: 3] && scan.filesRead == 4, "left over: \(numbers(scan)) \(scan.skipped)")
    expect(scan.senders[0].messageCount == 4, "left over files are not counted")
    expect(try Data(contentsOf: index) == before, "the index was changed")

    // An index that fits hardly any file, another layout, or no database at all: nothing is left out.
    for broken in ["DELETE FROM messages WHERE ROWID < 90", "DROP TABLE mailboxes"] {
        database(index, broken)
        scan = try await MailSenders.scan(root: root)
        expect(numbers(scan).count == 7 && scan.skipped.isEmpty, "trusted a strange index after \(broken)")
    }
    try Data("not a database".utf8).write(to: index)
    scan = try await MailSenders.scan(root: root)
    expect(numbers(scan).count == 7, "trusted a broken index")

    let accounts = base.appendingPathComponent("accounts.sqlite")
    database(accounts, """
        CREATE TABLE ZACCOUNT (Z_PK INTEGER, ZPARENTACCOUNT INTEGER, ZIDENTIFIER TEXT, ZACCOUNTDESCRIPTION TEXT, ZUSERNAME TEXT);
        INSERT INTO ZACCOUNT VALUES (1, NULL, '\(account)', 'Work', 'me@work.example'), (2, NULL, 'parent', 'Home', 'me@home.example'),
            (3, 2, '\(other)', NULL, NULL), (4, NULL, 'unused', 'Unused', NULL);
        """)
    scan = try await MailSenders.scan(root: root, accounts: accounts)
    expect(scan.accounts == [account: "Work", other: "Home"], "names \(scan.accounts)")
    database(accounts, "UPDATE ZACCOUNT SET ZACCOUNTDESCRIPTION = 'Work' WHERE Z_PK = 2")
    scan = try await MailSenders.scan(root: root, accounts: accounts)
    expect(scan.accounts == [account: "Work (me@work.example)", other: "Work (me@home.example)"], "equal names \(scan.accounts)")
}

@main struct MailSendersCheck {
    static func main() async throws {
        defer { try? fm.removeItem(at: base) }
        parserChecks()
        signatureChecks()
        borderChecks()
        try await treeChecks()
        try await indexChecks()
        try await accessChecks()
        try await speedChecks()
        print("PASS mail senders: header-only reading, sender grouping, unsubscribe targets, Mail's own index, account names, access and cancellation")
    }
}
