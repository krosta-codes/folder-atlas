// sources: EmailCleanup.swift MailSenders.swift MailActions.swift SystemCommand.swift Permissions.swift AtlasPanel.swift
import AppKit
import SwiftUI

#if !HEALTH_TEST
#error("Build with -D HEALTH_TEST, so no real mail, network or app can be reached")
#endif

func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        exit(1)
    }
}

/// Stands in for Mail, the reader and the sender, and records every call.
final class Fake: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String: Int] = [:]
    var found = MailScan()
    var scanSeconds = 0.0
    var progress: MailScanProgress?
    var outcome = MailUnsubscribeOutcome.accepted(status: 200)
    var mailOpen = true
    var opens = true
    var sent: [UnsubscribeRequest] = []
    var opened: [URL] = []
    var moves: [(refs: [MailMessageRef], mayStart: Bool)] = []
    /// The script's answer for one message, by file number.
    var answer: [Int: String] = [:]
    var duringMove: (@Sendable () async -> Void)?

    func note(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        log[name, default: 0] += 1
    }

    func count(_ name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return log[name] ?? 0
    }

    var total: Int {
        lock.lock()
        defer { lock.unlock() }
        return log.values.reduce(0, +)
    }

    private func script(_ invocation: CommandInvocation) -> CommandResult {
        let arguments = invocation.arguments
        var k = 4, index = 0, lines = ""
        while k < arguments.count {
            index += 1
            lines += "\(index) \(answer[Int(arguments[k + 1])!] ?? "moved")\n"
            k += 4 + Int(arguments[k + 3])!
        }
        return .exited(status: 0, output: CommandOutput(stdout: Data((lines + "end\n").utf8)))
    }

    /// The real mover with a pretend script runner, so its refusals and texts are the real ones.
    private var mover: MailMover {
        MailMover(run: { invocation, _ in
            self.note("script")
            await self.duringMove?()
            try? await Task.sleep(for: .milliseconds(20))
            return self.script(invocation)
        }, mailIsRunning: { self.mailOpen })
    }

    @MainActor var engine: EmailCleanupEngine {
        EmailCleanupEngine(
            scan: { report in
                self.note("scan")
                if let progress = self.progress { report(progress) }
                try await Task.sleep(for: .seconds(self.scanSeconds))
                return self.found
            },
            send: { request in
                self.note("send")
                self.sent.append(request)
                try? await Task.sleep(for: .milliseconds(40))
                return self.outcome
            },
            move: { refs, mayStart, progress in
                self.note("move")
                self.moves.append((refs, mayStart))
                return await self.mover.move(refs, mayStartMail: mayStart, progress: progress)
            },
            moveConfirmation: { self.note("confirmationText"); return self.mover.confirmation(count: $0) },
            mailRunning: { self.note("mailRunning"); return self.mailOpen },
            openURL: { self.note("open"); self.opened.append($0); return self.opens },
            openAccessSettings: { self.note("settings"); return self.opens })
    }
}

let account = "11111111-2222-3333-4444-555555555555"
let day = 86_400.0
let base = Date(timeIntervalSince1970: 1_790_000_000)

func message(_ number: Int, id: String? = "", mailbox: [String] = ["INBOX"], bytes: Int64 = 40_000,
             age: Double = 0) -> MailMessage {
    MailMessage(account: account, mailbox: mailbox, number: number,
                messageID: id == "" ? "\(number)@mail.example.com" : id, bytes: bytes,
                date: base - age * day, dateFromFile: false, box: MailSenders.classify(mailbox), unsubscribe: nil)
}

func sender(_ address: String, _ name: String, _ messages: [MailMessage], _ unsubscribe: MailUnsubscribe = .none,
            covers: Bool = true, passed: Bool = true, junkOnly: Bool = false) -> MailSender {
    MailSender(address: address, name: name, messageCount: messages.count,
               totalSize: messages.reduce(0) { $0 + $1.bytes }, newestDate: base, counts: [:], onlyInJunk: junkOnly,
               unsubscribe: unsubscribe,
               unsubscribeDKIM: MailDKIM(signatureCoversUnsubscribe: covers, serverReportedPass: passed),
               messages: messages)
}

func url(_ text: String) -> URL { URL(string: text)! }

let click = url("https://lists.example.com/u?id=1")
let longAddress = "weekly-offers-and-product-news.no-reply@customer-communications.a-very-long-shop-name.example.com"

func sample() -> MailScan {
    var scan = MailScan()
    scan.senders = [
        sender("news@gazette.example.com", "The Harbour Gazette",
               (1...6).map { message($0, bytes: 90_000, age: Double($0)) }, .oneClick(url("https://lists.gazette.example.com/u"))),
        sender(longAddress, "Garden and Outdoor Living Company, Customer Newsletter Team",
               (11...14).map { message($0, bytes: 400_000, age: Double($0)) }, .web(url("https://shop.example.test/leave"))),
        // Gmail keeps one mail twice; one copy is already in Trash; one mail has no Message-ID.
        sender("club@sports.example.test", "Sports Club", [
            message(21, id: "a@x.example", age: 2),
            message(22, id: "a@x.example", mailbox: ["[Gmail]", "All Mail"], age: 2),
            message(23, id: "b@x.example", age: 3),
            message(24, id: "b@x.example", mailbox: ["[Gmail]", "Trash"], age: 3),
            message(25, id: nil, age: 4),
            message(26, id: "c@x.example", mailbox: ["Trash"], age: 5),
        ], .mail(MailtoTarget(address: "leave@sports.example.test", subject: "Unsubscribe", body: ""))),
        sender("prize@lottery.example.test", "Winner Department", [message(31, mailbox: ["Junk"], age: 1)],
               junkOnly: true),
        sender("anna@example.com", "", [message(41, bytes: 3_000_000, age: 30)]),
        sender("gone@only-trash.example.com", "Only Trash", [message(51, mailbox: ["Trash"])]),
    ]
    scan.filesRead = 20
    scan.skipped = [.ownMail: 40, .headerIncomplete: 2, .notDownloaded: 7]
    scan.foldersSkipped = 1
    return scan
}

@MainActor final class Rig {
    let fake = Fake()
    lazy var model = EmailCleanupModel(engine: fake.engine)

    init(_ scan: MailScan = sample()) { fake.found = scan }

    func listed() async -> EmailCleanupModel {
        await model.read()
        return model
    }
}

/// Lets any stray task run before a "did not happen" check.
@MainActor func quiet() async { try? await Task.sleep(for: .milliseconds(100)) }

@main struct EmailCleanupCheck {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        await reading()
        await methods()
        await unsubscribing()
        verdicts()
        await selecting()
        await accounts()
        await moving()
        await large()
        try await pictures()
        print("PASS email cleanup page: reading on request, states, unsubscribe rules, confirmation, move results, pictures")
    }

    @MainActor static func accounts() async {
        let home = "99999999-2222-3333-4444-555555555555"
        func at(_ folder: String, _ message: MailMessage) -> MailMessage {
            var copy = message
            copy.account = folder
            return copy
        }
        var scan = MailScan()
        scan.senders = [
            sender("both@example.com", "Both", (1...4).map { message($0) } + [at(home, message(5)), at(home, message(6, mailbox: ["Trash"]))]),
            sender("home@example.com", "Only Home", [at(home, message(7))]),
        ]
        scan.accounts = [account: "Work", home: "Home"]
        scan.skipped = [.notListed: 638, .malformed: 1]
        let rig = Rig(scan), model = await rig.listed()
        let row = model.senders.first { $0.address == "both@example.com" }!
        expect(model.accountText(row.accounts) == "4 in Work, 1 in Home", model.accountText(row.accounts) ?? "nil")
        model.filter = "home"
        expect(model.visible.count == 2, "filter by account")
        model.filter = "work"
        expect(model.visible.map(\.address) == ["both@example.com"], "filter by the other account")
        model.filter = ""
        model.select("both@example.com", true)
        model.select("home@example.com", true)
        model.askMove()
        expect(model.pendingMove?.accounts == "4 in Work, 2 in Home", model.pendingMove?.accounts ?? "nil")
        model.cancel()
        expect(EmailCleanupModel.unreadSummary(model.scan!) == "1 file could not be read, 638 old files left out",
               EmailCleanupModel.unreadSummary(model.scan!) ?? "nil")
        expect(EmailCleanupModel.unread(model.scan!).contains { $0.contains("no longer lists") }, "left over files explained")

        scan.accounts = [account: "Work"]
        let unnamed = await Rig(scan).listed()
        expect(unnamed.accountText(unnamed.senders[0].accounts) == "4 in Work, 1 in an account without a name", "unnamed account")
        let single = await Rig().listed()
        single.select("anna@example.com", true)
        single.askMove()
        expect(single.accountText(single.senders[0].accounts) == nil && single.pendingMove?.accounts == nil, "one account says nothing")
    }

    @MainActor static func reading() async {
        let rig = Rig()
        await quiet()
        expect(rig.fake.total == 0 && rig.model.scan == nil && !rig.model.running, "read before the press")
        rig.fake.scanSeconds = 0.05
        async let first: Void = rig.model.read()
        async let second: Void = rig.model.read()
        _ = await (first, second)
        expect(rig.fake.count("scan") == 1 && rig.fake.total == 1, "a second press read twice")
        expect(rig.model.selection.isEmpty && rig.model.selectionSummary == "No senders selected", "something preselected")
        expect(rig.model.visible.count == 5, "a sender whose mail is only in Trash is listed")
        expect(rig.model.visible.first?.address == "news@gazette.example.com", "most mails first")
        expect(EmailCleanupModel.unreadSummary(rig.model.scan!) == "9 files could not be read, 1 folder skipped",
               EmailCleanupModel.unreadSummary(rig.model.scan!) ?? "nil")
        expect(EmailCleanupModel.unread(rig.model.scan!).count == 2, "own mail counted as unread")
        var own = MailScan()
        own.skipped = [.ownMail: 3]
        expect(EmailCleanupModel.unreadSummary(own) == nil, "own mail is not a problem")

        // Stopped while reading: the old list stays, nothing from the new one.
        rig.fake.scanSeconds = 30
        rig.fake.found = MailScan()
        let running = Task { await rig.model.read() }
        await quiet()
        expect(rig.model.activity == .reading && !rig.model.running, "reading state")
        rig.model.stopReading()
        await running.value
        expect(rig.model.activity == nil && rig.model.senders.count == 5, "list lost by stopping")
        expect(rig.model.note == "Reading was stopped. The list is from the reading before.", rig.model.note ?? "nil")

        let stopped = Rig()
        stopped.fake.scanSeconds = 30
        let task = Task { await stopped.model.read() }
        await quiet()
        stopped.model.stopReading()
        await task.value
        expect(stopped.model.scan == nil && stopped.model.note == "Reading was stopped.", "cancelled first reading")

        for access in [MailAccess.noAccess, .noMail, .readable] {
            var scan = MailScan()
            scan.access = access
            let rig = Rig(scan)
            _ = await rig.listed()
            expect(rig.model.scan?.access == access && rig.model.senders.isEmpty, "state \(access)")
            rig.model.openAccessSettings()
            expect(rig.fake.count("settings") == 1 && rig.model.note == nil, "settings")
            rig.fake.opens = false
            rig.model.openAccessSettings()
            expect(rig.model.note != nil, "a settings failure is hidden")
        }

        let shared = EmailCleanupModel.shared
        await shared.read()
        shared.openAccessSettings()
        expect(shared.scan?.access == .noMail && shared.note != nil, "shared model is not inert")
    }

    @MainActor static func methods() async {
        func request(_ offer: MailUnsubscribe, covers: Bool = true, passed: Bool = true, junk: Bool = false)
            -> UnsubscribeRequest? {
            EmailCleanupModel.unsubscribeRequest(for: sender("a@example.com", "A", [message(1)], offer,
                                                             covers: covers, passed: passed, junkOnly: junk))
        }
        let both = request(.oneClick(click))!
        expect(both.method == .oneClick(click) && both.hasPostHeader, "one click with both facts")
        expect(MailUnsubscribeRules.step(both) == .post(click), "post")
        for (covers, passed) in [(false, true), (true, false), (false, false)] {
            let item = request(.oneClick(click), covers: covers, passed: passed)!
            expect(item.method == .web(click) && !item.hasPostHeader,
                   "a post without covers=\(covers) passed=\(passed)")
            expect(MailUnsubscribeRules.step(item) == .openInBrowser(click), "page instead")
        }
        var unsigned = sender("a@example.com", "A", [message(1)], .oneClick(click))
        unsigned.unsubscribeDKIM = nil
        expect(EmailCleanupModel.unsubscribeRequest(for: unsigned)?.method == .web(click), "no DKIM facts at all")
        expect(request(.web(click))?.method == .web(click), "web")
        let mail = MailtoTarget(address: "leave@example.com", subject: "s", body: "b")
        expect(request(.mail(mail))?.method == .mail(address: "leave@example.com", subject: "s", body: "b"), "mail")
        expect(request(.none) == nil, "something offered without a link")

        let rows = [
            sender("a@example.com", "", [message(1)], .none, junkOnly: true),
            sender("b@example.com", "", [message(2)], .oneClick(url("https://lists.example.com:8443/u"))),
            sender("c@example.com", "", [message(3)]),
        ]
        var scan = MailScan()
        scan.senders = rows
        let model = await Rig(scan).listed()
        for row in rows { expect(model.offer(for: row) == nil, "button for \(row.address)") }
        expect(EmailCleanupModel.refusal(for: rows[0]) == MailUnsubscribeRefusal.junkOnly.text, "junk text")
        expect(EmailCleanupModel.refusal(for: rows[1]) == MailUnsubscribeRefusal.port.text, "refused step")
        expect(EmailCleanupModel.refusal(for: rows[2]) == nil, "text for no link")
        model.askUnsubscribe("a@example.com")
        expect(model.question == nil, "question for a refused sender")
    }

    @MainActor static func unsubscribing() async {
        var scan = sample()
        scan.senders[0].unsubscribe = .oneClick(click)
        let rig = Rig(scan)
        let model = await rig.listed()
        let news = "news@gazette.example.com"

        await model.confirmUnsubscribe()
        model.askUnsubscribe(news)
        await quiet()
        expect(rig.fake.count("send") == 0 && rig.fake.count("open") == 0, "acted without a confirmation")
        expect(model.question?.confirmation == MailUnsubscribeRules.confirmation(model.question!.request), "text")
        model.cancel()
        await model.confirmUnsubscribe()
        expect(rig.fake.count("send") == 0, "cancelled question ran")
        model.askUnsubscribe(news)
        model.filter = "x"
        model.filter = ""
        expect(model.question == nil, "a question for a row that may be hidden")

        model.askUnsubscribe(news)
        let first = Task { await model.confirmUnsubscribe() }
        let second = Task { await model.confirmUnsubscribe() }
        await Task.yield()
        await Task.yield()
        expect(model.running && model.sendingTo == news, "not marked as running")
        await first.value
        await second.value
        expect(rig.fake.count("send") == 1 && !model.running, "double confirm sent \(rig.fake.count("send")) times")
        expect(model.asked[news]?.sent == .accepted(status: 200), "outcome kept")
        let row = model.senders.first { $0.address == news }!.sender
        expect(model.offer(for: row) == nil, "a sender already asked can be asked again")
        model.askUnsubscribe(news)
        expect(model.question == nil, "second question")
        await model.read()
        expect(model.asked[news] != nil && model.offer(for: row) == nil, "reading again forgot the request")

        for outcome in [MailUnsubscribeOutcome.redirected(status: 302), .unknown] {
            let rig = Rig(scan)
            rig.fake.outcome = outcome
            let model = await rig.listed()
            model.askUnsubscribe(news)
            await model.confirmUnsubscribe()
            expect(model.offer(for: row)?.title == "Open unsubscribe page…", "no page offered after \(outcome)")
            model.askUnsubscribe(news)
            expect(rig.fake.count("open") == 0 && model.question?.confirmation.button == "Open page", "page question")
            await model.confirmUnsubscribe()
            await model.confirmUnsubscribe()
            expect(rig.fake.count("open") == 1 && rig.fake.count("send") == 1 && rig.fake.opened == [click], "page")
            expect(model.asked[news]?.sent == outcome, "outcome replaced by the page")
            expect(model.asked[news]?.note?.contains("not unsubscribed until you finish") == true, "opened wording")
        }

        for outcome in [MailUnsubscribeOutcome.notSent, .refused(.unresolved)] {
            let rig = Rig(scan)
            rig.fake.outcome = outcome
            let model = await rig.listed()
            model.askUnsubscribe(news)
            await model.confirmUnsubscribe()
            await quiet()
            expect(rig.fake.count("send") == 1, "retried by itself")
            expect(model.offer(for: row)?.title == "Unsubscribe…", "nothing left, so trying again is fine")
        }

        model.askUnsubscribe("club@sports.example.test")
        expect(model.question?.confirmation.button == "Prepare mail", "mail question")
        await model.confirmUnsubscribe()
        expect(rig.fake.opened.last?.scheme == "mailto", "mail prepared")
        expect(model.asked["club@sports.example.test"]?.note == "A mail was prepared. Nothing is sent until you send it.",
               "mail wording")
        rig.fake.opens = false
        model.askUnsubscribe(longAddress)
        await model.confirmUnsubscribe()
        expect(model.asked[longAddress]?.note == "The page could not be opened.", "open failure")
    }

    static func verdicts() {
        let cases: [([MailMoveState], EmailMoveVerdict)] = [
            ([.moved], .moved), ([.moved, .moved], .moved),
            ([.moved, .skipped(.notFound)], .moved), ([.moved, .skipped(.inTrash)], .moved),
            ([.skipped(.notFound), .moved], .partly), ([.skipped(.notFound)], .notMoved),
            ([.moved, .skipped(.refusedByMail)], .partly), ([.moved, .skipped(.notTried)], .partly),
            ([.moved, .accepted], .accepted), ([.accepted, .skipped(.notFound)], .accepted),
            ([.moved, .unknown], .unknown), ([.unknown], .unknown),
            ([.skipped(.inTrash)], .notMoved), ([.skipped(.noTrash), .skipped(.noTrash)], .notMoved),
        ]
        for (states, verdict) in cases {
            expect(EmailMoveVerdict.of(states) == verdict, "\(states) gave \(EmailMoveVerdict.of(states))")
        }
        var outcome = EmailMoveOutcome(counts: [.moved: 2])
        expect(outcome.title == "Done" && !outcome.needsReading, outcome.title)
        outcome.counts[.partly] = 1
        expect(outcome.title == "Partly done" && outcome.needsReading, outcome.title)
        outcome.counts[.unknown] = 1
        expect(outcome.title == "Check in Mail", outcome.title)
        expect(EmailMoveOutcome(counts: [.notMoved: 3]).title == "Nothing moved", "nothing")
        func waits(_ verdict: EmailMoveVerdict) -> Bool { EmailMoveOutcome(counts: [verdict: 1]).lines.contains { $0.hasPrefix("Keep Mail open until") } }
        expect([.moved, .accepted, .partly, .unknown].allSatisfy(waits) && !waits(.notMoved), "says when Mail still has to sync")
    }

    @MainActor static func selecting() async {
        let rig = Rig()
        let model = await rig.listed()
        let club = model.senders.first { $0.address == "club@sports.example.test" }!
        expect(club.count == 3, "distinct mails without the Trash only one: \(club.count)")
        expect(club.mails.flatMap(\.copies).map(\.number) == [21, 22, 23], "copies: trash or no Message-ID included")
        expect(club.size == 120_000, "size counts a mail once")

        model.askMove()
        expect(model.pendingMove == nil, "question without a selection")
        model.select(club.address, true)
        model.select("news@gazette.example.com", true)
        expect(model.selectionSummary == "2 senders selected. 9 mails. 1 mail cannot be moved: it has no Message-ID.",
               model.selectionSummary)
        model.filter = "harbour"
        expect(model.visible.count == 1 && model.selectionSummary.hasPrefix("2 senders selected, 1 hidden by the filter."),
               model.selectionSummary)
        model.filter = "SPORTS.example"
        expect(model.visible.map(\.address) == [club.address], "filter by address")
        model.filter = ""
        for (sort, first) in [(EmailCleanupModel.Sort.size, "anna@example.com"), (.newest, "prize@lottery.example.test"),
                              (.name, "anna@example.com"), (.mails, "news@gazette.example.com")] {
            model.sort = sort
            let got = model.visible.first!.address
            // The newest mail of two senders is equally old, then the address decides.
            expect(sort == .newest ? got == "news@gazette.example.com" || got == first : got == first, "\(sort): \(got)")
        }
        model.clearSelection()
        expect(model.selection.isEmpty, "clear")
        model.select("anna@example.com", true)

        var scan = MailScan()
        scan.senders = [sender("n@example.com", "", [message(1, id: nil)])]
        let none = await Rig(scan).listed()
        none.select("n@example.com", true)
        none.askMove()
        expect(none.pendingMove == nil && none.selectionSummary.contains("cannot be moved"), "nothing movable")
    }

    @MainActor static func moving() async {
        let club = "club@sports.example.test", news = "news@gazette.example.com"
        let rig = Rig()
        let model = await rig.listed()
        model.select(club, true)
        model.select(news, true)
        await model.confirmMove()
        expect(rig.fake.count("move") == 0, "moved without a question")
        model.askMove()
        await quiet()
        expect(rig.fake.count("move") == 0 && !model.running, "the action button moved by itself")
        let asked = model.pendingMove!
        expect(asked.confirmation.question == "Move 8 mails to Trash?" && asked.withoutID == 1, asked.confirmation.question)
        expect(asked.confirmation.detail.hasPrefix("From 2 senders, including mails in Archive and other folders."),
               asked.confirmation.detail)
        expect(!asked.mayStartMail, "may start Mail although the text does not say so")
        model.cancel()
        await model.confirmMove()
        expect(rig.fake.count("move") == 0, "cancelled question ran")

        // Gmail: the second copy of one mail is gone. One mail stays, one is unknown.
        rig.fake.answer = [22: "notFound", 1: "refusedByMail", 2: "unknown", 3: "accepted"]
        model.askMove()
        let first = Task { await model.confirmMove() }
        let second = Task { await model.confirmMove() }
        await Task.yield()
        await Task.yield()
        expect(model.running, "not marked as running")
        await first.value
        await second.value
        expect(rig.fake.count("move") == 1 && !model.running, "double confirm")
        expect(Set(rig.fake.moves[0].refs.map(\.number)) == [1, 2, 3, 4, 5, 6, 21, 22, 23], "refs")
        let outcome = model.moveOutcome!
        expect(outcome.counts == [.moved: 5, .notMoved: 1, .unknown: 1, .accepted: 1], "\(outcome.counts)")
        expect(outcome.title == "Check in Mail" && outcome.lines.contains("Reason for 1 mail: Mail did not move it."), "\(outcome.lines)")
        expect(model.selection.isEmpty, "selection kept after a move")
        let left = model.senders.first { $0.address == news }!
        expect(left.count == 3 && Set(left.mails.flatMap(\.copies).map(\.number)) == [1, 2, 3], "only moved mails leave")
        let clubLeft = model.senders.first { $0.address == club }!
        expect(clubLeft.count == 1 && clubLeft.mails[0].copies.isEmpty, "the mail without Message-ID stays")
        expect(rig.fake.count("scan") == 1, "scanned again by itself")

        // A sender with nothing left leaves the list.
        model.select("anna@example.com", true)
        rig.fake.answer = [:]
        model.askMove()
        await model.confirmMove()
        expect(model.moveOutcome?.title == "Done" && !model.senders.contains { $0.address == "anna@example.com" }, "gone")

        let closed = Rig()
        closed.fake.mailOpen = false
        _ = await closed.listed()
        closed.model.select("anna@example.com", true)
        closed.model.askMove()
        expect(closed.model.pendingMove!.mayStartMail
               && closed.model.pendingMove!.confirmation.detail.contains("will be opened"), "start not announced")
        await closed.model.confirmMove()
        expect(closed.fake.moves[0].mayStart, "may start")

        let quit = Rig()
        _ = await quit.listed()
        quit.model.select("anna@example.com", true)
        quit.model.askMove()
        quit.fake.mailOpen = false
        await quit.model.confirmMove()
        expect(quit.fake.count("script") == 0 && quit.model.moveOutcome?.problem == "Mail is not open.", "Mail started")
        expect(quit.model.moveOutcome?.title == "Nothing moved" && quit.model.senders.count == 5, "list after refusal")

        var scan = MailScan()
        scan.senders = [sender("bulk@example.com", "", (1...250).map { message($0) })]
        let many = Rig(scan)
        let model2 = await many.listed()
        model2.select("bulk@example.com", true)
        model2.askMove()
        many.fake.duringMove = { @Sendable [weak model2] in await model2?.stopMoving() }
        await model2.confirmMove()
        expect(many.fake.count("script") == 1, "a chunk after Stop")
        expect(model2.moveOutcome?.counts == [.moved: 25, .notMoved: 225] && model2.moveOutcome?.problem == "Stopped.",
               "stopped: \(String(describing: model2.moveOutcome))")
        expect(model2.senders.first?.count == 225 && model2.mailsHandled == 25, "after Stop")
    }

    @MainActor static func large() async {
        var scan = MailScan()
        scan.senders = (1...2000).map { n in
            sender("sender\(n)@shop\(n % 97).example.com", n % 3 == 0 ? "" : "Invented Shop \(n)",
                   (0..<(1 + n % 9)).map { message(n * 10 + $0, age: Double(n % 400)) })
        }
        let rig = Rig(scan)
        var started = Date()
        let model = await rig.listed()
        let listing = Date().timeIntervalSince(started)
        started = Date()
        for sort in EmailCleanupModel.Sort.allCases { model.sort = sort }
        for text in ["s", "shop1", "Invented Shop 19", ""] { model.filter = text }
        model.select("sender5@shop5.example.com", true)
        _ = model.selectionSummary
        let arranging = Date().timeIntervalSince(started)
        print(String(format: "2,000 senders: listed in %.3f s, four sorts and four filters in %.3f s", listing, arranging))
        expect(model.visible.count == 2000 && listing < 2 && arranging < 2, "2,000 senders are slow")
    }

    // MARK: pictures

    /// The page at the size it has in the smallest window. `down` scrolls to the end of the page.
    @MainActor static func picture(_ model: EmailCleanupModel, _ name: String, width: CGFloat = 643,
                                   down: Bool = false) async throws {
        let size = CGSize(width: width, height: 590)
        let host = NSHostingView(rootView: EmailCleanupPane(model: model)
            .background(Color(red: 0.044, green: 0.061, blue: 0.125)).environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        // The window decides the size, as in the app.
        host.sizingOptions = []
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        for round in 0..<15 {
            host.layoutSubtreeIfNeeded()
            if down, round == 8, let scroll = scrollView(in: host), let document = scroll.documentView {
                let end = max(0, document.frame.height - scroll.contentView.bounds.height)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? end : 0))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: ".build/email-\(name).png"))
        window.contentView = nil
    }

    @MainActor static func scrollView(in view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView { return found }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    @MainActor static func pictures() async throws {
        let rig = Rig()
        try await picture(rig.model, "start")
        expect(rig.fake.total == 0 && rig.model.scan == nil && rig.model.activity == nil, "showing the page read")

        rig.fake.progress = MailScanProgress(done: 6_400, total: 18_200)
        rig.fake.scanSeconds = 1.5
        let reading = Task { await rig.model.read() }
        await quiet()
        try await picture(rig.model, "reading")
        expect(rig.model.activity == .reading && rig.model.scanProgress.done == 6_400, "not the reading state")
        rig.model.stopReading()
        await reading.value
        rig.fake.scanSeconds = 0
        rig.fake.progress = nil

        for (name, access) in [("no-access", MailAccess.noAccess), ("no-mail", .noMail), ("no-senders", .readable)] {
            var scan = MailScan()
            scan.access = access
            let other = Rig(scan)
            _ = await other.listed()
            try await picture(other.model, name)
            expect(other.model.scan?.access == access && other.fake.count("scan") == 1, name)
        }

        let model = await rig.listed()
        try await picture(model, "results")
        model.select(longAddress, true)
        model.select("club@sports.example.test", true)
        try await picture(model, "rows", down: true)
        try await picture(model, "wide", width: 1000)
        expect(rig.fake.count("scan") == 2 && model.selection.count == 2 && model.question == nil, "rows state")

        model.askMove()
        try await picture(model, "move-confirmation")
        expect(model.pendingMove != nil && rig.fake.count("move") == 0, "not the move question")
        model.cancel()
        model.clearSelection()

        model.askUnsubscribe("news@gazette.example.com")
        model.filter = ""
        try await picture(model, "unsubscribe-confirmation", down: false)
        expect(model.question != nil && rig.fake.count("send") == 0, "not the unsubscribe question")
        model.cancel()
        model.filter = "a"
        model.askUnsubscribe(longAddress)
        try await picture(model, "page-confirmation", down: true)
        expect(model.question?.address == longAddress, "not the page question")
        await model.confirmUnsubscribe()
        model.filter = "example.test"
        rig.fake.outcome = .redirected(status: 302)
        model.askUnsubscribe("news@gazette.example.com")
        model.filter = ""
        model.askUnsubscribe("news@gazette.example.com")
        await model.confirmUnsubscribe()
        try await picture(model, "asked", down: false)
        expect(model.asked.count == 2 && rig.fake.count("send") == 1, "not the asked state")

        model.select("news@gazette.example.com", true)
        model.select("club@sports.example.test", true)
        rig.fake.answer = [22: "notFound", 1: "refusedByMail", 2: "unknown"]
        model.askMove()
        rig.fake.duringMove = { try? await Task.sleep(for: .milliseconds(700)) }
        let run = Task { await model.confirmMove() }
        await quiet()
        try await picture(model, "moving")
        await run.value
        rig.fake.duringMove = nil
        try await picture(model, "mixed-result")
        expect(model.moveOutcome?.title == "Check in Mail", "not the mixed result")
    }
}
