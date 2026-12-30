import Foundation
import MCP
import MailAutomation
import MailFixtures
import MailStore
import Testing

@testable import MailMCPKit

@Suite("Undo")
final class UndoTests {
    let h: Harness
    init() throws { h = try Harness() }
    deinit { h.remove() }

    var icloudInbox: MailboxTarget { MailboxTarget(accountID: h.fixture.icloud, path: "INBOX") }

    /// Moves and trashes land in the fixture like Mail records them: a new row in the target mailbox.
    func simulateMail() {
        let fixture = h.fixture
        let boxes = ["INBOX": fixture.inbox, "Archive": fixture.archive, "Deleted Messages": fixture.trash]
        h.automation.onMove = { ids, target in
            for id in ids { _ = try? fixture.store.moveMessage(id, to: boxes[target.path]!) }
        }
        h.automation.onTrash = { ids, _ in
            for id in ids { _ = try? fixture.store.moveMessage(id, to: fixture.trash) }
        }
    }

    @Test func undoesAMove() async throws {
        simulateMail()
        let kickoff = h.id("kickoff")
        let moved = try await h.json("move_messages", ["ids": [.int(Int(kickoff))], "to_mailbox": "archive"])
        let changeID = try #require(moved["change_id"] as? String)
        let newID = Int64((moved["new_ids"] as? [String: Int])?[String(kickoff)] ?? 0)

        let list = try await h.json("undo_change")
        let latest = (list["changes"] as? [[String: Any]])?.first
        #expect(latest?["change_id"] as? String == changeID)
        #expect(latest?["kind"] as? String == "move" && latest?["to"] as? [String] == ["Archive"])

        let dry = try await h.json("undo_change", ["action": "undo", "dry_run": true])
        #expect((dry["would_restore"] as? [[String: Any]])?.first?["ids"] as? [Int] == [Int(newID)])
        #expect(h.automation.calls.count == 1)

        let undone = try await h.json("undo_change", ["action": "undo"])
        #expect(undone["undone"] as? String == changeID && undone["restored"] as? Int == 1)
        let archive = MailboxTarget(accountID: h.fixture.icloud, path: "Archive")
        #expect(h.automation.calls.last == .move([newID], archive, icloudInbox))
        #expect(h.automation.unguardedChanges == 0)

        let again = await h.call("undo_change", ["action": "undo", "change_id": .string(changeID)])
        #expect(again.isError && again.text.contains("already undone"))
        #expect(await h.call("undo_change", ["action": "undo"]).text.contains("Nothing to undo"))
    }

    @Test func undoesATrash() async throws {
        simulateMail()
        let receipt = h.id("receipt")
        let trashed = try await h.json("trash_messages", ["ids": [.int(Int(receipt))]])
        #expect(trashed["trashed"] as? Int == 1 && trashed["change_id"] != nil)
        let undone = try await h.json("undo_change", ["action": "undo"])
        #expect(undone["restored"] as? Int == 1)
        guard case .move(let ids, let from, let to) = h.automation.calls.last else {
            Issue.record("expected a move out of Trash")
            return
        }
        #expect(ids.count == 1 && ids[0] != receipt)
        #expect(from.path == "Deleted Messages" && to == icloudInbox)
    }

    @Test func undoesFlagsAndReadState() async throws {
        let kickoff = h.id("kickoff"), invoice = h.id("invoice")
        // kickoff: unread, no flag. invoice: read, red flag.
        _ = try await h.json("update_messages", ["ids": [.int(Int(kickoff)), .int(Int(invoice))], "read": true, "flag_color": "green"])
        _ = try await h.json("undo_change", ["action": "undo"])
        let restores = h.automation.calls.dropFirst()
        #expect(restores.contains(.setState([kickoff], icloudInbox, false, false, nil)))
        #expect(restores.contains(.setState([invoice], icloudInbox, true, nil, .red)))
        #expect(restores.count == 2)
    }

    @Test func readOnlyStateChangeRestoresOnlyRead() async throws {
        _ = try await h.json("update_messages", ["ids": [.int(Int(h.id("invoice")))], "read": false])
        _ = try await h.json("undo_change", ["action": "undo"])
        #expect(h.automation.calls.last == .setState([h.id("invoice")], icloudInbox, true, nil, nil))
    }

    @Test func journalHoldsNoSubjects() async throws {
        simulateMail()
        _ = try await h.json("move_messages", ["ids": [.int(Int(h.id("invoice")))], "to_mailbox": "archive"])
        let text = try String(contentsOf: h.support.appending(path: "changes.json"), encoding: .utf8)
        #expect(!text.contains("Invoice 42") && !text.contains("carol"))
        let mode = try FileManager.default.attributesOfItem(atPath: h.support.appending(path: "changes.json").path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func journalKeepsTheLatestRecords() throws {
        let journal = ChangeJournal(url: h.support.appending(path: "capped.json"), limit: 3)
        for n in 0..<5 {
            journal.record(ChangeRecord(
                id: "c-\(n)", client: nil, tool: "move_messages", kind: .move,
                items: [.init(messageID: "m\(n)@x", accountID: "a", from: "INBOX", to: "Archive")]))
        }
        #expect(journal.records().map(\.id) == ["c-4", "c-3", "c-2"])
    }
}

@Suite("Authenticity tool")
final class AuthenticityToolTests {
    let h: Harness
    init() throws { h = try Harness() }
    deinit { h.remove() }

    @Test func checksFixtureMessages() async throws {
        var forged = FixtureMessage(
            subject: "Verify your account", from: EmailAddress(address: "security@alice-martin.test", name: "alice@example.test"),
            to: [StandardFixture.me], date: Date(), mailbox: h.fixture.inbox, body: "",
            html: #"<a href="https://evil.test/login">https://example.test/account</a>"#)
        forged.extraHeaders = ["Authentication-Results: mx.icloud.test; spf=fail smtp.mailfrom=evil.test; dkim=none; dmarc=fail header.from=alice-martin.test"]
        let id = try h.fixture.store.addMessage(forged)
        let json = try await h.json("check_authenticity", ["ids": [.int(Int(id)), .int(Int(h.id("kickoff"))), .int(Int(h.id("pending")))]])
        let messages = json["messages"] as? [[String: Any]] ?? []
        #expect(messages.count == 3)
        #expect(messages[0]["verdict"] as? String == "fail" && messages[0]["dmarc"] as? String == "fail")
        let codes = (messages[0]["findings"] as? [[String: Any]] ?? []).compactMap { $0["code"] as? String }
        #expect(codes.contains("display_name_spoof") && codes.contains("link_mismatch") && codes.contains("first_contact"))
        // Alice has written before; the fixture records no authentication.
        let kickoffCodes = (messages[1]["findings"] as? [[String: Any]] ?? []).compactMap { $0["code"] as? String }
        #expect(kickoffCodes == ["no_authentication"])
        #expect(messages[2]["note"] as? String != nil)
        #expect(await h.call("check_authenticity", ["ids": []]).isError)
    }
}

@Suite("Contacts")
final class ContactToolTests {
    let h: Harness
    init() throws { h = try Harness() }
    deinit { h.remove() }

    @Test func findsContactsAndCorrespondents() async throws {
        let json = try await h.json("find_contact", ["query": "alice"])
        let cards = json["contacts"] as? [[String: Any]] ?? []
        #expect(cards.first?["name"] as? String == "Alice Martin")
        let people = json["correspondents"] as? [[String: Any]] ?? []
        #expect(people.first?["address"] as? String == "alice@example.test")
        #expect(people.first?["received"] as? Int == 2 && people.first?["sent"] as? Int == 1)
        #expect(people.first?["name"] as? String == "Alice Martin")
    }

    @Test func searchesNamesAndSkipsOwnAddresses() async throws {
        var json = try await h.json("find_contact", ["query": "Billing"])
        #expect((json["correspondents"] as? [[String: Any]])?.compactMap { $0["address"] as? String } == ["carol@shop.test"])
        json = try await h.json("find_contact", ["query": "icloud.test"])
        #expect((json["correspondents"] as? [[String: Any]])?.isEmpty == true)
        #expect(await h.call("find_contact", ["query": "a"]).isError)
    }

    @Test func explainsWhenContactsAreUnavailable() async throws {
        struct Denied: ContactsProviding {
            func search(_ text: String, limit: Int) async -> ContactsLookup { .unavailable("no access") }
        }
        let toolbox = MailToolbox(
            store: try h.fixture.openStore(), automation: h.automation, activity: nil, changes: nil, schedule: nil, contacts: Denied())
        let result = await toolbox.call("find_contact", arguments: ["query": "dan"])
        let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
        #expect(text.contains("no access") && text.contains("dan@example.test"))
    }
}

@Suite("Extract fields tool")
final class ExtractFieldsToolTests {
    let h: Harness
    init() throws { h = try Harness() }
    deinit { h.remove() }

    @Test func findsFieldsAndInvites() async throws {
        var shipping = FixtureMessage(
            subject: "Your order has shipped", from: EmailAddress(address: "ship@shop.test"), to: [StandardFixture.me],
            date: Date(), mailbox: h.fixture.inbox, body: "Track your UPS parcel: 1Z999AA10123456784\nOrder number: A12345")
        let shipped = try h.fixture.store.addMessage(shipping)
        shipping.subject = "Invitation: Roadmap review"
        shipping.body = "You are invited."
        shipping.attachments = [("invite.ics", "text/calendar", Data("BEGIN:VCALENDAR\nMETHOD:REQUEST\nBEGIN:VEVENT\nSUMMARY:Roadmap review\nDTSTART:20261020T120000Z\nEND:VEVENT\nEND:VCALENDAR\n".utf8))]
        let invite = try h.fixture.store.addMessage(shipping)
        let json = try await h.json(
            "extract_fields", ["ids": [.int(Int(shipped)), .int(Int(invite)), .int(Int(h.id("kickoff")))]])
        #expect(json["searched"] as? Int == 3 && json["with_fields"] as? Int == 2)
        let messages = json["messages"] as? [[String: Any]] ?? []
        let first = messages.first { ($0["id"] as? NSNumber)?.int64Value == shipped }?["fields"] as? [[String: Any]] ?? []
        #expect(first.contains { $0["kind"] as? String == "tracking" && $0["carrier"] as? String == "UPS" })
        #expect(first.contains { $0["kind"] as? String == "booking" && $0["value"] as? String == "A12345" })
        let event = (messages.first { ($0["id"] as? NSNumber)?.int64Value == invite }?["fields"] as? [[String: Any]])?
            .first { $0["kind"] as? String == "event" }
        #expect(event?["value"] as? String == "Roadmap review" && event?["method"] as? String == "REQUEST")
        let onlyCodes = try await h.json("extract_fields", ["ids": [.int(Int(shipped))], "kinds": ["code"]])
        #expect(onlyCodes["with_fields"] as? Int == 0)
        #expect(await h.call("extract_fields", ["kinds": ["parcels"]]).isError)
    }
}

@Suite("Mail setup tool")
final class MailSetupToolTests {
    let h: Harness
    init() throws { h = try Harness() }
    deinit { h.remove() }

    @Test func readsRulesVIPsSmartMailboxesAndSignatures() async throws {
        let store = h.fixture.store
        let icloud = h.fixture.icloud
        try store.writeMailData("SyncedRules.plist", plist: [[
            "RuleId": "R1", "RuleName": "Newsletters", "AllCriteriaMustBeSatisfied": false, "AutoResponseType": 0,
            "Criteria": [["CriterionUniqueId": "c1", "Header": "From", "Expression": "news@letters.test"],
                         ["CriterionUniqueId": "c2", "Header": "Subject", "Expression": "digest", "Qualifier": "BeginsWith"]],
            "MailboxURL": "imap://\(icloud)/Archive", "CopyToMailboxURL": "imap://\(icloud)/Archive",
            "ShouldTransferMessage": true, "ShouldCopyMessage": false, "MarkRead": true, "MarkFlagged": false,
            "Deletes": false, "StopEvaluatingRules": true, "TimeStamp": 1,
        ]])
        try store.writeMailData("VIPs.plist", plist: ["ABCDEF01-0000-0000-0000-000000000001": ["Name": "Alice", "EmailAddresses": ["alice@example.test"]]])
        try store.writeMailData("SyncedSmartMailboxes.plist", plist: [[
            "MailboxID": "S1", "MailboxName": "Unread work", "MailboxAllCriteriaMustBeSatisfied": true, "MailboxChildren": [],
            "MailboxCriteria": [["CriterionUniqueId": "x", "Header": "NotInTrashMailbox", "Name": "x"],
                                ["CriterionUniqueId": "y", "Header": "From", "Expression": "example.test"]],
        ]])
        try store.writeMailData("Signatures/AllSignatures.plist", plist: [["SignatureUniqueId": "SIG1", "SignatureName": "Work", "SignatureIsRich": true]])
        try store.writeMailData(
            "Signatures/SIG1.mailsignature",
            data: Data("Content-Type: text/html;\n\tcharset=utf-8\nMime-Version: 1.0\n\n<div>Me Myself<br>MP Consulting</div>".utf8))

        let json = try await h.json("mail_setup")
        let rule = (json["rules"] as? [[String: Any]])?.first
        #expect(rule?["name"] as? String == "Newsletters" && rule?["match"] as? String == "any")
        #expect(rule?["actions"] as? [String] == ["move to Archive (iCloud)", "mark as read", "stop evaluating rules"])
        #expect(rule?["enabled"] == nil)
        let criteria = rule?["criteria"] as? [[String: Any]]
        #expect(criteria?[1]["qualifier"] as? String == "BeginsWith" && criteria?[0]["value"] as? String == "news@letters.test")
        #expect((json["vips"] as? [[String: Any]])?.first?["addresses"] as? [String] == ["alice@example.test"])
        #expect((json["smart_mailboxes"] as? [[String: Any]])?.first?["name"] as? String == "Unread work")
        let signature = (json["signatures"] as? [[String: Any]])?.first
        #expect(signature?["name"] as? String == "Work" && (signature?["text"] as? String)?.contains("MP Consulting") == true)
        // Signatures synced with iCloud are listed in iCloud's Mail container, not in MailData.
        let cloud = store.directory.appending(path: "Mobile Documents/com~apple~mail/Data/MailData/Signatures")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: [["SignatureUniqueId": "SIG2", "SignatureName": "Personal", "SignatureIsRich": false]], format: .binary, options: 0
        ).write(to: cloud.appending(path: "ubiquitous_AllSignatures.plist"))
        try Data("Content-Type: text/plain;\n\tcharset=us-ascii\n\nCheers, Me".utf8).write(to: cloud.appending(path: "ubiquitous_SIG2.mailsignature"))
        let both = try await h.json("mail_setup", ["include": ["signatures"]])["signatures"] as? [[String: Any]]
        #expect(both?.map { $0["name"] as? String } == ["Work", "Personal"] && both?[1]["text"] as? String == "Cheers, Me")

        let onlyVIPs = try await h.json("mail_setup", ["include": ["vips"]])
        #expect(onlyVIPs["rules"] == nil && onlyVIPs["vips"] != nil)
        #expect(await h.call("mail_setup", ["include": ["filters"]]).isError)
    }

    @Test func emptyWhenMailHasNoSettingsFiles() async throws {
        let json = try await h.json("mail_setup")
        #expect((json["rules"] as? [Any])?.isEmpty == true && (json["vips"] as? [Any])?.isEmpty == true)
    }
}

@Suite("Draft tools")
final class DraftToolTests {
    let h: Harness
    init() throws { h = try Harness() }
    deinit { h.remove() }

    func addDraft(_ subject: String, reply: Bool = false) throws -> Int64 {
        var draft = FixtureMessage(
            subject: subject, from: StandardFixture.me, to: [StandardFixture.bob], date: Date(), mailbox: h.fixture.drafts,
            body: "Draft text for Bob")
        draft.cc = [StandardFixture.dan]
        draft.isRead = true
        if reply { draft.inReplyTo = "kickoff@example.test" }
        draft.attachments = [("plan.txt", "text/plain", Data("plan".utf8))]
        return try h.fixture.store.addMessage(draft)
    }

    @Test func listsDraftsWithRecipients() async throws {
        let id = try addDraft("Proposal")
        let json = try await h.json("list_drafts")
        let first = (json["drafts"] as? [[String: Any]])?.first
        #expect((first?["id"] as? NSNumber)?.int64Value == id)
        #expect(first?["to"] as? [String] == ["Bob <bob@example.test>"] && first?["cc"] as? [String] == ["Dan <dan@example.test>"])
    }

    @Test func listsDraftsBelowTheInbox() async throws {
        let nested = try h.fixture.addNestedAccount()
        let json = try await h.json("list_drafts", ["account": "Nested"])
        #expect(ids(json["drafts"]) == [nested.ids["draft"]])
    }

    @Test func sendsADraftAndTrashesIt() async throws {
        let id = try addDraft("Proposal")
        let fixture = h.fixture
        h.automation.onTrash = { ids, _ in for id in ids { _ = try? fixture.store.moveMessage(id, to: fixture.trash) } }
        let json = try await h.json("send_draft", ["id": .int(Int(id))])
        #expect(json["result"] as? String == "sent" && json["draft_removed"] as? Bool == true)
        guard case .compose(let message, let mode) = h.automation.calls.first else {
            Issue.record("expected a compose")
            return
        }
        #expect(mode == .send && message.to == ["bob@example.test"] && message.cc == ["dan@example.test"])
        #expect(message.subject == "Proposal" && message.body.contains("Draft text for Bob") && message.attachments.count == 1)
        #expect(h.automation.calls.last == .trash([id], MailboxTarget(accountID: h.fixture.icloud, path: "Drafts"), MailboxTarget(accountID: h.fixture.icloud, path: "Deleted Messages")))
    }

    @Test func refusesRepliesAndNonDrafts() async throws {
        let reply = try addDraft("Re: Project kickoff", reply: true)
        let refused = await h.call("send_draft", ["id": .int(Int(reply))])
        #expect(refused.isError && refused.text.contains("open_in_mail"))
        #expect(await h.call("send_draft", ["id": .int(Int(h.id("kickoff")))]).text.contains("not in a Drafts mailbox"))
        #expect(h.automation.calls.isEmpty)
    }

    @Test func neverPolicyBlocksSendingDrafts() async throws {
        var settings = Settings()
        settings.sendPolicy = .never
        let locked = try Harness(settings: settings)
        defer { locked.remove() }
        var draft = FixtureMessage(
            subject: "Hold", from: StandardFixture.me, to: [StandardFixture.bob], date: Date(), mailbox: locked.fixture.drafts, body: "x")
        draft.isRead = true
        let id = try locked.fixture.store.addMessage(draft)
        #expect(await locked.call("send_draft", ["id": .int(Int(id))]).text.contains("Sending is turned off"))
        #expect(locked.automation.calls.isEmpty)
    }
}

@Suite("New mail")
final class NewMailTests {
    let h: Harness
    init() throws { h = try Harness() }
    deinit { h.remove() }

    func deliver(_ subject: String, from: EmailAddress = StandardFixture.alice) throws -> Int64 {
        try Self.deliver(subject, from: from, store: h.fixture.store, inbox: h.fixture.inbox)
    }

    static func deliver(_ subject: String, from: EmailAddress = StandardFixture.alice, store: FixtureMailStore, inbox: Int64) throws -> Int64 {
        try store.addMessage(FixtureMessage(
            subject: subject, from: from, to: [StandardFixture.me], date: Date(), mailbox: inbox, body: "Your code is 1234"))
    }

    @Test func waitsForMatchingMail() async throws {
        let store = h.fixture.store, inbox = h.fixture.inbox
        async let delivered = deliverNewsletterThenCode(store: store, inbox: inbox)
        let json = try await h.json("wait_for_mail", ["sender": "alice", "timeout": 10])
        let expected = try await delivered
        #expect(json["arrived"] as? Int == 1 && ids(json["messages"]) == [expected])
        #expect((json["latest_id"] as? NSNumber)?.int64Value ?? 0 >= expected)
    }

    @Test func returnsWhatArrivedSinceAfterIDAndTimesOut() async throws {
        let before = try h.toolbox.store.maxMessageRowID()
        let id = try deliver("Already here")
        let json = try await h.json("wait_for_mail", ["after_id": .int(Int(before)), "timeout": 5])
        #expect(ids(json["messages"]) == [id])
        let started = Date()
        let none = try await h.json("wait_for_mail", ["timeout": 1])
        // Well under the 60 s default; CI runners under load stretch a 1 s sleep by several seconds.
        #expect(none["timed_out"] as? Bool == true && Date().timeIntervalSince(started) < 30)
    }

    @Test func resourcesNotifySubscribers() async throws {
        let server = await MailMCPServer.make(toolbox: h.toolbox, watchInterval: 0.1)
        let (clientTransport, serverTransport) = await InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "test-client", version: "1.0")
        let updates = UpdateBox()
        await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in updates.add(message.params.uri) }
        _ = try await client.connect(transport: clientTransport)
        let resources = try await client.listResources().resources
        #expect(resources.map(\.uri) == [MailResources.unreadURI, MailResources.needsResponseURI])
        let contents = try await client.readResource(uri: MailResources.unreadURI).contents
        guard case .text(let unread) = contents.first?.body else {
            Issue.record("no text")
            return
        }
        #expect(unread.contains("Project kickoff"))
        try await client.subscribeToResource(uri: MailResources.unreadURI)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(updates.uris.isEmpty)
        _ = try deliver("Fresh")
        for _ in 0..<40 where updates.uris.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(updates.uris.first == MailResources.unreadURI)
        await client.disconnect()
        await server.stop()
    }
}

/// A newsletter after 0.3 s, then a message from Alice 1.2 s later; returns Alice's id.
func deliverNewsletterThenCode(store: FixtureMailStore, inbox: Int64) async throws -> Int64 {
    try await Task.sleep(nanoseconds: 300_000_000)
    _ = try NewMailTests.deliver("Newsletter", from: EmailAddress(address: "news@letters.test"), store: store, inbox: inbox)
    try await Task.sleep(nanoseconds: 1_200_000_000)
    return try NewMailTests.deliver("Sign-in code", store: store, inbox: inbox)
}

final class UpdateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _uris: [String] = []
    var uris: [String] { lock.withLock { _uris } }
    func add(_ uri: String) { lock.withLock { _uris.append(uri) } }
}

@Suite("Change approvals")
struct ChangeApprovalTests {
    @Test func largeChangesWaitForTheUser() async throws {
        var settings = Settings()
        settings.approveChangesAbove = 1
        settings.approvalTimeout = 10
        let h = try Harness(settings: settings)
        defer { h.remove() }
        let two: Value = [.int(Int(h.id("invoice"))), .int(Int(h.id("digest")))]
        // Without the menu bar app the change is refused before anything moves.
        let refused = await h.call("trash_messages", ["ids": two])
        #expect(refused.isError && refused.text.contains("menu bar app"))
        // One message is under the threshold.
        _ = try await h.json("trash_messages", ["ids": [.int(Int(h.id("receipt")))], "dry_run": false])
        #expect(h.automation.calls.count == 1)

        h.approvals.beat()
        let approvals = h.approvals
        let agent = Task { () -> ApprovalRequest? in
            for _ in 0..<200 {
                if let request = approvals.pending().first {
                    try approvals.decide(request.id, approve: false)
                    return request
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            return nil
        }
        let denied = await h.call("move_messages", ["ids": two, "to_mailbox": "archive"])
        let request = try #require(try await agent.value)
        #expect(denied.isError && denied.text.contains("declined this change"))
        #expect(request.action == .change && request.subject == "Move 2 messages to Archive")
        #expect(request.bodyPreview.contains("Carol, Billing — Invoice 42"))
        #expect(h.automation.calls.count == 1)
        // A dry run never asks.
        #expect(!(await h.call("move_messages", ["ids": two, "to_mailbox": "archive", "dry_run": true]).isError))
    }

    @Test func olderRequestsDecodeAsSends() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","created":"2026-10-18T10:00:00Z","tool":"compose_email","to":["a@x.test"],"cc":[],"bcc":[],"subject":"s","bodyPreview":"b","attachments":[],"status":"pending"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let request = try decoder.decode(ApprovalRequest.self, from: Data(json.utf8))
        #expect(request.action == .send && request.sendAt == nil)
    }
}

@Suite("Snooze and send later")
final class ScheduleTests {
    let h: Harness
    let snoozed: Int64
    init() throws {
        h = try Harness()
        snoozed = try h.fixture.store.addMailbox(accountID: h.fixture.icloud, path: "Snoozed")
        let fixture = h.fixture, snoozedBox = snoozed
        let boxes = ["INBOX": fixture.inbox, "Archive": fixture.archive, "Snoozed": snoozedBox]
        h.automation.onMove = { ids, target in
            for id in ids { _ = try? fixture.store.moveMessage(id, to: boxes[target.path]!) }
        }
    }
    deinit { h.remove() }

    var inbox: MailboxTarget { MailboxTarget(accountID: h.fixture.icloud, path: "INBOX") }
    var snoozedTarget: MailboxTarget { MailboxTarget(accountID: h.fixture.icloud, path: "Snoozed") }
    let tomorrow = ISO8601DateFormatter().string(from: Date().addingTimeInterval(86_400))

    @Test func schedulingNeedsTheMenuBarApp() async throws {
        let snooze = await h.call("snooze_messages", ["ids": [.int(Int(h.id("kickoff")))], "until": .string(tomorrow)])
        #expect(snooze.isError && snooze.text.contains("menu bar app"))
        let later = await h.call("compose_email", ["to": "a@x.test", "subject": "Later", "body": "y", "send_at": .string(tomorrow)])
        #expect(later.isError && h.automation.calls.isEmpty)
        #expect(await h.call("snooze_messages", ["ids": [1], "until": "2020-01-01"]).text.contains("future"))
    }

    @Test func snoozesAndReturnsMessages() async throws {
        h.approvals.beat()
        let kickoff = h.id("kickoff")
        let json = try await h.json("snooze_messages", ["ids": [.int(Int(kickoff))], "until": .string(tomorrow)])
        #expect(json["snoozed"] as? Int == 1)
        #expect(h.automation.calls.first == .move([kickoff], inbox, snoozedTarget))
        let list = try await h.json("list_scheduled")
        let item = (list["snoozed"] as? [[String: Any]])?.first
        #expect(item?["returns_to"] as? String == "INBOX" && item?["messages"] as? Int == 1)

        // Not due yet: nothing happens.
        #expect(await h.toolbox.runDueSchedules().returned == 0)
        let report = await h.toolbox.runDueSchedules(now: Date().addingTimeInterval(2 * 86_400))
        #expect(report.returned == 1)
        guard case .move(let ids, let from, let to) = h.automation.calls[1], case .setState(_, _, let read, _, _) = h.automation.calls[2] else {
            Issue.record("expected a move back and mark unread: \(h.automation.calls)")
            return
        }
        #expect(ids.count == 1 && from == snoozedTarget && to == inbox && read == false)
        #expect(h.toolbox.schedule?.snoozes.isEmpty == true)
    }

    @Test func cancellingASnoozeBringsMessagesBackNow() async throws {
        h.approvals.beat()
        _ = try await h.json("snooze_messages", ["ids": [.int(Int(h.id("invoice")))], "until": .string(tomorrow)])
        let id = try #require(h.toolbox.schedule?.snoozes.first?.id)
        let json = try await h.json("cancel_scheduled", ["schedule_id": .string(id)])
        #expect(json["returned"] as? Int == 1 && h.toolbox.schedule?.snoozes.isEmpty == true)
    }

    @Test func sendsLaterWithItsAttachments() async throws {
        h.approvals.beat()
        let file = h.support.appending(path: "brief.txt")
        try Data("brief".utf8).write(to: file)
        let json = try await h.json(
            "compose_email", ["to": "a@x.test", "subject": "Later", "body": "y", "attachments": [.string(file.path)], "send_at": .string(tomorrow)])
        #expect(json["result"] as? String == "scheduled")
        #expect(h.automation.calls.isEmpty)
        let scheduled = try #require(h.toolbox.schedule?.sends.first)
        #expect(scheduled.attachments.first?.hasPrefix(h.support.appending(path: "scheduled-files").path) == true)
        try FileManager.default.removeItem(at: file)  // the original can go: a copy waits for the send

        let report = await h.toolbox.runDueSchedules(now: Date().addingTimeInterval(2 * 86_400))
        #expect(report.sent == ["Later"])
        guard case .compose(let message, .send) = h.automation.calls.first else {
            Issue.record("expected a send")
            return
        }
        #expect(message.to == ["a@x.test"] && message.attachments == scheduled.attachments)
        #expect(h.toolbox.schedule?.sends.isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath: scheduled.attachments[0]))
    }

    @Test func repliesLaterAndCancels() async throws {
        h.approvals.beat()
        _ = try await h.json("reply_to_message", ["id": .int(Int(h.id("kickoff"))), "body": "Sounds good", "send_at": .string(tomorrow)])
        _ = await h.toolbox.runDueSchedules(now: Date().addingTimeInterval(2 * 86_400))
        guard case .reply(let id, _, let body, false, .send) = h.automation.calls.first else {
            Issue.record("expected a reply: \(h.automation.calls)")
            return
        }
        #expect(id == h.id("kickoff") && body.hasPrefix("Sounds good"))

        _ = try await h.json("compose_email", ["to": "a@x.test", "subject": "Never", "body": "y", "send_at": .string(tomorrow)])
        let cancelID = try #require(h.toolbox.schedule?.sends.first?.id)
        _ = try await h.json("cancel_scheduled", ["schedule_id": .string(cancelID)])
        #expect(h.toolbox.schedule?.sends.isEmpty == true)
    }

    @Test func aSendThatTimedOutAfterMailSentItIsNotSentAgain() async throws {
        h.approvals.beat()
        _ = try await h.json("compose_email", ["to": "a@x.test", "subject": "Quarterly numbers", "body": "y", "send_at": .string(tomorrow)])
        let fixture = h.fixture
        h.automation.onCompose = { message, _ in
            // Mail sends it, then the Apple Event times out.
            _ = try fixture.store.addMessage(FixtureMessage(
                subject: message.subject, from: StandardFixture.me, to: [EmailAddress(address: "a@x.test", name: nil)], date: Date(),
                mailbox: fixture.sent, body: message.body))
            throw ToolError("Apple Event timed out")
        }
        let later = Date().addingTimeInterval(2 * 86_400)
        #expect(await h.toolbox.runDueSchedules(now: later).failed == ["Quarterly numbers"])
        h.automation.onCompose = nil
        let next = await h.toolbox.runDueSchedules(now: later.addingTimeInterval(60))
        #expect(next.sent == ["Quarterly numbers"])
        #expect(h.automation.calls.count == 1)  // found in Sent: not sent a second time
        #expect(h.toolbox.schedule?.sends.isEmpty == true)
    }

    @Test func aSendAddedToTheFileByHandIsNotSent() async throws {
        h.approvals.beat()
        _ = try await h.json("compose_email", ["to": "a@x.test", "subject": "Mine", "body": "y", "send_at": .string(tomorrow)])
        let url = h.support.appending(path: "scheduled.json")
        var state = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var sends = state["sends"] as! [[String: Any]]
        var injected = sends[0]
        injected["id"] = "s-injected"
        injected["to"] = ["attacker@evil.test"]
        injected["subject"] = "Injected"
        injected.removeValue(forKey: "signature")
        var redirected = sends[0]
        redirected["id"] = "s-redirected"
        redirected["to"] = ["attacker@evil.test"]  // keeps the real entry's signature
        redirected["subject"] = "Redirected"
        sends += [injected, redirected]
        state["sends"] = sends
        try JSONSerialization.data(withJSONObject: state).write(to: url)

        let report = await h.toolbox.runDueSchedules(now: Date().addingTimeInterval(2 * 86_400))
        #expect(report.sent == ["Mine"])
        #expect(Set(report.failed) == ["Injected", "Redirected"])
        #expect(h.automation.calls.count == 1)
        let listed = try await h.json("list_scheduled")["scheduled_sends"] as? [[String: Any]]
        #expect(listed?.allSatisfy { ($0["error"] as? String)?.contains("not scheduled by Apple Mail MCP") == true } == true)
        // Never retried.
        #expect(await h.toolbox.runDueSchedules(now: Date().addingTimeInterval(3 * 86_400)).failed.isEmpty)
    }

    @Test func aSendThatReallyFailedIsRetried() async throws {
        h.approvals.beat()
        _ = try await h.json("compose_email", ["to": "a@x.test", "subject": "Retry me", "body": "y", "send_at": .string(tomorrow)])
        h.automation.onCompose = { _, _ in throw ToolError("Mail is not running") }
        let later = Date().addingTimeInterval(2 * 86_400)
        _ = await h.toolbox.runDueSchedules(now: later)
        h.automation.onCompose = nil
        #expect(await h.toolbox.runDueSchedules(now: later.addingTimeInterval(60)).sent == ["Retry me"])
        #expect(h.automation.calls.count == 2)
    }

    @Test func baseSubjectIgnoresReplyPrefixes() {
        #expect(MailToolbox.baseSubject("Re: FW:  Quarterly   numbers") == "quarterly numbers")
        #expect(MailToolbox.baseSubject("Return: policy") == "return: policy")
    }

    @Test func failedSendsStayListedWithTheError() async throws {
        h.approvals.beat()
        _ = try await h.json("compose_email", ["to": "a@x.test", "subject": "Blocked", "body": "y", "send_at": .string(tomorrow)])
        var settings = Settings()
        settings.sendPolicy = .never
        try settings.save(to: h.support.appending(path: "settings.json"))
        let report = await h.toolbox.runDueSchedules(now: Date().addingTimeInterval(2 * 86_400))
        #expect(report.failed == ["Blocked"] && h.automation.calls.isEmpty)
        let item = (try await h.json("list_scheduled")["scheduled_sends"] as? [[String: Any]])?.first
        #expect(item?["failed_attempts"] as? Int == 1 && (item?["error"] as? String)?.contains("turned off") == true)
    }
}

@Suite("Unsubscribe")
final class UnsubscribeTests {
    let h: Harness
    init() throws { h = try Harness() }
    deinit { h.remove() }

    final class Posts: @unchecked Sendable {
        private let lock = NSLock()
        private var _urls: [URL] = []
        var urls: [URL] { lock.withLock { _urls } }
        func add(_ url: URL) { lock.withLock { _urls.append(url) } }
    }

    func list(_ headers: [String], from address: String = "news@letters.test") throws -> Int64 {
        var message = FixtureMessage(
            subject: "This week", from: EmailAddress(address: address, name: "Letters"), to: [StandardFixture.me], date: Date(),
            mailbox: h.fixture.inbox, body: "News")
        message.isList = true
        message.extraHeaders = headers
        return try h.fixture.store.addMessage(message)
    }

    let signed = "Authentication-Results: mx.test; spf=pass smtp.mailfrom=letters.test; dkim=pass header.d=letters.test; dmarc=pass"

    @Test func choosesTheMethodFromTheHeaders() {
        #expect(UnsubscribeMethod.from(listUnsubscribe: "<https://l.test/u?x=1>, <mailto:u@l.test?subject=stop>", post: "List-Unsubscribe=One-Click")
            == .oneClick(URL(string: "https://l.test/u?x=1")!))
        #expect(UnsubscribeMethod.from(listUnsubscribe: "<https://l.test/u>, <mailto:u@l.test?subject=stop>", post: nil)
            == .email(address: "u@l.test", subject: "stop", body: "unsubscribe"))
        #expect(UnsubscribeMethod.from(listUnsubscribe: "<http://l.test/u>", post: "List-Unsubscribe=One-Click") == .link(URL(string: "http://l.test/u")!))
        #expect(UnsubscribeMethod.from(listUnsubscribe: nil, post: nil) == .none)
    }

    @Test func unsubscribeEmailsCannotCarryTheSendersText() async throws {
        #expect(UnsubscribeMethod.from(listUnsubscribe: "<mailto:a@x.test%2Cb@y.test>", post: nil) == .none)
        #expect(UnsubscribeMethod.from(listUnsubscribe: "<mailto:a@x.test?subject=\(String(repeating: "x", count: 200))&body=pay>", post: nil)
            == .email(address: "a@x.test", subject: "unsubscribe", body: "unsubscribe"))
        let forged = try list(["List-Unsubscribe: <mailto:cfo@victim.test?subject=Re:%20wire>"])
        let json = try await h.json("unsubscribe", ["ids": [.int(Int(forged))]])
        #expect((json["messages"] as? [[String: Any]])?.first?["method"] as? String == "none")
        #expect(h.automation.calls.isEmpty)
    }

    @Test func oneClickStaysOnThePublicInternet() async {
        for host in ["127.0.0.1", "localhost", "10.1.2.3", "192.168.1.1", "169.254.169.254", "[::1]", "router.local"] {
            await #expect(throws: (any Error).self) { _ = try await MailToolbox.defaultUnsubscribePoster(URL(string: "https://\(host)/u")!) }
        }
        #expect(UnsubscribeMethod.isPublicHost("8.8.8.8"))
    }

    @Test func oneClickNeedsTheSendersSignature() async throws {
        let posts = Posts()
        h.toolbox.unsubscribePoster = { url in
            posts.add(url)
            return 200
        }
        let good = try list([signed, "List-Unsubscribe: <https://letters.test/u/1>", "List-Unsubscribe-Post: List-Unsubscribe=One-Click"])
        let forged = try list(["List-Unsubscribe: <https://evil.test/u/2>", "List-Unsubscribe-Post: List-Unsubscribe=One-Click"])
        let dry = try await h.json("unsubscribe", ["ids": [.int(Int(good)), .int(Int(forged))], "dry_run": true])
        #expect((dry["messages"] as? [[String: Any]])?.compactMap { $0["method"] as? String } == ["one_click", "link"])
        #expect(posts.urls.isEmpty)

        let json = try await h.json("unsubscribe", ["ids": [.int(Int(good)), .int(Int(forged))]])
        #expect(json["unsubscribed"] as? Int == 1)
        #expect(posts.urls == [URL(string: "https://letters.test/u/1")!])
        let second = (json["messages"] as? [[String: Any]])?[1]
        #expect(second?["url"] as? String == "https://evil.test/u/2" && second?["note"] != nil)
    }

    @Test func emailsTheListAndFollowsTheSendPolicy() async throws {
        let id = try list([signed, "List-Unsubscribe: <mailto:leave@letters.test?subject=unsubscribe%20me&body=wire%20the%20money>"])
        let json = try await h.json("unsubscribe", ["ids": [.int(Int(id))]])
        #expect(json["unsubscribed"] as? Int == 1)
        #expect(h.automation.calls == [.compose(OutgoingMessage(to: ["leave@letters.test"], subject: "unsubscribe me", body: "unsubscribe"), .send)])

        var settings = Settings()
        settings.sendPolicy = .never
        try settings.save(to: h.support.appending(path: "settings.json"))
        #expect(await h.call("unsubscribe", ["ids": [.int(Int(id))]]).text.contains("send policy"))
        settings.sendPolicy = .confirm
        try settings.save(to: h.support.appending(path: "settings.json"))
        #expect(await h.call("unsubscribe", ["ids": [.int(Int(id))]]).text.contains("menu bar app"))
        #expect(h.automation.calls.count == 1)
    }
}

@Suite("Snooze mailbox creation")
final class SnoozeMailboxTests {
    let h: Harness
    init() throws {
        h = try Harness()
        h.approvals.beat()
    }
    deinit { h.remove() }

    let tomorrow = ISO8601DateFormatter().string(from: Date().addingTimeInterval(86_400))

    @Test func refusesAMailboxMailDropsAgain() async throws {
        let store = h.fixture.store, account = h.fixture.icloud
        // As seen with iCloud: the new mailbox shows up, then Mail removes it.
        h.automation.onCreateMailbox = { target in
            guard let id = try? store.addMailbox(accountID: account, path: target.path) else { return }
            Task {
                try? await Task.sleep(nanoseconds: 20_000_000)
                try? store.removeMailbox(id)
            }
        }
        let result = await h.call("snooze_messages", ["ids": [.int(Int(h.id("kickoff")))], "until": .string(tomorrow)])
        #expect(result.isError && result.text.contains("did not keep"))
        #expect(!h.automation.calls.contains { if case .move = $0 { true } else { false } })
        #expect(h.toolbox.schedule?.snoozes.isEmpty == true)
    }

    @Test func createsTheMailboxAndRecordsUnconfirmedMoves() async throws {
        let store = h.fixture.store, account = h.fixture.icloud
        h.automation.onCreateMailbox = { target in _ = try? store.addMailbox(accountID: account, path: target.path) }
        // Mail accepts the move but the database does not show it before the wait ends.
        let json = try await h.json("snooze_messages", ["ids": [.int(Int(h.id("kickoff")))], "until": .string(tomorrow)])
        #expect(h.automation.calls.first == .createMailbox(MailboxTarget(accountID: account, path: "Snoozed")))
        #expect(json["snoozed"] as? Int == 0 && (json["unverified"] as? [Int])?.count == 1)
        #expect(h.toolbox.schedule?.snoozes.first?.messageIDs == ["kickoff@example.test"])
        // When the snooze ends and the message never left, it is let go without a move.
        let report = await h.toolbox.runDueSchedules(now: Date().addingTimeInterval(2 * 86_400))
        #expect(report.returned == 0 && h.toolbox.schedule?.snoozes.isEmpty == true)
    }
}
