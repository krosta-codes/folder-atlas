import AppKit
import SwiftUI

// The Email Cleanup page. MailSenders reads, MailActions unsubscribes and moves.

struct EmailCleanupEngine: Sendable {
    var scan: @Sendable (@escaping @Sendable (MailScanProgress) -> Void) async throws -> MailScan
    var send: @Sendable (UnsubscribeRequest) async -> MailUnsubscribeOutcome
    var move: @Sendable ([MailMessageRef], _ mayStartMail: Bool,
                         _ progress: @escaping @Sendable (Int, Int) async -> Bool) async -> MailMoveReport
    var moveConfirmation: @Sendable (Int) -> MailConfirmation
    var mailRunning: @Sendable () -> Bool
    var openURL: @MainActor @Sendable (URL) -> Bool
    var openAccessSettings: @MainActor @Sendable () -> Bool
}

// MARK: - Page data

/// One distinct mail that is not only in Trash.
struct EmailMail: Sendable {
    var bytes: Int64
    var date: Date
    /// Every copy outside Trash. Empty without a Message-ID, because such a mail cannot be moved.
    var copies: [MailMessageRef]
    /// Folder names of the accounts that hold a copy outside Trash.
    var accounts: Set<String> = []
}

struct EmailSender: Identifiable, Sendable {
    var sender: MailSender
    var mails: [EmailMail]
    var size: Int64
    var newest: Date
    /// Mails per account folder, most first. A mail held by two accounts counts in both.
    var accounts: [(folder: String, count: Int)]

    var id: String { sender.address }
    var address: String { sender.address }
    var name: String { sender.name }
    var count: Int { mails.count }

    init?(sender: MailSender, mails: [EmailMail]) {
        guard let newest = mails.map(\.date).max() else { return nil }
        self.sender = sender
        self.mails = mails
        size = mails.reduce(0) { $0 + $1.bytes }
        self.newest = newest
        accounts = Self.perAccount(mails)
    }

    static func perAccount(_ mails: some Sequence<EmailMail>) -> [(folder: String, count: Int)] {
        var counts: [String: Int] = [:]
        for mail in mails { for account in mail.accounts { counts[account, default: 0] += 1 } }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// Copies with the same Message-ID are one mail. A mail that is only in Trash is left out.
    static func list(_ senders: [MailSender]) -> [EmailSender] {
        senders.compactMap { sender in
            var order: [String] = []
            var found: [String: EmailMail] = [:]
            for message in sender.messages where message.box != .trash {
                let key = message.messageID ?? "\(message.account)/\(message.mailbox.joined(separator: "/"))/\(message.number)"
                if found[key] == nil {
                    order.append(key)
                    found[key] = EmailMail(bytes: message.bytes, date: message.date, copies: [])
                }
                found[key]!.bytes = max(found[key]!.bytes, message.bytes)
                found[key]!.date = max(found[key]!.date, message.date)
                found[key]!.accounts.insert(message.account)
                if let id = message.messageID {
                    found[key]!.copies.append(MailMessageRef(accountID: message.account, mailbox: message.mailbox,
                                                             number: message.number, messageID: id))
                }
            }
            return EmailSender(sender: sender, mails: order.map { found[$0]! })
        }
    }
}

/// What a confirmed move will ask Mail to do.
struct EmailMovePlan: Sendable {
    var senders: Int
    /// The copies of each movable mail, with the sender and the position of the mail in that sender's list.
    var mails: [(sender: String, index: Int, copies: [MailMessageRef])]
    var withoutID: Int
    var confirmation = MailConfirmation(question: "", detail: "", button: "")
    var mayStartMail = false
    /// "4 in Work, 1 in Home". Nil with only one account on this Mac.
    var accounts: String?

    var refs: [MailMessageRef] { mails.flatMap(\.copies) }
}

enum EmailMoveVerdict: CaseIterable, Sendable {
    case moved, accepted, partly, unknown, notMoved

    /// Judges one mail from the states of its copies, in the order Mail handled them.
    static func of(_ states: [MailMoveState]) -> EmailMoveVerdict {
        var moved = false, accepted = false, missed = false, unknown = false
        for state in states {
            switch state {
            case .moved: moved = true
            case .accepted: accepted = true
            case .unknown: unknown = true
            // On Gmail a copy is gone once another copy was moved.
            case .skipped(.notFound) where moved || accepted: break
            case .skipped(.inTrash), .skipped(.listedTwice): break
            case .skipped: missed = true
            }
        }
        if unknown { return .unknown }
        if !moved && !accepted { return .notMoved }
        if missed { return .partly }
        return accepted ? .accepted : .moved
    }
}

struct EmailMoveOutcome: Equatable, Sendable {
    var counts: [EmailMoveVerdict: Int] = [:]
    /// Why mails or single copies stayed, with the number of mails.
    var reasons: [String] = []
    var problem: String?

    func count(_ verdict: EmailMoveVerdict) -> Int { counts[verdict] ?? 0 }
    private var total: Int { counts.values.reduce(0, +) }

    var title: String {
        if count(.unknown) > 0 { return "Check in Mail" }
        if total > 0, count(.moved) == total { return "Done" }
        if count(.moved) + count(.accepted) + count(.partly) == 0 { return "Nothing moved" }
        return "Partly done"
    }

    var lines: [String] {
        func mails(_ verdict: EmailMoveVerdict) -> String { EmailCleanupModel.some(count(verdict), "mail") }
        var lines: [String] = []
        if count(.moved) > 0 { lines.append("\(mails(.moved)) moved to Trash.") }
        if count(.accepted) > 0 { lines.append("\(mails(.accepted)) accepted by Mail but not confirmed in Trash.") }
        if count(.partly) > 0 { lines.append("\(mails(.partly)) moved only in part. At least one copy stayed.") }
        if count(.unknown) > 0 { lines.append("\(mails(.unknown)) with an unknown result.") }
        if count(.notMoved) > 0 { lines.append("\(mails(.notMoved)) not moved.") }
        if needsMail { lines.append("Keep Mail open until it has passed this on to your mail server. This can take a while for many mails.") }
        return lines + reasons + (problem.map { [$0] } ?? [])
    }

    /// Mail hands moves to the server on its own, after the app is done.
    var needsMail: Bool { count(.moved) + count(.accepted) + count(.partly) + count(.unknown) > 0 }
    var needsReading: Bool { count(.accepted) + count(.partly) + count(.unknown) > 0 }
}

/// What happened for one sender since the app started.
struct EmailAsked: Equatable, Sendable {
    /// The answer to a one-click request.
    var sent: MailUnsubscribeOutcome?
    /// What the browser or the mail app did.
    var note: String?

    /// A request that may have reached the sender is never sent again.
    var blocksSending: Bool {
        switch sent {
        case nil, .notSent, .refused: false
        default: true
        }
    }
}

// MARK: - Model

@MainActor final class EmailCleanupModel: ObservableObject {
    enum Activity { case reading, moving, sending }
    enum Sort: String, CaseIterable { case mails = "Most mails", size = "Largest", newest = "Newest", name = "Name" }
    struct Question {
        var address: String
        var request: UnsubscribeRequest
        var confirmation: MailConfirmation
    }

#if HEALTH_TEST
    /// Test builds never reach real mail, the network or another app.
    static let shared = EmailCleanupModel(engine: EmailCleanupEngine(
        scan: { _ in MailScan(access: .noMail) }, send: { _ in .notSent },
        move: { await MailMover.shared.move($0, mayStartMail: $1, progress: $2) },
        moveConfirmation: { MailMover.shared.confirmation(count: $0) },
        mailRunning: { false }, openURL: { _ in false }, openAccessSettings: { false }))
#else
    static let shared = EmailCleanupModel(engine: EmailCleanupEngine(
        scan: { try await MailSenders.scan(progress: $0) },
        send: { await MailUnsubscriber.shared.send($0) },
        move: { await MailMover.shared.move($0, mayStartMail: $1, progress: $2) },
        moveConfirmation: { MailMover.shared.confirmation(count: $0) },
        mailRunning: { MailMover.shared.mailIsRunning() },
        openURL: { NSWorkspace.shared.open($0) },
        openAccessSettings: { NSWorkspace.shared.open(TCCService.fullDiskAccess.settingsURL) }))
#endif

    @Published private(set) var activity: Activity?
    /// Nil until the person asks for the senders.
    @Published private(set) var scan: MailScan?
    @Published private(set) var senders: [EmailSender] = []
    @Published private(set) var visible: [EmailSender] = []
    @Published var filter = "" { didSet { if filter != oldValue { question = nil; arrange() } } }
    @Published var sort = Sort.mails { didSet { if sort != oldValue { question = nil; arrange() } } }
    @Published private(set) var selection: Set<String> = []
    @Published private(set) var question: Question?
    @Published private(set) var sendingTo: String?
    @Published private(set) var asked: [String: EmailAsked] = [:]
    @Published private(set) var pendingMove: EmailMovePlan?
    @Published private(set) var moveOutcome: EmailMoveOutcome?
    @Published private(set) var scanProgress = MailScanProgress(done: 0, total: 0)
    @Published private(set) var mailsHandled = 0
    @Published private(set) var mailsToHandle = 0
    @Published private(set) var stopping = false
    @Published private(set) var note: String?

    /// True while mail is moved or a request is sent, so the app must not be replaced.
    var running: Bool { activity == .moving || activity == .sending }

    private let engine: EmailCleanupEngine
    private var scanTask: Task<Void, Never>?
    private var readings = 0
    private var visibleAddresses: Set<String> = []
    private var severalAccounts = false

    init(engine: EmailCleanupEngine) {
        self.engine = engine
    }

    var hiddenSelected: Int { selection.subtracting(visibleAddresses).count }
    var mailCount: Int { senders.reduce(0) { $0 + $1.count } }
    var totalSize: Int64 { senders.reduce(0) { $0 + $1.size } }

    // MARK: Reading

    /// Reads once. Leaving the page does not end it.
    func read() async {
        guard activity == nil else { return }
        activity = .reading
        note = nil
        question = nil
        pendingMove = nil
        scanProgress = MailScanProgress(done: 0, total: 0)
        readings += 1
        let number = readings, engine = engine
        let task = Task {
            do {
                let found = try await engine.scan { progress in
                    Task { @MainActor in self.show(progress, of: number) }
                }
                try Task.checkCancellation()
                scan = found
                senders = EmailSender.list(found.senders)
                severalAccounts = Set(senders.flatMap { $0.accounts.map(\.folder) }).count > 1
                selection = []
                moveOutcome = nil
                arrange()
                announce(found.access == .readable ? "\(Self.some(senders.count, "sender")) listed." : "No mail could be read.")
            } catch {
                note = error is CancellationError ? "Reading was stopped." : "The mail could not be read."
                if scan != nil { note! += " The list is from the reading before." }
                announce(note!)
            }
        }
        scanTask = task
        await task.value
        scanTask = nil
        activity = nil
    }

    private func show(_ progress: MailScanProgress, of number: Int) {
        if number == readings, activity == .reading, progress.done >= scanProgress.done { scanProgress = progress }
    }

    func stopReading() { scanTask?.cancel() }

    func openAccessSettings() {
        note = engine.openAccessSettings() ? nil : "System Settings could not be opened."
    }

    private func arrange() {
        let query = filter.trimmingCharacters(in: .whitespaces)
        var list = senders
        let named = Set((scan?.accounts ?? [:]).filter { $0.value.localizedCaseInsensitiveContains(query) }.keys)
        if !query.isEmpty {
            list = list.filter {
                $0.address.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query)
                    || $0.accounts.contains { named.contains($0.folder) }
            }
        }
        switch sort {
        case .mails: list.sort { $0.count != $1.count ? $0.count > $1.count : $0.address < $1.address }
        case .size: list.sort { $0.size != $1.size ? $0.size > $1.size : $0.address < $1.address }
        case .newest: list.sort { $0.newest != $1.newest ? $0.newest > $1.newest : $0.address < $1.address }
        case .name:
            list.sort {
                let order = ($0.name.isEmpty ? $0.address : $0.name)
                    .localizedStandardCompare($1.name.isEmpty ? $1.address : $1.name)
                return order == .orderedSame ? $0.address < $1.address : order == .orderedAscending
            }
        }
        visible = list
        visibleAddresses = Set(list.map(\.address))
    }

    // MARK: Unsubscribe

    /// What may be asked of one sender. A one-click request needs both DKIM facts, otherwise the link is a page.
    nonisolated static func unsubscribeRequest(for sender: MailSender) -> UnsubscribeRequest? {
        let method: UnsubscribeMethod
        var post = false
        switch sender.unsubscribe {
        case .oneClick(let url):
            post = sender.unsubscribeDKIM?.signatureCoversUnsubscribe == true
                && sender.unsubscribeDKIM?.serverReportedPass == true
            method = post ? .oneClick(url) : .web(url)
        case .web(let url): method = .web(url)
        case .mail(let target): method = .mail(address: target.address, subject: target.subject, body: target.body)
        case .none: return nil
        }
        return UnsubscribeRequest(sender: sender.address, method: method, hasPostHeader: post,
                                  seenOnlyInJunk: sender.onlyInJunk)
    }

    /// The same link as a web page, offered when the server did not take the request.
    private func browserRequest(for sender: MailSender) -> UnsubscribeRequest? {
        guard asked[sender.address]?.sent?.offersBrowser == true, var request = Self.unsubscribeRequest(for: sender),
              case .oneClick(let url) = request.method else { return nil }
        request.method = .web(url)
        request.hasPostHeader = false
        return request
    }

    /// Why there is no button although something could be expected.
    static func refusal(for sender: MailSender) -> String? {
        if sender.onlyInJunk { return MailUnsubscribeRefusal.junkOnly.text }
        guard let request = unsubscribeRequest(for: sender),
              case .refused(let reason) = MailUnsubscribeRules.step(request) else { return nil }
        return reason.text
    }

    /// The request behind the sender's button, or nil when there is none.
    func offer(for sender: MailSender) -> (title: String, request: UnsubscribeRequest)? {
        let request: UnsubscribeRequest
        if asked[sender.address]?.blocksSending == true {
            guard let page = browserRequest(for: sender) else { return nil }
            request = page
        } else {
            guard let found = Self.unsubscribeRequest(for: sender) else { return nil }
            request = found
        }
        let again = asked[sender.address]?.note != nil
        switch MailUnsubscribeRules.step(request) {
        case .post: return ("Unsubscribe…", request)
        case .openInBrowser: return (again ? "Open page again…" : "Open unsubscribe page…", request)
        case .compose: return (again ? "Write mail again…" : "Write unsubscribe mail…", request)
        case .refused: return nil
        }
    }

    func askUnsubscribe(_ address: String) {
        guard activity == nil, let row = senders.first(where: { $0.address == address }),
              let offer = offer(for: row.sender),
              let confirmation = MailUnsubscribeRules.confirmation(offer.request) else { return }
        pendingMove = nil
        question = Question(address: address, request: offer.request, confirmation: confirmation)
    }

    func confirmUnsubscribe() async {
        guard activity == nil, let chosen = question else { return }
        question = nil
        var record = asked[chosen.address] ?? EmailAsked()
        switch MailUnsubscribeRules.step(chosen.request) {
        case .post:
            activity = .sending
            sendingTo = chosen.address
            let engine = engine
            let outcome = await engine.send(chosen.request)
            record.sent = outcome
            sendingTo = nil
            activity = nil
            announce(outcome.text)
        case .openInBrowser(let url):
            record.note = engine.openURL(url)
                ? "The page was opened in your browser. You are not unsubscribed until you finish there."
                : "The page could not be opened."
            announce(record.note!)
        case .compose(let url):
            record.note = engine.openURL(url)
                ? "A mail was prepared. Nothing is sent until you send it."
                : "No mail app could be opened."
            announce(record.note!)
        case .refused:
            return
        }
        asked[chosen.address] = record
    }

    // MARK: Selection and move

    func select(_ address: String, _ on: Bool) {
        guard activity == nil, pendingMove == nil else { return }
        if on { selection.insert(address) } else { selection.remove(address) }
    }

    func clearSelection() {
        guard activity == nil else { return }
        selection = []
        pendingMove = nil
    }

    func plan() -> EmailMovePlan {
        var plan = EmailMovePlan(senders: 0, mails: [], withoutID: 0)
        for row in senders where selection.contains(row.address) {
            plan.senders += 1
            for (index, mail) in row.mails.enumerated() {
                if mail.copies.isEmpty { plan.withoutID += 1 } else { plan.mails.append((row.address, index, mail.copies)) }
            }
        }
        return plan
    }

    var selectionSummary: String {
        guard !selection.isEmpty else { return "No senders selected" }
        let plan = plan(), hidden = hiddenSelected
        var text = Self.some(plan.senders, "sender") + " selected"
        if hidden > 0 { text += ", \(hidden.formatted()) hidden by the filter" }
        text += ". " + Self.some(plan.mails.count + plan.withoutID, "mail") + "."
        if plan.withoutID > 0 { text += " " + Self.withoutID(plan.withoutID) }
        return text
    }

    static func withoutID(_ count: Int) -> String {
        "\(some(count, "mail")) cannot be moved: \(count == 1 ? "it has" : "they have") no Message-ID."
    }

    func askMove() {
        guard activity == nil, !selection.isEmpty else { return }
        var plan = plan()
        guard !plan.mails.isEmpty else { return }
        question = nil
        moveOutcome = nil
        let running = engine.mailRunning()
        let base = engine.moveConfirmation(plan.mails.count)
        // Mail may only be started when the text on screen says so.
        plan.mayStartMail = !running && base.detail.contains("will be opened")
        let from = "From \(Self.some(plan.senders, "sender")), including mails in Archive and other folders. "
        plan.confirmation = MailConfirmation(question: base.question, detail: from + base.detail, button: base.button)
        let chosen = plan.mails.reduce(into: [String: Int]()) { counts, mail in
            for account in Set(mail.copies.map(\.accountID)) { counts[account, default: 0] += 1 }
        }
        plan.accounts = accountText(chosen.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { ($0.key, $0.value) })
        pendingMove = plan
    }

    /// Nil when all listed mail is in one account, because then it says nothing.
    func accountText(_ counts: [(folder: String, count: Int)]) -> String? {
        guard severalAccounts, !counts.isEmpty else { return nil }
        return counts.map { "\($0.count.formatted()) in \(scan?.accounts[$0.folder] ?? "an account without a name")" }.joined(separator: ", ")
    }

    func cancel() {
        question = nil
        pendingMove = nil
    }

    func confirmMove() async {
        guard activity == nil, let plan = pendingMove else { return }
        pendingMove = nil
        activity = .moving
        stopping = false
        mailsHandled = 0
        mailsToHandle = plan.mails.count
        var ends: [Int] = []
        for mail in plan.mails { ends.append((ends.last ?? 0) + mail.copies.count) }
        let engine = engine, marks = ends
        let report = await engine.move(plan.refs, plan.mayStartMail) { done, _ in
            await self.step(marks.count { $0 <= done })
        }
        finish(plan, report)
        activity = nil
        announce(([moveOutcome?.title ?? ""] + (moveOutcome?.lines ?? [])).joined(separator: ". "))
    }

    private func step(_ handled: Int) -> Bool {
        mailsHandled = max(mailsHandled, handled)
        return !stopping
    }

    func stopMoving() {
        if activity == .moving { stopping = true }
    }

    /// Only confirmed moved mails leave the list.
    private func finish(_ plan: EmailMovePlan, _ report: MailMoveReport) {
        var outcome = EmailMoveOutcome()
        var gone: [String: Set<Int>] = [:]
        var reasons: [String: Int] = [:]
        var offset = 0
        for mail in plan.mails {
            let range = offset..<offset + mail.copies.count
            offset = range.upperBound
            let states = range.map { report.results.indices.contains($0) ? report.results[$0].state : .unknown }
            let verdict = EmailMoveVerdict.of(states)
            outcome.counts[verdict, default: 0] += 1
            if verdict == .moved { gone[mail.sender, default: []].insert(mail.index) }
            if verdict == .notMoved || verdict == .partly {
                let texts = states.compactMap { state -> String? in
                    if case .skipped(let reason) = state, reason != .notTried { return reason.text }
                    return nil
                }
                for text in Set(texts) { reasons[text, default: 0] += 1 }
            }
        }
        outcome.reasons = reasons.sorted { $0.key < $1.key }.map { "Reason for \(Self.some($0.value, "mail")): \($0.key)" }
        outcome.problem = report.problem?.text
        senders = senders.compactMap { row in
            guard let indices = gone[row.address] else { return row }
            return EmailSender(sender: row.sender,
                               mails: row.mails.enumerated().filter { !indices.contains($0.offset) }.map(\.element))
        }
        selection = []
        moveOutcome = outcome
        arrange()
    }

    // MARK: Words

    nonisolated static func some(_ count: Int, _ word: String) -> String {
        "\(count.formatted()) \(count == 1 ? word : word + "s")"
    }

    /// Why files are missing from the list. The person's own mail is left out on purpose and not counted.
    static func unread(_ scan: MailScan) -> [String] {
        let words: [MailSkip: String] = [
            .notDownloaded: "not downloaded to this Mac", .unreadable: "could not be opened",
            .malformed: "not a readable mail file", .headerIncomplete: "header lines incomplete",
            .headerTooLong: "header lines unusually long", .noSender: "no usable sender address",
            .notRegularFile: "not a normal file", .notListed: "left over on this Mac, Mail no longer lists it",
        ]
        return MailSkip.allCases.compactMap { skip in
            guard let text = words[skip], let count = scan.skipped[skip], count > 0 else { return nil }
            return "\(some(count, "file")): \(text)"
        }
    }

    static func unreadSummary(_ scan: MailScan) -> String? {
        let files = scan.skipped.filter { $0.key != .ownMail && $0.key != .notListed }.values.reduce(0, +)
        var parts: [String] = []
        if files > 0 { parts.append("\(some(files, "file")) could not be read") }
        if let old = scan.skipped[.notListed], old > 0 { parts.append("\(some(old, "old file")) left out") }
        if scan.foldersSkipped > 0 { parts.append("\(some(scan.foldersSkipped, "folder")) skipped") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func announce(_ text: String) {
        let app: NSApplication? = NSApp
        guard let app else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

// MARK: - View

struct EmailCleanupPane: View {
    @ObservedObject var model: EmailCleanupModel

    private static let surface = Color(red: 0.055, green: 0.076, blue: 0.14)

    var body: some View {
        // Each state has its own scroll view, so a question always starts at the top.
        Group {
            if model.activity == .moving {
                page { title; moving }
            } else if let plan = model.pendingMove {
                page { title; confirmation(plan) }
            } else if model.activity == .reading {
                page { title; reading }
            } else if let scan = model.scan {
                page { results(scan) }
            } else {
                page { title; start }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func page(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18, content: content)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
        }.atlasPage()
    }

    private var title: some View {
        Label("Email Cleanup", systemImage: "envelope.open.fill").font(.largeTitle.bold())
            .accessibilityAddTraits(.isHeader)
    }

    private func text(_ value: String) -> some View {
        Text(value).lineSpacing(3).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 480, alignment: .leading)
    }

    private func quiet(_ value: String) -> some View {
        text(value).foregroundStyle(.secondary)
    }

    private func panel(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .atlasPanel()
            .accessibilityElement(children: .contain)
    }

    private func heading(_ value: String) -> some View {
        Text(value).font(.title3.bold()).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var noteLine: some View {
        if let note = model.note { Label(note, systemImage: "info.circle").fixedSize(horizontal: false, vertical: true) }
    }

    // MARK: Before and while reading

    @ViewBuilder private var start: some View {
        AtlasHero(symbol: "envelope.open.fill").frame(maxWidth: .infinity)
        panel {
            heading("See who fills your mailbox")
            text("The list shows each sender with the number and size of their mails. From there you can unsubscribe or move mails to Trash.")
            quiet("Only mail that Apple Mail has downloaded to this Mac is read, and of each mail only the header lines. Listing senders sends nothing and needs no account sign-in.")
            Button("List senders") { Task { await model.read() } }
                .buttonStyle(.borderedProminent).controlSize(.large).tint(.teal).padding(.top, 4)
        }
        noteLine
    }

    private var reading: some View {
        panel {
            heading("Reading header lines…")
            if model.scanProgress.total > 0 {
                ProgressView(value: Double(min(model.scanProgress.done, model.scanProgress.total)),
                             total: Double(model.scanProgress.total))
                    .tint(.teal).accessibilityLabel("Reading mail")
                quiet("\(model.scanProgress.done.formatted()) of \(model.scanProgress.total.formatted()) mail files")
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Looking for mail files")
                quiet("Looking for mail files")
            }
            Button("Stop") { model.stopReading() }.accessibilityLabel("Stop reading mail")
        }
    }

    // MARK: Results

    @ViewBuilder private func results(_ scan: MailScan) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { title.fixedSize(); Spacer(); readAgain }
            VStack(alignment: .leading, spacing: 8) { title; readAgain }
        }
        noteLine
        switch scan.access {
        case .noAccess:
            panel {
                heading("Full Disk Access needed")
                text("macOS does not let Folder Atlas open the Mail folder. Turn on Folder Atlas under Full Disk Access, then press Read again.")
                quiet("If nothing changes, quit Folder Atlas and open it again.")
                Button("Open Full Disk Access Settings") { model.openAccessSettings() }
                    .buttonStyle(.borderedProminent).controlSize(.large).tint(.teal)
            }
        case .noMail:
            panel {
                heading("No Apple Mail data")
                text("This account has no Apple Mail data on this Mac. Mail that you read only in a browser or another app is not listed.")
            }
        case .readable:
            if let outcome = model.moveOutcome { moved(outcome) }
            if model.senders.isEmpty {
                panel {
                    heading("No senders")
                    text(MailScan.coverageNote)
                    quiet("Your own sent mail, drafts and mails that are only in Trash are left out.")
                    unread(scan)
                }
            } else {
                overview(scan)
                LazyVStack(alignment: .leading, spacing: 10, pinnedViews: .sectionHeaders) {
                    Section {
                        if model.visible.isEmpty { quiet("No sender matches the filter.") }
                        ForEach(model.visible) { row($0) }
                    } header: { controls }
                }
            }
        }
    }

    private var readAgain: some View {
        Button("Read again") { Task { await model.read() } }.disabled(model.activity != nil)
            .accessibilityLabel("Read the mail again")
    }

    private func overview(_ scan: MailScan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(EmailCleanupModel.some(model.mailCount, "mail")) from \(EmailCleanupModel.some(model.senders.count, "sender"))")
                .font(.title3.bold())
            quiet("\(model.totalSize.formatted(.byteCount(style: .file))) of mail files on this Mac, without attachments stored separately.")
            quiet(MailScan.coverageNote)
            unread(scan)
        }
    }

    @ViewBuilder private func unread(_ scan: MailScan) -> some View {
        if let summary = EmailCleanupModel.unreadSummary(scan) {
            DisclosureGroup(summary) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(EmailCleanupModel.unread(scan), id: \.self) { quiet($0) }
                    if scan.foldersSkipped > 0 { quiet("Skipped folders are links or could not be opened. Their mail is missing.") }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
            }.foregroundStyle(.secondary).frame(maxWidth: 480, alignment: .leading)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { search.frame(minWidth: 220, maxWidth: 320); Spacer(); order }
                VStack(alignment: .leading, spacing: 8) { search; order }
            }
            HStack(spacing: 12) {
                Text(model.selectionSummary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !model.selection.isEmpty {
                    Button("Clear selection") { model.clearSelection() }.fixedSize()
                }
                Button("Move to Trash…") { model.askMove() }.fixedSize()
                    .buttonStyle(.borderedProminent).tint(.teal)
                    .disabled(model.activity != nil || model.plan().mails.isEmpty)
                    .accessibilityLabel("Move the mails of the selected senders to Trash")
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        // Opaque, because rows scroll under it.
        .background(Self.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.14)))
    }

    private var search: some View {
        TextField("Filter by name, address or account", text: $model.filter).textFieldStyle(.roundedBorder)
            .accessibilityLabel("Filter senders by name, address or account")
    }

    private var order: some View {
        Picker("Sort by", selection: $model.sort) {
            ForEach(EmailCleanupModel.Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.menu).fixedSize()
    }

    private func row(_ row: EmailSender) -> some View {
        let offer = model.offer(for: row.sender)
        let record = model.asked[row.address]
        let asking = model.question?.address == row.address ? model.question : nil
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Toggle("Select \(row.address)", isOn: Binding(get: { model.selection.contains(row.address) },
                                                             set: { model.select(row.address, $0) }))
                    .toggleStyle(.checkbox).labelsHidden().tint(.teal).padding(.top, 2)
                    .disabled(model.activity != nil)
                VStack(alignment: .leading, spacing: 4) {
                    if !row.name.isEmpty { Text(row.name).font(.headline).lineLimit(2).help(row.name) }
                    Text(row.address).font(row.name.isEmpty ? .headline : .body)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(row.address)
                    Text("\(EmailCleanupModel.some(row.count, "mail")), \(row.size.formatted(.byteCount(style: .file))), newest \(row.newest.formatted(date: .abbreviated, time: .omitted))")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let accounts = model.accountText(row.accounts) {
                        Label(accounts, systemImage: "tray").font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).accessibilityLabel("Accounts: \(accounts)")
                    }
                    if row.sender.onlyInJunk {
                        Label("Only in Junk", systemImage: "xmark.bin").font(.callout.weight(.semibold)).foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let offer, asking == nil {
                    Button(offer.title) { model.askUnsubscribe(row.address) }.fixedSize()
                        .disabled(model.activity != nil)
                        .accessibilityLabel("\(offer.title.replacingOccurrences(of: "…", with: "")) for \(row.address)")
                }
            }
            Group {
                if let refusal = EmailCleanupModel.refusal(for: row.sender) {
                    quiet(refusal).font(.callout)
                }
                if model.sendingTo == row.address {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text("Sending one request…")
                    }.accessibilityElement(children: .combine)
                }
                if let record { status(record) }
                if let asking { ask(asking) }
            }.padding(.leading, 28)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func status(_ record: EmailAsked) -> some View {
        if let sent = record.sent {
            let accepted = if case .accepted = sent { true } else { false }
            Label {
                text((accepted ? "Request sent. " : "") + sent.text).textSelection(.enabled)
            } icon: {
                Image(systemName: accepted ? "paperplane.fill" : "exclamationmark.circle")
                    .foregroundStyle(accepted ? Color.mint : .orange)
            }
        }
        if let note = record.note {
            Label { text(note) } icon: { Image(systemName: "info.circle") }
        }
    }

    private func ask(_ question: EmailCleanupModel.Question) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text(question.confirmation.question).font(.headline).fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            text(question.confirmation.detail)
            buttons(question.confirmation.button, label: "\(question.confirmation.button) for \(question.address)") {
                await model.confirmUnsubscribe()
            }
        }
    }

    private func buttons(_ title: String, label: String, _ run: @escaping @MainActor () async -> Void) -> some View {
        HStack(spacing: 10) {
            Button("Cancel", role: .cancel) { model.cancel() }.keyboardShortcut(.cancelAction)
            Button(title) { Task { await run() } }.buttonStyle(.borderedProminent).tint(.teal)
                .disabled(model.activity != nil).accessibilityLabel(label)
        }
    }

    // MARK: Move

    private func confirmation(_ plan: EmailMovePlan) -> some View {
        let chosen = Set(plan.mails.map(\.sender))
        let addresses = model.senders.map(\.address).filter(chosen.contains)
        return panel {
            if plan.withoutID > 0 {
                Label { text(EmailCleanupModel.withoutID(plan.withoutID) + (plan.withoutID == 1 ? " It stays where it is." : " They stay where they are.")) }
                    icon: { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange) }
            }
            heading(plan.confirmation.question)
            if let accounts = plan.accounts {
                Label { Text(accounts).font(.headline).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "tray").foregroundStyle(.teal) }
                    .accessibilityElement(children: .ignore).accessibilityLabel("Accounts: \(accounts)")
            }
            text(plan.confirmation.detail)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(addresses.prefix(6), id: \.self) { Text($0).lineLimit(3).truncationMode(.middle).help($0) }
                if addresses.count > 6 { quiet("and \((addresses.count - 6).formatted()) more") }
            }.padding(.leading, 12)
            buttons(plan.confirmation.button, label: "\(plan.confirmation.button) to Trash") { await model.confirmMove() }
                .padding(.top, 4)
        }
    }

    private var moving: some View {
        panel {
            heading("Moving mails to Trash…")
            ProgressView(value: Double(model.mailsHandled), total: Double(max(1, model.mailsToHandle)))
                .tint(.teal).accessibilityLabel("Moving mails")
            quiet("\(model.mailsHandled.formatted()) of \(EmailCleanupModel.some(model.mailsToHandle, "mail")) handled.")
            quiet("Keep Mail open. If you close the lid or the Mac sleeps, this pauses and goes on when the Mac is awake.")
            if model.stopping {
                text("Stopping after the current group of up to \(MailMover.chunkSize). Mails already moved stay in Trash.")
            } else {
                Button("Stop") { model.stopMoving() }.accessibilityLabel("Stop moving after the current group")
            }
        }
    }

    private func moved(_ outcome: EmailMoveOutcome) -> some View {
        panel {
            Label { Text(outcome.title) } icon: {
                if outcome.title == "Done" { Image(systemName: "checkmark.circle.fill").atlasCelebrate() }
                else { Image(systemName: "exclamationmark.circle.fill") }
            }
                .font(.title3.bold()).accessibilityAddTraits(.isHeader)
                .foregroundStyle(outcome.title == "Done" ? Color.mint : .orange)
            ForEach(outcome.lines, id: \.self) { text($0).textSelection(.enabled) }
            if outcome.needsReading { quiet("Mails that are not confirmed stay in the list. Press Read again to see the current state.") }
        }
    }
}
