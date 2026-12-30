import Foundation
import MCP
import MailAutomation
import MailFixtures
import MailStore
import Testing

@testable import MailMCPKit

/// The import route (issue #2): the server writes the message, Mail imports it, moves it to Drafts, and redirects it.
@Suite("Import route")
final class ImportComposeTests {
    let h: Harness
    /// Sources Mail "imported", newest last.
    let imported = Box<[String]>([])
    /// Mail has not written the imported message's body yet.
    let withoutFile = Box(false)

    init() throws {
        var settings = Harness.sendingAllowed
        settings.importCompose = true
        h = try Harness(settings: settings)
        h.toolbox.importTimeout = 1
        let withoutFile = self.withoutFile
        let lastImport = Box<FixtureMessage?>(nil)
        h.automation.defaultSender = StandardFixture.me.formatted
        let fixture = h.fixture
        let imported = self.imported
        // Mail: the import lands in On My Mac › Import › Apple Mail MCP; a move to Drafts lands there.
        h.automation.onImport = { path in
            let emlx = try String(contentsOf: URL(filePath: path).appending(path: "Messages/1.emlx"), encoding: .utf8)
            imported.value.append(emlx)
            let header = try #require(emlx.split(separator: "\n").first { $0.hasPrefix("Message-Id: <") })
            let box = try fixture.store.addMailbox(accountID: fixture.local, path: "Import/Apple Mail MCP", scheme: "local")
            var message = FixtureMessage(
                subject: "imported", from: StandardFixture.me, to: [], date: fixture.now, mailbox: box, body: "Imported")
            message.messageID = String(header.dropFirst("Message-Id: <".count).dropLast())
            lastImport.value = message
            _ = try fixture.store.addMessage(message)
        }
        h.automation.onMove = { ids, target in
            guard target.path == "Drafts" else { return }
            for id in ids {
                guard let moved = try? fixture.store.moveMessage(id, to: fixture.drafts) else { continue }
                // Mail writes the moved message's file a moment later; `withoutFile` is before that.
                if !withoutFile.value, var message = lastImport.value {
                    message.mailbox = fixture.drafts
                    try? fixture.store.writeEmlx(rowID: moved, mailbox: fixture.drafts, message: message)
                }
            }
        }
    }
    deinit { h.remove() }

    func composes() -> Int { h.automation.calls.filter { if case .compose = $0 { true } else { false } }.count }

    @Test func draftGoesThroughImportAndDrafts() async throws {
        let json = try await h.json(
            "compose_email",
            ["to": ["a@example.com"], "bcc": ["hidden@example.com"], "subject": "Bonjour", "html": "<p>Hi <b>there</b></p>"])
        #expect(json["result"] as? String == "saved to Drafts")
        #expect(json["via"] as? String == "import")
        #expect(json["leftover_mailbox"] as? String == "On My Mac/Import")
        let draftID = try #require((json["draft_id"] as? NSNumber)?.int64Value)
        #expect(try h.toolbox.store.message(id: draftID).mailboxID == h.fixture.drafts)
        #expect(composes() == 0)
        let source = try #require(imported.value.last)
        // A draft keeps its Bcc; Mail's own draft marker and flags are there.
        #expect(source.contains("Bcc: hidden@example.com"))
        #expect(source.contains("X-Uniform-Type-Identifier: com.apple.mail-draft"))
        #expect(source.contains("<integer>\(ImportMailbox.draftFlags)</integer>"))
        #expect(!source.contains("blockquote"))
    }

    /// Issue #19: without a Drafts mailbox for the account, the message went through Mail's compose instead.
    @Test func draftGoesToDraftsBelowTheInbox() async throws {
        let fixture = h.fixture
        let nested = try fixture.addNestedAccount()
        // Mail lists an account's addresses itself, whatever its Sent mailbox is called.
        _ = try h.toolbox.store.accounts()
        try h.toolbox.store.registerOwnAddresses([nested.me.address], accountID: nested.id)
        h.automation.onMove = { ids, target in
            guard target == MailboxTarget(accountID: nested.id, path: "INBOX/Drafts") else { return }
            for id in ids { _ = try? fixture.store.moveMessage(id, to: nested.drafts) }
        }
        let json = try await h.json(
            "compose_email", ["from": "me@nested.test", "to": ["a@example.com"], "subject": "Bonjour", "body": "Text"])
        #expect(json["via"] as? String == "import")
        let draftID = try #require((json["draft_id"] as? NSNumber)?.int64Value)
        #expect(try h.toolbox.store.message(id: draftID).mailboxID == nested.drafts)
        #expect(composes() == 0)
    }

    @Test func sendRedirectsTheDraftWithoutABccHeader() async throws {
        let json = try await h.json(
            "compose_email",
            ["to": ["a@example.com"], "cc": ["c@example.com"], "bcc": ["hidden@example.com"], "subject": "Hello", "body": "Text",
             "mode": "send"])
        #expect(json["result"] as? String == "sent")
        #expect(json["via"] as? String == "import")
        let redirect = h.automation.calls.compactMap { call -> ([String], [String], [String])? in
            if case .redirect(_, let box, let to, let cc, let bcc) = call, box.path == "Drafts" { (to, cc, bcc) } else { nil }
        }
        #expect(redirect.count == 1)
        #expect(redirect.first?.0 == ["a@example.com"] && redirect.first?.1 == ["c@example.com"] && redirect.first?.2 == ["hidden@example.com"])
        #expect(composes() == 0)
        let source = try #require(imported.value.last)
        #expect(!source.contains("Bcc:"))
        #expect(source.contains("Cc: c@example.com"))
    }

    @Test func noRedirectBeforeMailHasTheBody() async throws {
        withoutFile.value = true
        let (text, isError) = await h.call(
            "compose_email", ["to": ["a@example.com"], "subject": "Hello", "body": "Text", "mode": "send"])
        #expect(isError)
        #expect(text.contains("nothing was sent"))
        #expect(!h.automation.calls.contains { if case .redirect = $0 { true } else { false } })
        #expect(composes() == 0)
    }

    @Test func noKnownSenderFallsBackToCompose() async throws {
        h.automation.defaultSender = nil
        let json = try await h.json("compose_email", ["to": ["a@example.com"], "subject": "Hi", "body": "Text", "mode": "send"])
        #expect(json["via"] == nil)
        #expect(composes() == 1)
        #expect(!h.automation.calls.contains { if case .importMailbox = $0 { true } else { false } })
    }

    @Test func openModeKeepsTheComposeWindow() async throws {
        _ = try await h.json("compose_email", ["to": ["a@example.com"], "subject": "Hi", "body": "Text", "mode": "open"])
        #expect(composes() == 1)
    }

    func replies() -> Int { h.automation.calls.filter { if case .reply = $0 { true } else { false } }.count }

    /// The decoded text/plain part of the last imported source.
    func importedText() throws -> String {
        let source = try #require(imported.value.last)
        let part = try #require(source.components(separatedBy: "Content-Type: text/plain; charset=utf-8\nContent-Transfer-Encoding: base64\n\n").last)
        let encoded = part.prefix { $0 != "-" && $0 != "<" }.replacingOccurrences(of: "\n", with: "")
        return String(decoding: try #require(Data(base64Encoded: encoded)), as: UTF8.self)
    }

    /// Issue #10: Mail's compose put the reply inside its quote wrapper and left the plain-text part empty.
    @Test func replyDraftIsImportedWithTheReplyAboveTheQuote() async throws {
        let json = try await h.json("reply_to_message", ["id": .int(Int(h.id("kickoff"))), "body": "Sounds good."])
        #expect(json["result"] as? String == "saved to Drafts")
        #expect(json["via"] as? String == "import")
        #expect(json["note"] as? String == "Mail left an empty mailbox, On My Mac/Import; delete it in Mail when convenient.")
        let draftID = try #require((json["draft_id"] as? NSNumber)?.int64Value)
        #expect(try h.toolbox.store.message(id: draftID).mailboxID == h.fixture.drafts)
        #expect(replies() == 0)
        let source = try #require(imported.value.last)
        #expect(source.contains("In-Reply-To: <kickoff@example.test>"))
        #expect(source.contains("References: <kickoff@example.test>"))
        #expect(source.contains("To: \"Alice Martin\" <alice@example.test>"))
        #expect(source.contains("Subject: Re: Project kickoff"))
        // Sent from the address the original went to, and no quote wrapper around the reply.
        #expect(source.contains("From: me@icloud.test"))
        #expect(!source.contains("blockquote"))
        let text = try importedText()
        #expect(text.hasPrefix("Sounds good.\n\nOn "))
        #expect(text.contains("> Let's discuss the Kubernetes cluster"))
    }

    @Test func replySendRedirectsTheImportedDraft() async throws {
        let json = try await h.json(
            "reply_to_message", ["id": .int(Int(h.id("kickoff"))), "body": "On it.", "cc": ["c@example.com"], "mode": "send"])
        #expect(json["result"] as? String == "sent")
        #expect(json["via"] as? String == "import")
        let redirect = h.automation.calls.compactMap { call -> ([String], [String])? in
            if case .redirect(_, let box, let to, let cc, _) = call, box.path == "Drafts" { (to, cc) } else { nil }
        }
        #expect(redirect.count == 1)
        #expect(redirect.first?.0 == ["alice@example.test"] && redirect.first?.1 == ["c@example.com"])
        #expect(replies() == 0)
    }

    @Test func replyCarriesTheThreadsReferences() async throws {
        var message = FixtureMessage(
            subject: "Re: Plan", from: StandardFixture.alice, to: [StandardFixture.me], date: h.fixture.now, mailbox: h.fixture.inbox,
            body: "Third in the thread")
        message.messageID = "third@example.test"
        message.extraHeaders = ["References: <first@example.test>\r\n <second@example.test>"]
        let id = try h.fixture.store.addMessage(message)
        _ = try await h.json("reply_to_message", ["id": .int(Int(id)), "body": "Agreed."])
        let source = try #require(imported.value.last)
        #expect(source.contains("In-Reply-To: <third@example.test>"))
        #expect(source.contains("References: <first@example.test>\n <second@example.test>\n <third@example.test>"))
        #expect(source.contains("Subject: Re: Plan\n"))
    }

    func addOriginal(_ configure: (inout FixtureMessage) -> Void) throws -> Int64 {
        var message = FixtureMessage(
            subject: "Plan", from: StandardFixture.alice, to: [StandardFixture.me], date: h.fixture.now, mailbox: h.fixture.inbox,
            body: "Original")
        message.messageID = "plan-\(UUID().uuidString)@example.test"
        configure(&message)
        return try h.fixture.store.addMessage(message)
    }

    func header(_ name: String) throws -> String? {
        let source = try #require(imported.value.last)
        return source.split(separator: "\n").first { $0.hasPrefix("\(name): ") }.map { String($0.dropFirst(name.count + 2)) }
    }

    @Test func replyAllKeepsCcInCc() async throws {
        let bob = EmailAddress(address: "bob@example.test", name: "Bob")
        let carol = EmailAddress(address: "carol@example.test", name: nil)
        let id = try addOriginal { $0.to = [StandardFixture.me, bob]; $0.cc = [carol] }
        _ = try await h.json("reply_to_message", ["id": .int(Int(id)), "body": "All", "reply_all": true, "cc": ["dan@example.test", "bob@example.test"]])
        #expect(try header("To") == "\"Alice Martin\" <alice@example.test>, \"Bob\" <bob@example.test>")
        #expect(try header("Cc") == "carol@example.test, dan@example.test")
    }

    @Test func replyToYourOwnMessageGoesToItsRecipients() async throws {
        let id = try addOriginal { $0.from = StandardFixture.me; $0.to = [StandardFixture.bob]; $0.mailbox = h.fixture.sent }
        _ = try await h.json("reply_to_message", ["id": .int(Int(id)), "body": "Following up"])
        #expect(try header("To")?.contains(StandardFixture.bob.address) == true)
        #expect(try header("To")?.contains(StandardFixture.me.address) == false)
        #expect(try header("From") == StandardFixture.me.address)
    }

    @Test func replyGoesToEveryReplyToAddress() async throws {
        let id = try addOriginal { $0.extraHeaders = ["Reply-To: a@example.test, \"B, Team\" <b@example.test>"] }
        _ = try await h.json("reply_to_message", ["id": .int(Int(id)), "body": "Both"])
        #expect(try header("To") == "a@example.test, \"B, Team\" <b@example.test>")
    }

    @Test func replyToListMailLeavesFromTheAccountThatGotIt() async throws {
        let id = try addOriginal { $0.to = [EmailAddress(address: "team@lists.example.test", name: nil)] }
        _ = try await h.json("reply_to_message", ["id": .int(Int(id)), "body": "Hi"])
        #expect(try header("From") == StandardFixture.me.address)
    }

    @Test func replyHTMLKeepsTheReplyOutsideTheQuote() async throws {
        _ = try await h.json("reply_to_message", ["id": .int(Int(h.id("kickoff"))), "html": "<p>Yes, <b>Tuesday</b>.</p>"])
        let source = try #require(imported.value.last)
        let part = try #require(source.components(separatedBy: "Content-Type: text/html; charset=utf-8\nContent-Transfer-Encoding: base64\n\n").last)
        let encoded = part.prefix { $0 != "-" && $0 != "<" }.replacingOccurrences(of: "\n", with: "")
        let html = String(decoding: try #require(Data(base64Encoded: encoded)), as: UTF8.self)
        let reply = try #require(html.range(of: "<p>Yes, <b>Tuesday</b>.</p>"))
        let quote = try #require(html.range(of: "<blockquote type=\"cite\">"))
        #expect(reply.upperBound <= quote.lowerBound)
        #expect(try importedText().hasPrefix("Yes, Tuesday."))
    }

    @Test func scheduledReplyGoesThroughImport() async throws {
        h.approvals.beat()
        let tomorrow = ISO8601DateFormatter().string(from: Date().addingTimeInterval(86_400))
        _ = try await h.json("reply_to_message", ["id": .int(Int(h.id("kickoff"))), "body": "Later.", "send_at": .string(tomorrow)])
        _ = await h.toolbox.runDueSchedules(now: Date().addingTimeInterval(2 * 86_400))
        #expect(replies() == 0)
        #expect(h.automation.calls.contains { if case .redirect = $0 { true } else { false } })
        #expect(try #require(imported.value.last).contains("In-Reply-To: <kickoff@example.test>"))
    }

    @Test func replyOpenModeKeepsMailsReply() async throws {
        let json = try await h.json("reply_to_message", ["id": .int(Int(h.id("kickoff"))), "body": "Hi", "mode": "open"])
        #expect(json["via"] == nil && json["note"] == nil)
        #expect(replies() == 1)
    }

    @Test func settingOffRepliesThroughMailAndSaysSo() async throws {
        var settings = Harness.sendingAllowed
        settings.importCompose = false
        try settings.save(to: h.support.appending(path: "settings.json"))
        let json = try await h.json("reply_to_message", ["id": .int(Int(h.id("kickoff"))), "body": "Hi"])
        #expect(replies() == 1)
        #expect(json["via"] == nil)
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 {
            #expect((json["note"] as? String)?.contains("Write mail without Mail's reply quote") == true)
        }
    }

    @Test func settingOffUsesCompose() async throws {
        var settings = Harness.sendingAllowed
        settings.importCompose = false
        try settings.save(to: h.support.appending(path: "settings.json"))
        _ = try await h.json("compose_email", ["to": ["a@example.com"], "subject": "Hi", "body": "Text", "mode": "send"])
        #expect(composes() == 1)
    }
}

@Suite("Message source")
struct MessageSourceTests {
    func source(subject: String = "Hello", html: String? = nil, attachments: [MessageSource.Attachment] = []) -> String {
        let message = MessageSource(
            from: EmailAddress(address: "me@example.com", name: "Mickaël Palma"), to: ["a@example.com", "Bé <b@example.com>"], cc: [],
            bcc: [], subject: subject, text: "Ligne 1\nLigne 2", html: html, attachments: attachments, messageID: "id-1@example.com",
            date: Date(timeIntervalSince1970: 1_793_966_400))
        return String(decoding: message.data(), as: UTF8.self)
    }

    @Test func headersAreEncodedWhenNotAscii() {
        let text = source(subject: "Assurance habitation – infos")
        #expect(text.contains("Subject: =?utf-8?B?"))
        #expect(text.contains("From: =?utf-8?B?") && text.contains("<me@example.com>"))
        #expect(text.contains("To: a@example.com, =?utf-8?B?"))
        #expect(text.contains("Message-Id: <id-1@example.com>"))
        #expect(text.contains("Date: Fri, 6 Nov 2026"))
    }

    @Test func plainTextAloneIsOnePart() {
        let text = source()
        #expect(text.contains("Content-Type: text/plain; charset=utf-8"))
        #expect(!text.contains("multipart"))
        #expect(text.contains(Data("Ligne 1\nLigne 2".utf8).base64EncodedString()))
    }

    @Test func htmlMakesAnAlternativeWithAFullDocument() throws {
        let text = source(html: "<p>Hi</p>")
        #expect(text.contains("multipart/alternative"))
        let htmlPart = try #require(text.components(separatedBy: "Content-Type: text/html; charset=utf-8\nContent-Transfer-Encoding: base64\n\n").last)
        let encoded = htmlPart.prefix { $0 != "-" }.replacingOccurrences(of: "\n", with: "")
        let decoded = String(decoding: try #require(Data(base64Encoded: encoded)), as: UTF8.self)
        #expect(decoded.hasPrefix("<html>") && decoded.contains("<body><p>Hi</p></body>"))
    }

    @Test func attachmentsMakeAMixedMessage() {
        let text = source(attachments: [.init(name: "Facture été.pdf", contentType: "application/pdf", data: Data([1, 2, 3]))])
        #expect(text.contains("multipart/mixed"))
        #expect(text.contains("Content-Disposition: attachment; filename*=utf-8''Facture%20%C3%A9t%C3%A9.pdf"))
        #expect(text.contains("Content-Type: application/pdf; name*=utf-8''"))
        #expect(text.contains(Data([1, 2, 3]).base64EncodedString()))
    }

    @Test func longSubjectsSplitIntoShortEncodedWords() {
        let words = MessageSource.encodedWord(String(repeating: "é", count: 60)).components(separatedBy: "\n ")
        #expect(words.count > 1)
        #expect(words.allSatisfy { $0.count <= 75 })
    }

    @Test func replyHeadersFollowTheOriginal() {
        var message = MessageSource(
            from: EmailAddress(address: "me@example.com"), to: ["a@example.com"], cc: [], bcc: [], subject: "Re: x", text: "y",
            html: nil, attachments: [], messageID: "new@example.com", date: Date(timeIntervalSince1970: 0))
        #expect(!String(decoding: message.data(), as: UTF8.self).contains("In-Reply-To"))
        message.inReplyTo = "b@x"
        message.references = ["a@x", "b@x"]
        let text = String(decoding: message.data(), as: UTF8.self)
        #expect(text.contains("In-Reply-To: <b@x>\nReferences: <a@x>\n <b@x>\n"))
    }

    @Test func messageIDsAreReadFromAHeader() {
        #expect(MailToolbox.messageIDs(in: "<a@x> <b@x>\r\n\t<a@x> junk <c@x>") == ["a@x", "b@x", "c@x"])
        #expect(MailToolbox.messageIDs(in: "") == [])
        #expect(MailToolbox.messageIDs(in: "<unclosed@x") == [])
    }

    @Test func emlxStartsWithTheMessageLength() throws {
        let source = Data("Subject: x\n\nbody\n".utf8)
        let emlx = ImportMailbox.emlx(source, received: Date(timeIntervalSince1970: 0))
        let text = String(decoding: emlx, as: UTF8.self)
        #expect(text.hasPrefix("\(source.count)\nSubject: x"))
        #expect(text.contains("<key>flags</key>\n\t<integer>\(ImportMailbox.draftFlags)</integer>"))
    }

    @Test func settingIsOffByDefaultAndReadFromFile() throws {
        #expect(Settings().importCompose == false)
        let decoded = try JSONDecoder().decode(Settings.self, from: Data(#"{"importCompose": true}"#.utf8))
        #expect(decoded.importCompose)
    }
}

/// A mutable value the Mail stand-in's closures can append to.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
