import Foundation
import MailFixtures
import Testing

@testable import MailStore

@Suite("Mail store over a fixture")
final class MailStoreTests {
    let fixture: StandardFixture
    let store: MailStore

    init() throws {
        fixture = try StandardFixture.make()
        store = try fixture.openStore()
    }

    deinit { fixture.store.remove() }

    func search(_ configure: (inout MessageQuery) -> Void) throws -> SearchPage {
        var query = MessageQuery()
        query.limit = 100
        configure(&query)
        return try store.search(query)
    }

    func subjects(_ page: SearchPage) -> [String] { page.messages.map(\.subject) }

    // MARK: Accounts and mailboxes

    @Test func accountNamesComeFromTheAccountsDatabase() throws {
        let accounts = try store.accounts()
        #expect(accounts.map(\.name) == ["Gmail", "iCloud", "On My Mac"])
        let icloud = try #require(accounts.first { $0.id == fixture.icloud })
        #expect(icloud.kind == "imap")
        #expect(icloud.emailAddresses == ["me@icloud.test"])  // dominant sender of Sent Messages
        #expect(accounts.first { $0.id == fixture.local }?.kind == "local")
    }

    @Test func resolvesAccountsByNameIDOrAddress() throws {
        #expect(try store.resolveAccount("icloud").id == fixture.icloud)
        #expect(try store.resolveAccount(fixture.gmail.lowercased()).id == fixture.gmail)
        #expect(try store.resolveAccount("me@icloud.test").id == fixture.icloud)
        #expect(throws: MailStoreError.self) { try store.resolveAccount("nope") }
    }

    @Test func mailboxRolesAndLabels() throws {
        let boxes = try store.mailboxes(accountID: fixture.gmail)
        let inbox = try #require(boxes.first { $0.path == "INBOX" })
        #expect(inbox.role == .inbox)
        #expect(inbox.sourceMailboxID == fixture.gmailAll)
        #expect(boxes.first { $0.path == "[Gmail]/Messages envoyés" }?.role == .sent)
        #expect(boxes.first { $0.path == "[Gmail]/Tous les messages" }?.role == .allMail)
    }

    @Test func resolvesMailboxesByPathRoleAndName() throws {
        #expect(try store.resolveMailboxes("Archive/2020").map(\.id) == [fixture.archive2020])
        #expect(Set(try store.resolveMailboxes("inbox").map(\.id)) == [fixture.inbox, fixture.gmailInbox])
        #expect(try store.resolveMailboxes("sent", accountID: fixture.icloud).map(\.id) == [fixture.sent])
        #expect(try store.resolveMailboxes("trash", accountID: fixture.icloud).map(\.id) == [fixture.trash])
        #expect(try store.resolveMailboxes("2020").map(\.id) == [fixture.archive2020])
        #expect(throws: MailStoreError.self) { try store.resolveMailboxes("Nowhere") }
    }

    @Test func foldersBelowTheInboxHaveRoles() throws {
        let nested = try fixture.addNestedAccount()
        let roles = Dictionary(uniqueKeysWithValues: try store.mailboxes(accountID: nested.id).map { ($0.path, $0.role) })
        #expect(roles == [
            "INBOX": .inbox, "INBOX/Archive": .archive, "INBOX/Drafts": .drafts, "INBOX/Sent": .sent, "INBOX/Spam": .junk,
            "INBOX/Trash": .trash,
        ])
        // Its own address is found in its Sent mail, as for any account.
        #expect(try store.resolveAccount("me@nested.test").id == nested.id)
        #expect(try store.resolveMailboxes("junk", accountID: nested.id).map(\.id) == [nested.spam])
    }

    @Test func topLevelFoldersKeepTheRoleOverThoseBelowTheInbox() throws {
        // iCloud has its own Trash ("Deleted Messages") and Sent; the nested account has none outside its inbox.
        let nested = try fixture.addNestedAccount()
        let extraTrash = try fixture.store.addMailbox(accountID: fixture.icloud, path: "INBOX/Trash")
        let extraSent = try fixture.store.addMailbox(accountID: fixture.icloud, path: "INBOX/Sent")
        #expect(try store.mailbox(id: extraTrash)?.role == .other)
        #expect(try store.mailbox(id: extraSent)?.role == .other)
        #expect(try store.mailbox(id: fixture.trash)?.role == .trash)
        #expect(try store.mailbox(id: nested.trash)?.role == .trash)
        // The top-level folder can also come later, or go away again.
        let late = try fixture.store.addMailbox(accountID: nested.id, path: "Trash")
        #expect(try store.mailbox(id: nested.trash)?.role == .other)
        try fixture.store.removeMailbox(late)
        #expect(try store.mailbox(id: nested.trash)?.role == .trash)
        // Gmail's own folders count as top-level.
        let gmailExtra = try fixture.store.addMailbox(accountID: fixture.gmail, path: "INBOX/Sent")
        #expect(try store.mailbox(id: gmailExtra)?.role == .other)
    }

    @Test func aNameBelowTheInboxPicksThatFolder() throws {
        let nested = try fixture.addNestedAccount()
        let sentMessages = try fixture.store.addMailbox(accountID: nested.id, path: "INBOX/Sent Messages")
        let deletedMessages = try fixture.store.addMailbox(accountID: nested.id, path: "INBOX/Deleted Messages")
        func resolve(_ name: String) throws -> [Int64] { try store.resolveMailboxes(name, accountID: nested.id).map(\.id) }
        #expect(try resolve("trash") == [nested.trash])
        #expect(try resolve("Deleted Messages") == [deletedMessages])
        #expect(try resolve("sent") == [nested.sent])
        #expect(try resolve("Sent Messages") == [sentMessages])
        // Without an account, the others' folders are still found by role.
        #expect(Set(try store.resolveMailboxes("trash").map(\.id)) == [fixture.trash, nested.trash])
    }

    // MARK: Search

    @Test func defaultSearchLeavesOutTrashAndJunkBelowTheInbox() throws {
        let nested = try fixture.addNestedAccount()
        let old = try fixture.store.addMailbox(accountID: nested.id, path: "INBOX/Deleted Messages")
        _ = try fixture.store.addMessage(FixtureMessage(
            subject: "Nested old trash", from: StandardFixture.alice, to: [nested.me], date: fixture.now, mailbox: old, body: "x"))
        let names = subjects(try search { $0.accountIDs = [nested.id] })
        #expect(names.contains("Nested letter"))
        #expect(!names.contains("Nested trashed") && !names.contains("Nested old trash") && !names.contains("Nested spam"))
        let all = subjects(try search { $0.accountIDs = [nested.id]; $0.includeTrashAndJunk = true })
        #expect(Set(all).isSuperset(of: ["Nested letter", "Nested trashed", "Nested old trash", "Nested spam"]))
    }

    /// "Werbung" (advertising) names a spam folder on some servers, but below the inbox it is as likely where
    /// someone files newsletters: hiding those would go unnoticed.
    @Test func defaultSearchKeepsAWerbungFolderBelowTheInbox() throws {
        let nested = try fixture.addNestedAccount()
        let werbung = try fixture.store.addMailbox(accountID: nested.id, path: "INBOX/Werbung")
        _ = try fixture.store.addMessage(FixtureMessage(
            subject: "Nested newsletter", from: StandardFixture.carol, to: [nested.me], date: fixture.now, mailbox: werbung, body: "x"))
        let names = subjects(try search { $0.accountIDs = [nested.id] })
        #expect(names.contains("Nested newsletter"))
        #expect(!names.contains("Nested spam"))
        #expect(try store.resolveMailboxes("junk", accountID: nested.id).map(\.id) == [nested.spam])
        // At top level it stays the server's spam folder.
        let top = try fixture.store.addMailbox(accountID: fixture.gmail, path: "Werbung")
        #expect(try store.mailbox(id: top)?.role == .junk)
    }

    @Test func defaultSearchExcludesTrashJunkAndDeletedRows() throws {
        let page = try search { _ in }
        let names = subjects(page)
        #expect(!names.contains("Old spam"))
        #expect(!names.contains("Junk offer"))
        #expect(!names.contains("Deleted row"))
        #expect(names.contains("Gmail hello"))
        #expect(page.total == names.count)
        // Newest first.
        #expect(page.messages.map(\.dateReceived) == page.messages.map(\.dateReceived).sorted(by: >))
    }

    @Test func includeTrash() throws {
        let names = subjects(try search { $0.includeTrashAndJunk = true })
        #expect(names.contains("Old spam") && names.contains("Junk offer"))
    }

    @Test func filters() throws {
        #expect(subjects(try search { $0.subjectTerms = ["kickoff", "invoice"] }).sorted() == ["Invoice 42", "Project kickoff"])
        #expect(subjects(try search { $0.sender = "carol@" }) == ["Invoice 42"])
        #expect(subjects(try search { $0.sender = "Alice Mar" }).contains("Project kickoff"))
        #expect(subjects(try search { $0.recipient = "dan@" }) == ["Contract question"])
        #expect(subjects(try search { $0.text = "digest" }) == ["Weekly digest"])
        #expect(subjects(try search { $0.text = "Top stories" }) == ["Weekly digest"])  // Mail's preview snippet
        #expect(subjects(try search { $0.flagColor = .red }) == ["Invoice 42"])
        #expect(Set(subjects(try search { $0.isFlagged = true })) == ["Invoice 42", "Re: Contract question"])
        #expect(subjects(try search { $0.hasAttachments = true }) == ["Project kickoff"])
        #expect(subjects(try search { $0.categories = [.transactions] }) == ["Invoice 42"])
        #expect(subjects(try search { $0.mailboxIDs = [fixture.archive2020] }) == ["Archived thing"])
        #expect(subjects(try search { $0.mailboxIDs = [fixture.gmailInbox] }) == ["Gmail hello"])
        #expect(subjects(try search { $0.accountIDs = [fixture.gmail] }) == ["Gmail hello"])
        let unread = try search { $0.isRead = false; $0.mailboxIDs = [fixture.inbox] }
        #expect(Set(subjects(unread)) == ["Project kickoff", "Weekly digest", "Re: Contract question", "Your receipt"])
        let old = try search { $0.dateTo = Date(timeIntervalSince1970: 1_600_000_000) }
        #expect(subjects(old) == ["Archived thing"])
        let recent = try search { $0.dateFrom = fixture.now.addingTimeInterval(-86_400 * 1.2) }
        #expect(Set(subjects(recent)) == ["Project kickoff", "Not downloaded yet"])
    }

    @Test func likeWildcardsAreLiteral() throws {
        #expect(try search { $0.subjectTerms = ["%"] }.messages.isEmpty)
        #expect(try search { $0.sender = "_" }.messages.isEmpty)
    }

    @Test func pagination() throws {
        let all = try search { $0.mailboxIDs = [fixture.inbox] }
        var query = MessageQuery()
        query.mailboxIDs = [fixture.inbox]
        query.limit = 2
        query.offset = 2
        let page = try store.search(query)
        #expect(page.messages.map(\.id) == Array(all.messages.map(\.id)[2..<4]))
        #expect(page.total == all.total)
        #expect(page.hasMore)
        query.sortAscending = true
        query.offset = 0
        #expect(try store.search(query).messages.first?.id == all.messages.last?.id)
        // Short last page and past-the-end pages still report the full total.
        let total = try #require(all.total)
        query.limit = 500
        query.offset = total - 1
        let last = try store.search(query)
        #expect(last.messages.count == 1 && last.total == all.total && !last.hasMore)
        query.offset = total + 5
        #expect(try store.search(query).total == all.total)
    }

    @Test func indexOnlyCountMatchesTheFullQuery() throws {
        let (mailboxes, _) = try store.lookupTables()
        let inboxDeleted = try store.withDB { db in
            try db.scalarInt("SELECT COUNT(*) FROM messages WHERE mailbox = ? AND deleted != 0", [.int(fixture.inbox)]) ?? 0
        }
        #expect(inboxDeleted > 0)  // the subtraction is exercised
        let f = fixture
        let cases: [(inout MessageQuery) -> Void] = [
            { _ in },
            { $0.includeTrashAndJunk = true },
            { $0.mailboxIDs = [f.inbox] },
            { $0.mailboxIDs = [f.inbox, f.archive, f.trash] },
            { $0.accountIDs = [f.icloud] },
            { $0.accountIDs = [f.icloud]; $0.includeTrashAndJunk = true },
            { $0.mailboxIDs = [f.inbox]; $0.dateFrom = f.now.addingTimeInterval(-86_400 * 3) },
            { $0.dateTo = Date(timeIntervalSince1970: 1_600_000_000) },
            { $0.mailboxIDs = [999_999] },
        ]
        for configure in cases {
            var query = MessageQuery()
            configure(&query)
            let fast = try #require(try store.indexOnlyCount(query, mailboxes: mailboxes))
            #expect(Int(fast) == (try store.allMatchingIDs(query).ids.count))
        }
        var labels = MessageQuery()
        labels.mailboxIDs = [fixture.gmailInbox]  // a Gmail label: membership is in `labels`, not the index
        #expect(try store.indexOnlyCount(labels, mailboxes: mailboxes) == nil)
        var unread = MessageQuery()
        unread.mailboxIDs = [fixture.inbox]
        unread.isRead = false
        #expect(try store.indexOnlyCount(unread, mailboxes: mailboxes) == nil)
    }

    @Test func rareFiltersByCandidatesMatchTheFullQuery() throws {
        let (mailboxes, _) = try store.lookupTables()
        let f = fixture
        let cases: [(inout MessageQuery) -> Void] = [
            { $0.subjectTerms = ["invoice"] },
            { $0.subjectTerms = ["kickoff", "invoice"] },
            { $0.subjectTerms = ["no such subject"] },
            { $0.sender = "carol@" },
            { $0.sender = "alice"; $0.subjectTerms = ["kickoff"] },
            { $0.sender = "alice"; $0.accountIDs = [f.icloud] },
            { $0.sender = "alice"; $0.mailboxIDs = [f.inbox] },
            { $0.subjectTerms = ["e"]; $0.isRead = false },
            { $0.subjectTerms = ["e"]; $0.includeTrashAndJunk = true; $0.sortAscending = true },
        ]
        for configure in cases {
            var query = MessageQuery()
            configure(&query)
            let clause = store.whereClauses(for: query, mailboxes: mailboxes)
            let expected = try store.allMatchingIDs(query).ids
            // The candidates path itself: the fixture is too small for `search` to take it every time.
            let candidates = try #require(try store.fewCandidates(clause, scope: 100_000, page: 20))
            #expect(
                try store.matches(
                    among: candidates, whereSQL: clause.sql, bindings: clause.bindings,
                    order: MailStore.dateOrder(ascending: query.sortAscending)) == expected)
            // And `search`, whichever path the fixture's size picks.
            for (offset, limit) in [(0, 20), (0, 1), (1, 2), (expected.count, 5)] {
                query.offset = offset
                query.limit = limit
                let page = try store.search(query)
                #expect(page.messages.map(\.id) == Array(expected.dropFirst(offset).prefix(limit)))
                #expect(page.total == expected.count)
                #expect(page.hasMore == (offset + limit < expected.count))
            }
        }
        // More candidates than looking them up is worth: the date walk instead.
        var common = MessageQuery()
        common.subjectTerms = ["e"]
        #expect(try store.fewCandidates(store.whereClauses(for: common, mailboxes: mailboxes), scope: 3, page: 1) == nil)
    }

    @Test func inMemoryLookupsMatchLike() throws {
        let writer = try SQLiteConnection(path: fixture.location.envelopeIndex.path, readOnly: false)
        try writer.execute("INSERT INTO subjects (subject) VALUES ('Café ÉTÉ report'), ('re: 100% done_now'), ('RE:Upper')")
        try writer.execute("INSERT INTO addresses (address, comment) VALUES ('zoe@example.test', 'Zoë Zed')")
        let tables = try #require(store.currentTextLookups())
        func like(_ table: String, _ condition: String, _ pattern: String) throws -> [Int64] {
            try store.withDB { db in
                try db.all("SELECT ROWID FROM \(table) WHERE \(condition) ORDER BY ROWID", [.text(pattern)]) { $0.int(0) }
            }
        }
        for term in ["invoice", "INVOICE", "kick", "é", "É", "ÉTÉ", "café", "100%", "e_n", "_", "%", "re", "x"] {
            let pattern = SQLiteConnection.likePattern(containing: term)
            #expect(tables.subjects.ids(containing: term)?.sorted() == (try like("subjects", "subject LIKE ? ESCAPE '\\'", pattern)))
            #expect(
                tables.addresses.ids(containing: term)?.sorted()
                    == (try like("addresses", "address LIKE ?1 ESCAPE '\\' OR comment LIKE ?1 ESCAPE '\\'", pattern)))
        }
        for prefix in ["re:", "RE:", "fw:"] {
            #expect(tables.subjects.ids(startingWith: prefix)?.sorted() == (try like("subjects", "subject LIKE ?", prefix + "%")))
        }
        #expect(tables.addresses.ids(containing: "testzo")?.isEmpty == true)  // no match across address and name
        // The searches agree end to end, through the in-memory path and SQL alike.
        #expect(subjects(try search { $0.subjectTerms = ["INVOICE"] }) == ["Invoice 42"])
        #expect(subjects(try search { $0.sender = "CAROL@" }) == ["Invoice 42"])
    }

    @Test func cappedCacheReadsEachFileOnceWithinItsCap() {
        let cache = CappedCache<String>(capacity: 10, size: \.utf8.count)
        var loads = 0
        #expect(cache.value(path: "1.partial.emlx", load: { () -> String? in loads += 1; return "Hello" }) == "Hello")
        _ = cache.value(path: "1.partial.emlx", load: { () -> String? in loads += 1; return "changed" })
        #expect(loads == 1)
        // The full body arrives under another name: read again.
        #expect(cache.value(path: "1.emlx", load: { () -> String? in loads += 1; return "Hi" }) == "Hi")
        // Over the cap (5 + 2 + 7 > 10): the oldest entry makes room, the newer one stays.
        _ = cache.value(path: "2.emlx", load: { () -> String? in loads += 1; return "World!!" })
        _ = cache.value(path: "1.emlx", load: { () -> String? in loads += 1; return "Hi" })
        #expect(loads == 3)
        _ = cache.value(path: "1.partial.emlx", load: { () -> String? in loads += 1; return "Hello" })
        #expect(loads == 4)
        #expect(cache.value(path: "3.emlx", load: { () -> String? in nil }) == nil)
        #expect(cache.value(path: "big", load: { () -> String? in "far more than ten bytes" }) == "far more than ten bytes")
    }

    @Test func cachedTotalsFollowMailWrites() throws {
        var query = MessageQuery()
        query.mailboxIDs = [fixture.inbox]
        query.limit = 1  // a full page: the total comes from the count
        let before = try #require(try store.search(query).total)
        #expect(try store.search(query).total == before)  // the kept total
        let writer = try SQLiteConnection(path: fixture.location.envelopeIndex.path, readOnly: false)
        try writer.execute("UPDATE messages SET deleted = 1 WHERE ROWID = (SELECT MAX(ROWID) FROM messages WHERE mailbox = \(fixture.inbox) AND deleted = 0)")
        #expect(try store.search(query).total == before - 1)
    }

    @Test func filteredPagesInOneMailboxMatchTheFullList() throws {
        var query = MessageQuery()
        query.mailboxIDs = [fixture.inbox]
        query.textTerms = ["e"]  // a filter the indexes alone cannot count: the one-walk path
        let all = try store.allMatchingIDs(query).ids
        #expect(all.count > 2)
        for offset in [0, 1, all.count - 1, all.count + 3] {
            query.limit = 2
            query.offset = offset
            let page = try store.search(query)
            #expect(page.messages.map(\.id) == Array(all.dropFirst(offset).prefix(2)))
            #expect(page.total == all.count)
            #expect(page.hasMore == (offset + page.messages.count < all.count))
        }
    }

    @Test func keptMatchesFollowTheMailbox() throws {
        var query = MessageQuery()
        query.mailboxIDs = [fixture.inbox]
        query.sender = "example.test"  // an unchanging attribute: the list of matches can be kept
        query.limit = 1
        let before = try #require(try store.search(query).total)
        let writer = try SQLiteConnection(path: fixture.location.envelopeIndex.path, readOnly: false)
        let inboxRows = "SELECT ROWID FROM messages WHERE mailbox = \(fixture.inbox) AND deleted = 0"
        // Read state is not part of the match: same total.
        try writer.execute("UPDATE messages SET read = 1 - read WHERE ROWID IN (\(inboxRows))")
        #expect(try store.search(query).total == before)
        // A new message from that sender arrives.
        let added = try fixture.store.addMessage(FixtureMessage(
            subject: "Fresh", from: StandardFixture.alice, to: [StandardFixture.me], date: Date(), mailbox: fixture.inbox, body: "x"))
        #expect(try store.search(query).total == before + 1)
        #expect(try store.search(query).messages.first?.id == added)
        // Mail marks it deleted, then removes it.
        try writer.execute("UPDATE messages SET deleted = 1 WHERE ROWID = \(added)")
        #expect(try store.search(query).total == before)
        try writer.execute("UPDATE messages SET deleted = 0 WHERE ROWID = \(added)")
        #expect(try store.search(query).total == before + 1)
        try writer.execute("DELETE FROM messages WHERE ROWID = \(added)")
        #expect(try store.search(query).total == before)
    }

    @Test func summaryFields() throws {
        let invoice = try store.message(id: fixture.ids["invoice"]!)
        #expect(invoice.sender == StandardFixture.carol)
        #expect(invoice.flagColor == .red)
        #expect(invoice.isRead)
        #expect(invoice.accountName == "iCloud")
        #expect(invoice.mailboxPath == "INBOX")
        #expect(invoice.category == .transactions)
        let answer = try store.message(id: fixture.ids["answer"]!)
        #expect(answer.subject == "Re: Contract question")
        #expect(answer.flagColor == .blue)
        let kickoff = try store.message(id: fixture.ids["kickoff"]!)
        #expect(kickoff.messageIDHeader == "kickoff@example.test")
        #expect(kickoff.mailLink == "message://%3Ckickoff@example.test%3E")
        #expect(kickoff.hasAttachments)
        #expect(kickoff.preview?.hasPrefix("Hi, Let's discuss") == true)
        #expect(throws: MailStoreError.self) { try store.message(id: 999_999) }
    }

    // MARK: Content

    @Test func detailOfPlainMessageWithStrippedAttachment() throws {
        let detail = try store.detail(id: fixture.ids["kickoff"]!)
        #expect(detail.bodyAvailable)
        #expect(detail.textBody?.contains("Kubernetes cluster") == true)
        #expect(detail.to == [StandardFixture.me])
        #expect(detail.attachments == [
            AttachmentInfo(partID: "2", filename: "report.pdf", mimeType: "application/pdf", size: 20, isDownloaded: true)
        ])
        let (info, data) = try store.attachmentData(messageID: fixture.ids["kickoff"]!, attachment: "report.pdf")
        #expect(info.partID == "2")
        #expect(data == Data("%PDF-1.4 fake report".utf8))
    }

    @Test func htmlOnlyMessageGetsTextBody() throws {
        let detail = try store.detail(id: fixture.ids["invoice"]!)
        #expect(detail.textBody == "Invoice #42 & receipt\n\n• Item one\n• Item two")
        #expect(detail.htmlBody?.contains("<b>#42</b>") == true)
        #expect(detail.to.first?.address == "me@icloud.test")
    }

    @Test func latin1Body() throws {
        #expect(try store.detail(id: fixture.ids["archived"]!).textBody == "Un café à Paris, déjà vu.")
    }

    @Test func notDownloadedMessageFallsBackToIndex() throws {
        let detail = try store.detail(id: fixture.ids["pending"]!)
        #expect(!detail.bodyAvailable)
        #expect(detail.textBody == nil)
        #expect(detail.to == [StandardFixture.me])
        #expect(throws: MailStoreError.self) { try store.rawSource(id: fixture.ids["pending"]!) }
    }

    @Test func rawSource() throws {
        let source = String(decoding: try store.rawSource(id: fixture.ids["kickoff"]!), as: UTF8.self)
        #expect(source.contains("Message-ID: <kickoff@example.test>"))
        #expect(!source.contains("<?xml"))
    }

    @Test func threadIsOrderedAndDeduplicated() throws {
        let thread = try store.thread(of: fixture.ids["answer"]!)
        #expect(thread.map(\.subject) == ["Contract question", "Re: Contract question"])
    }

    @Test func messagesByHeader() throws {
        let found = try store.messages(messageIDHeaders: ["kickoff@example.test"], mailboxIDs: [fixture.inbox])
        #expect(found.map(\.id) == [fixture.ids["kickoff"]!])
        #expect(try store.messages(messageIDHeaders: ["kickoff@example.test"], mailboxIDs: [fixture.archive]).isEmpty)
    }

    // MARK: Body search without an index

    @Test func bodyScan() throws {
        let page = try search { $0.bodyText = "kubernetes" }
        #expect(subjects(page) == ["Project kickoff"])
        #expect(page.bodySearchMode == "scan")
        #expect(subjects(try search { $0.bodyText = "CAFE A PARIS" }) == ["Archived thing"])
        #expect(subjects(try search { $0.bodyText = "receipt"; $0.mailboxIDs = [fixture.inbox] }).contains("Invoice 42"))
    }

    @Test func bodyScanBudgetIsReported() throws {
        let page = try search { $0.bodyText = "zzz-not-there"; $0.bodyScanBudget = 2 }
        #expect(page.scanLimited)
        #expect(page.total == nil)
        #expect(page.scannedMessages == 2)
        #expect(page.hasMore)
    }

    // MARK: Insights

    @Test func ownAddressesCanBeExtended() throws {
        #expect(try store.ownAddresses() == ["me@icloud.test"])
        store.registerOwnAddresses(["Me@Gmail.test"], accountID: fixture.gmail)
        #expect(try store.ownAddresses() == ["me@icloud.test", "me@gmail.test"])
    }

    @Test func ownAddressesFollowSentMailButNotOtherWrites() throws {
        #expect(try store.ownAddresses() == ["me@icloud.test"])
        #expect(store.ownAddressDetections == 1)
        // A write that leaves the Sent mailboxes alone reloads mailboxes but keeps the detected addresses.
        let other = FixtureMessage(
            subject: "Hello", from: EmailAddress(address: "x@y.test"), to: [], date: Date(), mailbox: fixture.inbox, body: "")
        try fixture.store.addMessage(other)
        try fixture.store.refreshCounts()
        #expect(try store.mailbox(id: fixture.inbox)?.totalCount == (try fixture.openStore().mailbox(id: fixture.inbox)?.totalCount))
        #expect(store.ownAddressDetections == 1)
        // New mail in Sent from a second address is picked up.
        for n in 0..<6 {
            try fixture.store.addMessage(FixtureMessage(
                subject: "Sent \(n)", from: EmailAddress(address: "work@icloud.test"), to: [], date: Date(),
                mailbox: fixture.sent, body: ""))
        }
        try fixture.store.refreshCounts()
        #expect(try store.ownAddresses() == ["me@icloud.test", "work@icloud.test"])
        #expect(store.ownAddressDetections == 2)
    }

    @Test func mailboxesReloadOnlyWhenAMailboxRowChanges() throws {
        _ = try store.mailboxes()
        #expect(store.mailboxReloads == 1)
        // A new message whose counts Mail has not written yet: the database changed, the mailbox table did not.
        try fixture.store.addMessage(FixtureMessage(
            subject: "Hello", from: EmailAddress(address: "x@y.test"), to: [], date: Date(), mailbox: fixture.inbox, body: ""))
        _ = try store.mailboxes()
        #expect(store.mailboxReloads == 1)
        try fixture.store.refreshCounts()
        #expect(try store.mailbox(id: fixture.inbox)?.totalCount == (try fixture.openStore().mailbox(id: fixture.inbox)?.totalCount))
        #expect(store.mailboxReloads == 2)
        // Same counts, new path.
        try fixture.store.renameMailbox(fixture.archive2020, to: "Archive/Old")
        #expect(try store.mailbox(id: fixture.archive2020)?.path == "Archive/Old")
        #expect(store.mailboxReloads == 3)
    }

    @Test func concurrentCallsRebuildTheCacheOnce() throws {
        let store = try fixture.openStore()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in _ = try? store.accounts() }
        #expect(store.ownAddressDetections == 1)
        #expect(try store.accounts().count == 3)
    }

    @Test func awaitingReplyFindsUnansweredSentMail() throws {
        let waiting = try store.awaitingReply(days: 14, minimumAgeHours: 24)
        // "Quote request" got no answer; "Contract question" was answered by Dan; "Second sent" is 20 days old.
        #expect(waiting.map(\.subject) == ["Quote request"])
        #expect(try store.awaitingReply(days: 30, minimumAgeHours: 24).map(\.subject) == ["Quote request", "Second sent"])
        #expect(try store.awaitingReply(days: 14, minimumAgeHours: 24 * 4).isEmpty)
    }

    @Test func needsResponseSkipsListsNoReplyAndPromotions() throws {
        let needs = try store.needsResponse(days: 7)
        // Kickoff (to me, latest in its conversation) and Dan's answer qualify; digest is a list,
        // the receipt is from no-reply, the invoice is a transaction, the pending one is fine too.
        #expect(Set(needs.map(\.subject)) == ["Project kickoff", "Re: Contract question", "Not downloaded yet"])
        #expect(Set(try store.needsResponse(days: 7, includeRead: false).map(\.subject)) == ["Project kickoff", "Re: Contract question"])
    }

    @Test func statisticsAndTopSenders() throws {
        let stats = try store.statistics(days: 30)
        #expect(stats.received == 10)
        #expect(stats.sentByMe == 3)
        #expect(stats.flagged == 2)
        #expect(stats.withAttachments == 1)
        #expect(stats.categories["promotions"] == 1)
        let senders = try store.topSenders(days: 30, limit: 20)
        #expect(!senders.contains { $0.key == "me@icloud.test" })
        #expect(senders.count == 7)
        #expect(senders.first { $0.key == "alice@example.test" }?.name == "Alice Martin")
        #expect(senders.first { $0.key == "alice@example.test" }?.unread == 1)
        let domains = try store.topSenders(days: 30, byDomain: true, limit: 10)
        #expect(domains.first?.key == "example.test")
    }

    // MARK: Robustness

    @Test func unsupportedSchemaIsDetected() throws {
        let broken = try FixtureMailStore()
        defer { broken.remove() }
        let db = try SQLiteConnection(path: broken.location.envelopeIndex.path, readOnly: false)
        try db.execute("DROP INDEX messages_conversation_id_index; ALTER TABLE messages DROP COLUMN conversation_id")
        #expect {
            _ = try MailStore(location: broken.location)
        } throws: { error in
            guard case MailStoreError.unsupportedSchema(let missing) = error else { return false }
            return missing == ["messages.conversation_id"]
        }
    }

    @Test func storeSeesNewMessagesWithoutReopening() throws {
        let before = try store.search(MessageQuery()).total ?? 0
        try fixture.store.addMessage(
            FixtureMessage(subject: "Fresh", from: StandardFixture.bob, to: [StandardFixture.me], date: Date(), mailbox: fixture.inbox, body: "new"))
        try fixture.store.refreshCounts()
        #expect(try store.search(MessageQuery()).total == before + 1)
        #expect(try store.mailbox(id: fixture.inbox)?.totalCount == 7)
    }
}
