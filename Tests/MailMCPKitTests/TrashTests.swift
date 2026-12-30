import Foundation
import MCP
import MailAutomation
import MailFixtures
import MailStore
import Testing

@testable import MailMCPKit

/// After 0.6.1, `delete` by Message-ID still removed the neighbour of some messages: Cocoa scripting removes what a
/// delete resolves by index. Trashing is a move to the account's Trash, counted once the message shows up there.
@Suite("Trash by moving to Trash")
final class TrashTests {
    let h: Harness
    init() throws { h = try Harness() }
    deinit { h.remove() }

    var icloudInbox: MailboxTarget { MailboxTarget(accountID: h.fixture.icloud, path: "INBOX") }
    var icloudTrash: MailboxTarget { MailboxTarget(accountID: h.fixture.icloud, path: "Deleted Messages") }

    /// Mail carrying out every trash as asked.
    func trashWorks() { h.trashWorks() }

    /// Calls that are not a move to Trash.
    func notTrash() -> [RecordingAutomation.Call] {
        h.automation.calls.filter { if case .trash = $0 { false } else { true } }
    }

    @Test func trashMovesToTrashMailbox() async throws {
        trashWorks()
        let receipt = h.id("receipt"), archived = h.id("archived")
        let json = try await h.json("trash_messages", ["ids": [.int(Int(receipt)), .int(Int(archived))]])
        #expect(json["trashed"] as? Int == 2)
        #expect(h.automation.calls == [
            .trash([receipt], icloudInbox, icloudTrash),
            .trash([archived], MailboxTarget(accountID: h.fixture.icloud, path: "Archive/2020"), icloudTrash),
        ])
        // Journalled with the Trash it went to, for undo_change.
        let record = try #require(h.toolbox.changes?.records().first { $0.id == json["change_id"] as? String })
        #expect(record.kind == .trash && Set(record.items.map(\.to)) == ["Deleted Messages"])
    }

    @Test func noDeleteEventForMessages() async throws {
        trashWorks()
        let json = try await h.json("trash_messages", ["ids": [.int(Int(h.id("receipt"))), .int(Int(h.id("kickoff"))), .int(Int(h.id("archived")))]])
        #expect(json["trashed"] as? Int == 3)
        #expect(h.automation.calls.count == 3 && notTrash().isEmpty)
    }

    @Test func trashCountsOnlyArrived() async throws {
        // Mail takes the receipt out of the inbox, but it never shows up in Trash.
        let fixture = h.fixture
        let receipt = h.id("receipt"), digest = h.id("digest")
        h.automation.onTrash = { ids, _ in for id in ids { _ = try? fixture.store.moveMessage(id, to: fixture.archive) } }
        let json = try await h.json("trash_messages", ["ids": [.int(Int(receipt)), .int(Int(digest))]])
        #expect(json["trashed"] as? Int == 0)
        #expect(json["unverified"] as? [Int] == [Int(receipt)])
        #expect(json["not_attempted"] as? [Int] == [Int(digest)])
        #expect(h.automation.calls == [.trash([receipt], icloudInbox, icloudTrash)])
    }

    @Test func trashRefusesWithoutSingleTrash() async throws {
        let fixture = h.fixture
        // A second Trash, empty: Mail's is the one holding messages.
        let other = try fixture.store.addMailbox(accountID: fixture.icloud, path: "Trash")
        trashWorks()
        let first = try await h.json("trash_messages", ["ids": [.int(Int(h.id("receipt")))]])
        #expect(first["trashed"] as? Int == 1)
        #expect(h.automation.calls == [.trash([h.id("receipt")], icloudInbox, icloudTrash)])
        // Both hold messages: which one Mail uses is not clear, so nothing is sent.
        _ = try fixture.store.addMessage(FixtureMessage(
            subject: "Old", from: EmailAddress(address: "x@example.test"), to: [], date: Date(), mailbox: other, body: "x"))
        let refused = await h.call("trash_messages", ["ids": [.int(Int(h.id("digest")))]])
        #expect(refused.isError && refused.text.contains("several Trash mailboxes") && refused.text.contains("move_messages"))
        let dryRun = await h.call("trash_messages", ["ids": [.int(Int(h.id("digest")))], "dry_run": true])
        #expect(dryRun.isError)
        // An account without any Trash.
        let local = try fixture.store.addMailbox(accountID: fixture.local, path: "Projects", scheme: "local")
        let note = try fixture.store.addMessage(FixtureMessage(
            subject: "Note", from: EmailAddress(address: "x@example.test"), to: [], date: Date(), mailbox: local, body: "x"))
        let none = await h.call("trash_messages", ["ids": [.int(Int(note))]])
        #expect(none.isError && none.text.contains("has no Trash mailbox"))
        #expect(h.automation.calls.count == 1)
    }

    /// Issue #19: the server keeps every folder below the inbox.
    @Test func trashBelowTheInbox() async throws {
        let nested = try h.fixture.addNestedAccount()
        let fixture = h.fixture
        h.automation.onTrash = { ids, _ in for id in ids { _ = try? fixture.store.moveMessage(id, to: nested.trash) } }
        let letter = try #require(nested.ids["letter"]), trashed = try #require(nested.ids["trashed"])
        let json = try await h.json("trash_messages", ["ids": [.int(Int(letter)), .int(Int(trashed))]])
        #expect(json["trashed"] as? Int == 1)
        #expect(json["skipped_already_in_trash_or_junk"] as? [Int] == [Int(trashed)])
        #expect(h.automation.calls == [.trash(
            [letter], MailboxTarget(accountID: nested.id, path: "INBOX"), MailboxTarget(accountID: nested.id, path: "INBOX/Trash"))])
    }

    @Test(arguments: [false, true]) func trashBelowTheInboxWinsOverDeletedMessages(trashIsEmpty: Bool) async throws {
        let nested = try h.fixture.addNestedAccount()
        let fixture = h.fixture
        let old = try fixture.store.addMailbox(accountID: nested.id, path: "INBOX/Deleted Messages")
        _ = try fixture.store.addMessage(FixtureMessage(
            subject: "Old", from: StandardFixture.alice, to: [nested.me], date: Date(), mailbox: old, body: "x"))
        // Right after Trash was emptied, "Deleted Messages" is the only one holding messages.
        if trashIsEmpty { _ = try fixture.store.moveMessage(try #require(nested.ids["trashed"]), to: nested.archive) }
        h.automation.onTrash = { ids, _ in for id in ids { _ = try? fixture.store.moveMessage(id, to: nested.trash) } }
        let letter = try #require(nested.ids["letter"])
        let json = try await h.json("trash_messages", ["ids": [.int(Int(letter))]])
        #expect(json["trashed"] as? Int == 1)
        #expect(h.automation.calls == [.trash(
            [letter], MailboxTarget(accountID: nested.id, path: "INBOX"), MailboxTarget(accountID: nested.id, path: "INBOX/Trash"))])
    }

    @Test func newslettersInWerbungBelowTheInboxCanBeTrashed() async throws {
        let nested = try h.fixture.addNestedAccount()
        let fixture = h.fixture
        let werbung = try fixture.store.addMailbox(accountID: nested.id, path: "INBOX/Werbung")
        let newsletter = try fixture.store.addMessage(FixtureMessage(
            subject: "Newsletter", from: StandardFixture.carol, to: [nested.me], date: Date(), mailbox: werbung, body: "x"))
        h.automation.onTrash = { ids, _ in for id in ids { _ = try? fixture.store.moveMessage(id, to: nested.trash) } }
        let json = try await h.json("trash_messages", ["ids": [.int(Int(newsletter))]])
        #expect(json["trashed"] as? Int == 1 && json["skipped_already_in_trash_or_junk"] == nil)
    }

    @Test func topLevelTrashWinsOverTheOneBelowTheInbox() async throws {
        // Both hold messages: the top-level one is Mail's, whichever is in use.
        let fixture = h.fixture
        let extra = try fixture.store.addMailbox(accountID: fixture.icloud, path: "INBOX/Trash")
        _ = try fixture.store.addMessage(FixtureMessage(
            subject: "Old", from: StandardFixture.alice, to: [], date: Date(), mailbox: extra, body: "x"))
        trashWorks()
        let json = try await h.json("trash_messages", ["ids": [.int(Int(h.id("receipt")))]])
        #expect(json["trashed"] as? Int == 1)
        #expect(h.automation.calls == [.trash([h.id("receipt")], icloudInbox, icloudTrash)])
    }

    @Test func moveToTrashByNameBelowTheInbox() async throws {
        let nested = try h.fixture.addNestedAccount()
        _ = try h.fixture.store.addMailbox(accountID: nested.id, path: "INBOX/Deleted Messages")
        let letter = try #require(nested.ids["letter"])
        for (name, path) in [("trash", "INBOX/Trash"), ("Deleted Messages", "INBOX/Deleted Messages")] {
            let json = try await h.json("move_messages", ["ids": [.int(Int(letter))], "to_mailbox": .string(name), "dry_run": true])
            #expect((json["would_move"] as? [[String: Any]])?.first?["to"] as? String == path)
        }
    }

    @Test func gmailMovesToItsTrash() async throws {
        // Checked live (GmailTrashProbeTests): the labels go, All Mail keeps nothing, as with `delete`.
        let gmail = h.id("gmail")
        let fixture = h.fixture
        let bin = try fixture.store.addMailbox(accountID: fixture.gmail, path: "[Gmail]/Corbeille")
        h.automation.onTrash = { ids, _ in for id in ids { _ = try? fixture.store.moveMessage(id, to: bin) } }
        let json = try await h.json("trash_messages", ["ids": [.int(Int(gmail))]])
        #expect(json["trashed"] as? Int == 1)
        #expect(h.automation.calls == [.trash(
            [gmail], MailboxTarget(accountID: fixture.gmail, path: "[Gmail]/Tous les messages"),
            MailboxTarget(accountID: fixture.gmail, path: "[Gmail]/Corbeille"))])
    }

    @Test func bigMailboxesGoByIDInBatches() async throws {
        // Above the limit, `whose message id` would read every message in the mailbox: each goes by id instead,
        // checked against its subject and date, a batch included (also one without a Message-ID of its own).
        h.toolbox.headerLookupLimit = 1
        trashWorks()
        let receipt = h.id("receipt"), digest = h.id("digest")
        try h.fixture.store.setMessageIDHeader(receipt, to: nil)
        let json = try await h.json("trash_messages", ["ids": [.int(Int(receipt)), .int(Int(digest))]])
        #expect(json["trashed"] as? Int == 2 && json["retry_one_by_one"] == nil)
        #expect(h.automation.calls == [.trash([receipt], icloudInbox, icloudTrash), .trash([digest], icloudInbox, icloudTrash)])
        let refs = h.automation.refs
        #expect(refs.map(\.id) == [receipt, digest] && refs.allSatisfy { $0.header == nil })
        #expect(refs.last?.subject == (try h.toolbox.store.message(id: digest)).subject)
    }

    @Test func smallMailboxesKeepTheMessageID() async throws {
        trashWorks()
        let digest = h.id("digest")
        _ = try await h.json("trash_messages", ["ids": [.int(Int(digest))]])
        #expect(h.automation.refs.first?.header == (try h.toolbox.store.message(id: digest)).messageIDHeader)
    }

    @Test func flagsInBigMailboxesGoByID() async throws {
        h.toolbox.headerLookupLimit = 1
        _ = try await h.json("update_messages", ["ids": [.int(Int(h.id("kickoff")))], "read": true])
        #expect(h.automation.refs.count == 1 && h.automation.refs.first?.header == nil)
    }

    @Test func mailChangesReportTheServerVersion() async throws {
        trashWorks()
        let json = try await h.json("trash_messages", ["ids": [.int(Int(h.id("receipt")))]])
        #expect(json["server_version"] as? String == MailMCPVersion.build)
        // Reads stay as they were.
        #expect(try await h.json("list_accounts")["server_version"] == nil)
        let log = try #require(h.toolbox.activity)
        #expect(log.recent(limit: 5).allSatisfy { $0.version == MailMCPVersion.build })
    }
}

@Suite("Server versions")
struct ServerVersionTests {
    @Test func olderVersionsCompareNumerically() {
        #expect(MailMCPVersion.isOlder("0.6.1+abc", than: "0.6.2"))
        #expect(MailMCPVersion.isOlder("0.6.9", than: "0.6.10"))
        #expect(MailMCPVersion.isOlder(nil, than: "0.6.2"))
        #expect(!MailMCPVersion.isOlder("0.6.2+abc.mcpb", than: "0.6.2"))
        #expect(!MailMCPVersion.isOlder("0.7.0+dev", than: "0.6.2"))
        #expect(MailMCPVersion.build.hasPrefix(MailMCPVersion.current + "+"))
    }

    @Test func clientsOnAnOlderServerAreNamed() {
        let now = Date()
        func entry(_ client: String, _ version: String?, minutesAgo: Double) -> ActivityEntry {
            ActivityEntry(
                date: now.addingTimeInterval(-minutesAgo * 60), pid: 1, client: client, tool: "search_messages", ok: true, milliseconds: 1,
                summary: "", isWrite: false, version: version)
        }
        let entries = [
            entry("Claude", "0.6.0", minutesAgo: 90), entry("Claude", nil, minutesAgo: 10),
            entry("Claude Code", "0.6.1+abc", minutesAgo: 120), entry("Claude Code", "0.6.2+abc", minutesAgo: 5),
            entry("Cursor", "0.6.1", minutesAgo: 200),
        ]
        let older = ActivityEntry.clientsOnOlderServer(in: entries, current: "0.6.2", now: now)
        #expect(older.map(\.client) == ["Claude"] && older.first?.version == nil)
        let checks = Doctor.clientChecks(entries, current: "0.6.2", now: now)
        #expect(checks.map(\.name) == ["Clients", "Older server"])
        #expect(checks.last?.detail.contains("Claude ran a version before 0.6.2") == true)
        #expect(checks.first?.detail.contains("Claude Code: 0.6.2+abc") == true)
        #expect(checks.first?.detail.contains("Claude: before 0.6.2") == true)
    }

    @Test func doctorCountsCopiesLeftInTrash() throws {
        let fixture = try StandardFixture.make()
        defer { fixture.store.remove() }
        let store = try fixture.openStore()
        #expect(try Doctor.trashCopies(store).isEmpty)
        // A message moved out of Trash whose old row came back.
        _ = try fixture.store.addMessage({
            var ghost = FixtureMessage(
                subject: "Project kickoff", from: EmailAddress(address: "alice@example.test"), to: [], date: Date(), mailbox: fixture.trash,
                body: "x")
            ghost.messageID = "kickoff@example.test"
            return ghost
        }())
        let copies = try Doctor.trashCopies(try fixture.openStore())
        #expect(copies.count == 1 && copies.first?.count == 1)
    }
}
