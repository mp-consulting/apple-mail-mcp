#if os(macOS)
import AppKit
#endif
import Foundation
import MCP
import MailAutomation
import MailStore

extension MailToolbox {
    var composeTools: [ToolDefinition] { [composeEmail, replyToMessage, forwardMessage, openInMail] }

    static let sendAtSchema = Schema.string(
        "Send later instead: an ISO 8601 time (or YYYY-MM-DD for 8:00 that day); the menu bar app sends it then")

    static let modeSchema = Schema.string(
        "draft (default): save to Drafts · open: leave a compose window for the user · send: deliver now",
        enum: DeliveryMode.allCases.map(\.rawValue))

    func validatedAttachments(_ arguments: Arguments) throws -> [String] {
        let guardian = pathGuard
        return try arguments.strings("attachments").map { try guardian.checkAttachment($0) }
    }

    func validatedSender(_ arguments: Arguments) throws -> String? {
        guard let from = try arguments.string("from") else { return nil }
        let own = try store.ownAddresses()
        let address = MIME.parseAddressList(from).first?.address.lowercased() ?? from.lowercased()
        if !own.isEmpty, !own.contains(address) {
            throw ToolError("from must be one of your addresses: \(own.sorted().joined(separator: ", "))")
        }
        return from
    }

    /// Replying to or forwarding an unsent draft can hang Mail; it is not something Mail's UI allows either.
    static func refuseDrafts(_ mailbox: Mailbox, id: Int64) throws {
        if mailbox.role == .drafts || mailbox.role == .outbox {
            throw ToolError("Message \(id) is an unsent draft. Open it in Mail (open_in_mail) or compose a new message instead.")
        }
    }

    /// After a draft save: waits for the draft to land in Mail's database, then closes the
    /// compose object. Returns the draft's message id, or nil if Mail is still saving.
    /// `after` is the highest ROWID before composing: Mail's ROWIDs only grow, so only a newer
    /// row can be this draft (an older one could be a previous attempt that finished late).
    func settleDraft(_ handle: ComposeHandle?, subject: String, after: Int64) async -> Int64? {
        guard let handle else { return nil }
        let drafts = ((try? store.mailboxes()) ?? []).filter { $0.role == .drafts }.map(\.id)
        var query = MessageQuery()
        query.mailboxIDs = drafts
        query.limit = 20
        var found: Int64?
        for _ in 0..<50 where !drafts.isEmpty {
            if let page = try? store.search(query),
               let match = page.messages.first(where: { $0.id > after && $0.subject == subject })
            {
                found = match.id
                break
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if found != nil { try? await automation.closeCompose(handle) }
        return found
    }

    /// Saves or sends `outgoing` through the import route when ``Settings/importCompose`` is on; nil when the usual
    /// compose should run (setting off, `.open`, or the route cannot take this message, e.g. no Drafts mailbox).
    func composeViaImport(_ outgoing: OutgoingMessage, mode: DeliveryMode) async throws -> ImportComposer.Result? {
        guard settings.current.importCompose, mode != .open else { return nil }
        do {
            var composer = ImportComposer(store: try store, automation: automation)
            composer.timeout = importTimeout
            return try await composer.deliver(outgoing, mode: mode)
        } catch is ImportComposer.Unavailable {
            return nil
        }
    }

    /// The reply fields that tell the user about the import route's leftover mailbox.
    static func importNotes(_ result: ImportComposer.Result) -> [(String, JSON?)] {
        [
            ("via", .string("import")),
            ("leftover_mailbox", result.leftover.map(JSON.string)),
            ("note", result.leftover.map { .string("Mail left an empty mailbox, \($0); delete it in Mail when convenient.") }),
        ]
    }

    func draftResult(_ mode: DeliveryMode, draftID: Int64?) -> [(String, JSON?)] {
        guard mode == .draft else { return [("result", .string(describe(mode)))] }
        if let draftID { return [("result", .string(describe(mode))), ("draft_id", .int(draftID))] }
        return [("result", .string("saving to Drafts; Mail has not finished yet, so its compose window stays open"))]
    }

    func describe(_ mode: DeliveryMode) -> String {
        switch mode {
        case .draft: "saved to Drafts"
        case .open: "opened in Mail for review"
        case .send: "sent"
        }
    }

    var composeEmail: ToolDefinition {
        ToolDefinition(
            tool: Self.tool(
                "compose_email", "Compose email",
                "Write a new email as plain text. Saved as a draft unless mode says otherwise.",
                Schema.object(
                    [
                        "to": Schema.strings("Recipient addresses"),
                        "cc": Schema.strings("Cc addresses"),
                        "bcc": Schema.strings("Bcc addresses"),
                        "subject": Schema.string("Subject"),
                        "body": Schema.string("Plain-text body (or the fallback when html is given)"),
                        "html": Schema.string("Formatted body in HTML (bold, links, lists, tables…); Mail sends it as an HTML email"),
                        "from": Schema.string("Send from this address (one of yours; default: Mail's default)"),
                        "attachments": Schema.strings("Absolute paths of files to attach"),
                        "mode": Self.modeSchema,
                        "send_at": Self.sendAtSchema,
                    ], required: ["to", "subject"]), kind: .compose, openWorld: true),
            kind: .compose
        ) { [automation] arguments in
            let to = try arguments.strings("to")
            let cc = try arguments.strings("cc")
            let bcc = try arguments.strings("bcc")
            guard !to.isEmpty || !cc.isEmpty || !bcc.isEmpty else { throw ToolError("to is required") }
            try Self.validateAddresses(to, field: "to")
            try Self.validateAddresses(cc, field: "cc")
            try Self.validateAddresses(bcc, field: "bcc")
            let subject = try arguments.string("subject") ?? ""
            let html = try arguments.string("html")
            let body = try arguments.string("body") ?? html.map { HTMLText.plainText(fromHTML: $0) } ?? ""
            guard !body.isEmpty || html != nil else { throw ToolError("body or html is required") }
            let mode = try Self.mode(arguments)
            let from = try self.validatedSender(arguments)
            let attachments = try self.validatedAttachments(arguments)
            if let sendAt = try self.scheduleDate(arguments, key: "send_at") {
                return try await self.scheduleSend(
                    tool: "compose_email", sendAt: sendAt, from: from, to: to, cc: cc, bcc: bcc, subject: subject, body: body, html: html,
                    attachments: attachments)
            }
            if mode == .send {
                try await self.authorizeSend(
                    tool: "compose_email", from: from, to: to, cc: cc, bcc: bcc, subject: subject, body: body,
                    attachments: attachments)
            }
            let outgoing = OutgoingMessage(from: from, to: to, cc: cc, bcc: bcc, subject: subject, body: body, html: html, attachments: attachments)
            if let imported = try await self.composeViaImport(outgoing, mode: mode) {
                return ToolReply(
                    json: .obj(
                        self.draftResult(mode, draftID: imported.draftID) + [("to", .array(to.map { .string($0) })), ("subject", .string(subject))]
                            + Self.importNotes(imported)),
                    summary: "\(mode.rawValue) (import): \(Render.truncate(subject, 60))", messageID: imported.draftID)
            }
            let started = (try? self.store.maxMessageRowID()) ?? .max
            let handle = try await automation.compose(outgoing, mode: mode)
            let draftID = mode == .draft ? await self.settleDraft(handle, subject: subject, after: started) : nil
            return ToolReply(
                json: .obj(self.draftResult(mode, draftID: draftID) + [("to", .array(to.map { .string($0) })), ("subject", .string(subject))]),
                summary: "\(mode.rawValue): \(Render.truncate(subject, 60))", messageID: draftID)
        }
    }

    /// Who a reply goes to, as Mail's Reply and Reply All address it: every Reply-To address (or the sender); for a
    /// message you sent, its recipients instead. Reply all adds the other recipients, the original's Cc staying in
    /// Cc, without your own addresses. Each is "Name <address>" when the original named it.
    func replyAddressing(_ original: MessageDetail, replyAll: Bool) throws -> (to: [String], cc: [String]) {
        let own = try store.ownAddresses()
        func isOwn(_ address: EmailAddress) -> Bool { own.contains(address.address.lowercased()) }
        let fromMe = isOwn(original.summary.sender)
        var to = fromMe ? original.to : (original.replyTo.isEmpty ? [original.summary.sender] : original.replyTo)
        var cc: [EmailAddress] = []
        if replyAll {
            if !fromMe { to += original.to.filter { !isOwn($0) } }
            cc = original.cc.filter { !isOwn($0) }
        }
        var seen = Set<String>()
        to = to.filter { seen.insert($0.address.lowercased()).inserted }
        cc = cc.filter { seen.insert($0.address.lowercased()).inserted }
        return (to.map(Self.headerAddress), cc.map(Self.headerAddress))
    }

    /// Everyone a reply goes to (To, then Cc), as bare addresses: what the send approval shows and a scheduled send keeps.
    func replyRecipients(_ original: MessageDetail, replyAll: Bool) throws -> [String] {
        let addressing = try replyAddressing(original, replyAll: replyAll)
        return (addressing.to + addressing.cc).map { MIME.parseAddressList($0).first?.address ?? $0 }
    }

    /// `"Name" <address>`, quoted so a name with a comma stays one address; the address alone without a name.
    static func headerAddress(_ address: EmailAddress) -> String {
        guard let name = address.name, !name.isEmpty else { return address.address }
        return "\"\(name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" <\(address.address)>"
    }

    /// Saves or sends a reply through the import route (``composeViaImport``), with the threading headers Mail's own
    /// reply would add. nil when the usual reply should run: setting off, `.open`, an original without a Message-ID
    /// (nothing to thread on), or a message the route cannot take.
    func replyViaImport(
        _ original: MessageDetail, replyAll: Bool, cc: [String], bcc: [String], subject: String, body: String, html: String?,
        attachments: [String], mode: DeliveryMode
    ) async throws -> ImportComposer.Result? {
        guard settings.current.importCompose, mode != .open, let threading = Self.replyThreading(original) else { return nil }
        let addressing = try replyAddressing(original, replyAll: replyAll)
        var seen = Set((addressing.to + addressing.cc).compactMap { MIME.parseAddressList($0).first?.address.lowercased() })
        let extraCc = cc.filter { seen.insert((MIME.parseAddressList($0).first?.address ?? $0).lowercased()).inserted }
        let outgoing = OutgoingMessage(
            from: try replySender(original), to: addressing.to, cc: addressing.cc + extraCc, bcc: bcc,
            subject: subject, body: body, html: html, attachments: attachments, inReplyTo: threading.inReplyTo,
            references: threading.references)
        return try await composeViaImport(outgoing, mode: mode)
    }

    /// `In-Reply-To` and `References` for a reply: the original's Message-ID, after its own References (or, without
    /// them, its In-Reply-To), as RFC 5322 § 3.6.4 describes. nil when the original has no Message-ID.
    static func replyThreading(_ original: MessageDetail) -> (inReplyTo: String, references: [String])? {
        guard let id = original.summary.messageIDHeader, !id.isEmpty else { return nil }
        func header(_ name: String) -> String {
            original.headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value ?? ""
        }
        var references = messageIDs(in: header("References"))
        if references.isEmpty { references = Array(messageIDs(in: header("In-Reply-To")).prefix(1)) }
        references.removeAll { $0 == id }
        return (id, references + [id])
    }

    /// The `<…>` message ids in a header, without their angle brackets.
    static func messageIDs(in header: String) -> [String] {
        var ids: [String] = []
        var rest = header[...]
        while let open = rest.firstIndex(of: "<"), let close = rest[open...].firstIndex(of: ">") {
            let id = rest[rest.index(after: open)..<close].trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty, !ids.contains(id) { ids.append(id) }
            rest = rest[rest.index(after: close)...]
        }
        return ids
    }

    /// The address a reply leaves from, as Mail's own reply picks it: yours the original was sent to (or sent from),
    /// else the first address of the account that holds the original (mail that came by Bcc, a list or an alias);
    /// nil (Mail's default sender) when neither is known.
    func replySender(_ original: MessageDetail) throws -> String? {
        let own = try store.ownAddresses()
        if let match = ([original.summary.sender] + original.to + original.cc).first(where: { own.contains($0.address.lowercased()) }) {
            return match.address
        }
        return try store.accounts().first { $0.id == original.summary.accountID }?.emailAddresses.first
    }

    /// Mail 16 puts a body set by scripting inside its quote wrapper, so a reply through Mail's
    /// compose reads as part of the quote in other mail apps, and its plain-text part is empty (issue #10). Said when
    /// the import route, which avoids it, is off.
    func replyQuoteNote(_ mode: DeliveryMode) -> String? {
        #if os(macOS)
        guard mode != .open, !settings.current.importCompose, Self.mailWrapsScriptedBodies else { return nil }
        return "Mail may show this reply inside the quoted original. Turn on Settings › Sending › "
            + "\"Write mail without Mail's reply quote\" in the Apple Mail MCP menu bar app to avoid it."
        #else
        return nil
        #endif
    }

    #if os(macOS)
    /// Mail 16 and later wrap a body set by scripting in their quote (reproduced on 16.0, builds 3864.600 and 3901.300).
    static let mailWrapsScriptedBodies: Bool = {
        let info = Bundle(url: URL(filePath: "/System/Applications/Mail.app"))?.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        return (Int(version.split(separator: ".").first ?? "") ?? 0) >= 16
    }()
    #endif

    /// The reply body with a plain-text quote of the original below it.
    static func quotedReply(body: String, original: MessageDetail) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let attribution = "On \(formatter.string(from: original.summary.dateReceived)), \(original.summary.sender.formatted) wrote:"
        let originalText = Render.truncate(original.textBody ?? original.summary.preview ?? "", 20_000)
        let quoted = originalText.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> \($0)" }.joined(separator: "\n")
        return body + "\n\n" + attribution + "\n" + quoted + "\n"
    }

    /// HTML reply with the original quoted below it, formatting kept when it was HTML.
    static func quotedReplyHTML(html: String, original: MessageDetail) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let attribution = RichText.escape(
            "On \(formatter.string(from: original.summary.dateReceived)), \(original.summary.sender.formatted) wrote:")
        let quoted = original.htmlBody.map(Self.htmlBodyContent)
            ?? RichText.escape(original.textBody ?? original.summary.preview ?? "")
        return "\(html)<br><br><div>\(attribution)</div><blockquote type=\"cite\">\(quoted)</blockquote>"
    }

    /// The inside of an HTML document's <body>, so it can be embedded in another message.
    static func htmlBodyContent(_ html: String) -> String {
        guard let open = html.range(of: "<body", options: .caseInsensitive),
              let openEnd = html[open.upperBound...].firstIndex(of: ">")
        else { return html }
        let start = html.index(after: openEnd)
        let end = html.range(of: "</body>", options: [.caseInsensitive, .backwards])?.lowerBound ?? html.endIndex
        return start <= end ? String(html[start..<end]) : html
    }

    var replyToMessage: ToolDefinition {
        ToolDefinition(
            tool: Self.tool(
                "reply_to_message", "Reply",
                """
                Reply (or reply all) to a message. Mail keeps the threading headers; the body is plain text with \
                the original quoted below it. Saved as a draft unless mode says otherwise.
                """,
                Schema.object(
                    [
                        "id": Schema.integer("Message id to reply to"),
                        "body": Schema.string("Your reply (plain text)"),
                        "html": Schema.string("Your reply as HTML instead of plain text; the original is quoted below it with its formatting"),
                        "reply_all": Schema.boolean("Reply to all recipients (default false)"),
                        "cc": Schema.strings("Additional Cc addresses"),
                        "bcc": Schema.strings("Bcc addresses"),
                        "attachments": Schema.strings("Absolute paths of files to attach"),
                        "quote_original": Schema.boolean("Quote the original message below the reply (default true)"),
                        "mode": Self.modeSchema,
                        "send_at": Self.sendAtSchema,
                    ], required: ["id"]), kind: .compose, openWorld: true),
            kind: .compose
        ) { [automation] arguments in
            let store = try self.store
            let id = try arguments.id("id")
            let replyHTML = try arguments.string("html")
            let body = try arguments.string("body") ?? replyHTML.map { HTMLText.plainText(fromHTML: $0) } ?? ""
            guard !body.isEmpty || replyHTML != nil else { throw ToolError("body or html is required") }
            let replyAll = try arguments.bool("reply_all") ?? false
            let cc = try arguments.strings("cc")
            let bcc = try arguments.strings("bcc")
            try Self.validateAddresses(cc, field: "cc")
            try Self.validateAddresses(bcc, field: "bcc")
            let mode = try Self.mode(arguments)
            let attachments = try self.validatedAttachments(arguments)
            let original = try store.detail(id: id)
            guard let mailbox = try store.mailbox(id: original.summary.mailboxID) else { throw ToolError("Mailbox of message \(id) not found") }
            try Self.refuseDrafts(mailbox, id: id)
            let quote = try arguments.bool("quote_original") ?? true
            let fullBody = quote ? Self.quotedReply(body: body, original: original) : body
            let fullHTML = replyHTML.map { quote ? Self.quotedReplyHTML(html: $0, original: original) : $0 }
            let subject = original.summary.subject.lowercased().hasPrefix("re:") ? original.summary.subject : "Re: " + original.summary.subject
            if let sendAt = try self.scheduleDate(arguments, key: "send_at") {
                guard let header = original.summary.messageIDHeader else {
                    throw ToolError("Message \(id) has no Message-ID, so it cannot be found again later; reply now instead.")
                }
                let recipients = try self.replyRecipients(original, replyAll: replyAll)
                return try await self.scheduleSend(
                    tool: "reply_to_message", sendAt: sendAt, from: nil, to: recipients, cc: cc, bcc: bcc, subject: subject, body: fullBody,
                    html: fullHTML, attachments: attachments, reply: .init(messageID: header, replyAll: replyAll),
                    originalLink: original.summary.mailLink)
            }
            if mode == .send {
                let recipients = try self.replyRecipients(original, replyAll: replyAll)
                try await self.authorizeSend(
                    tool: "reply_to_message", from: nil, to: recipients,
                    cc: cc, bcc: bcc, subject: subject, body: body, attachments: attachments,
                    originalLink: original.summary.mailLink)
            }
            if let imported = try await self.replyViaImport(
                original, replyAll: replyAll, cc: cc, bcc: bcc, subject: subject, body: fullBody, html: fullHTML,
                attachments: attachments, mode: mode)
            {
                return ToolReply(
                    json: .obj(
                        self.draftResult(mode, draftID: imported.draftID) + [("in_reply_to", .int(id)), ("subject", .string(subject))]
                            + Self.importNotes(imported)),
                    summary: "reply \(mode.rawValue) (import): \(Render.truncate(subject, 60))", messageID: imported.draftID ?? id)
            }
            let started = (try? self.store.maxMessageRowID()) ?? .max
            let handle = try await automation.reply(
                to: id, in: MailboxTarget(mailbox), body: fullBody, html: fullHTML, replyAll: replyAll, cc: cc, bcc: bcc,
                attachments: attachments, mode: mode)
            let draftID = mode == .draft ? await self.settleDraft(handle, subject: subject, after: started) : nil
            return ToolReply(
                json: .obj(
                    self.draftResult(mode, draftID: draftID) + [("in_reply_to", .int(id)), ("subject", .string(subject))]
                        + [("note", self.replyQuoteNote(mode).map(JSON.string))]),
                summary: "reply \(mode.rawValue): \(Render.truncate(subject, 60))", messageID: draftID ?? id)
        }
    }

    /// Text of a forwarded message: the note, a header block and the original body.
    static func forwardedBody(note: String, original: MessageDetail) -> String {
        let s = original.summary
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .short
        var lines = [note.isEmpty ? "" : note + "\n", "---------- Forwarded message ----------", "From: \(s.sender.formatted)"]
        lines.append("Date: \(formatter.string(from: s.dateReceived))")
        lines.append("Subject: \(s.subject)")
        if !original.to.isEmpty { lines.append("To: \(original.to.map(\.formatted).joined(separator: ", "))") }
        if !original.cc.isEmpty { lines.append("Cc: \(original.cc.map(\.formatted).joined(separator: ", "))") }
        lines.append("")
        lines.append(original.textBody ?? s.preview ?? "")
        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
    }

    /// HTML forward: the note, a header block and the original (its own HTML when it has one).
    static func forwardedHTML(note: String, original: MessageDetail) -> String {
        let s = original.summary
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .short
        var header = ["From: \(s.sender.formatted)", "Date: \(formatter.string(from: s.dateReceived))", "Subject: \(s.subject)"]
        if !original.to.isEmpty { header.append("To: \(original.to.map(\.formatted).joined(separator: ", "))") }
        if !original.cc.isEmpty { header.append("Cc: \(original.cc.map(\.formatted).joined(separator: ", "))") }
        let content = original.htmlBody.map(htmlBodyContent) ?? RichText.escape(original.textBody ?? s.preview ?? "")
        return "\(note)<br><br><div>---------- Forwarded message ----------<br>"
            + header.map(RichText.escape).joined(separator: "<br>") + "</div><br>\(content)"
    }

    /// Writes the original's attachments to a private cache folder so Mail can attach them.
    func extractAttachments(of id: Int64, _ attachments: [AttachmentInfo]) throws -> [String] {
        guard !attachments.isEmpty else { return [] }
        let cache = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/apple-mail-mcp/forward")
        // Mail copies attachments when it saves or sends; folders from earlier forwards can go.
        if let old = try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for folder in old where ((try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date())
                < Date().addingTimeInterval(-86_400)
            {
                try? FileManager.default.removeItem(at: folder)
            }
        }
        let folder = cache.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var paths: [String] = []
        for attachment in attachments {
            let (info, data) = try store.attachmentData(messageID: id, attachment: attachment.partID)
            var name = Self.safeFilename(info.filename, fallback: "attachment-\(info.partID)")
            if paths.contains(where: { ($0 as NSString).lastPathComponent == name }) { name = "\(info.partID)-\(name)" }
            let url = folder.appending(path: name)
            try data.write(to: url)
            paths.append(url.path)
        }
        return paths
    }

    var forwardMessage: ToolDefinition {
        ToolDefinition(
            tool: Self.tool(
                "forward_message", "Forward",
                """
                Forward a message with its attachments and an optional note above it. The original is included \
                as text below a "Forwarded message" header. Saved as a draft unless mode says otherwise.
                """,
                Schema.object(
                    [
                        "id": Schema.integer("Message id to forward"),
                        "to": Schema.strings("Recipient addresses"),
                        "cc": Schema.strings("Cc addresses"),
                        "bcc": Schema.strings("Bcc addresses"),
                        "body": Schema.string("Note to put above the forwarded message"),
                        "html": Schema.string("The note as HTML; the original keeps its formatting below it"),
                        "include_attachments": Schema.boolean("Attach the original's attachments (default true)"),
                        "mode": Self.modeSchema,
                    ], required: ["id", "to"]), kind: .compose, openWorld: true),
            kind: .compose
        ) { [automation] arguments in
            let store = try self.store
            let id = try arguments.id("id")
            let to = try arguments.strings("to")
            let cc = try arguments.strings("cc")
            let bcc = try arguments.strings("bcc")
            guard !to.isEmpty else { throw ToolError("to is required") }
            try Self.validateAddresses(to, field: "to")
            try Self.validateAddresses(cc, field: "cc")
            try Self.validateAddresses(bcc, field: "bcc")
            let note = try arguments.string("body") ?? ""
            let mode = try Self.mode(arguments)
            let original = try store.detail(id: id)
            guard let mailbox = try store.mailbox(id: original.summary.mailboxID) else { throw ToolError("Mailbox of message \(id) not found") }
            try Self.refuseDrafts(mailbox, id: id)
            guard original.bodyAvailable else { throw MailStoreError.bodyNotDownloaded(id) }
            let subject = original.summary.subject.lowercased().hasPrefix("fwd:") ? original.summary.subject : "Fwd: " + original.summary.subject
            let includeAttachments = try arguments.bool("include_attachments") ?? true
            let downloaded = original.attachments.filter(\.isDownloaded)
            let files = includeAttachments ? try self.extractAttachments(of: id, downloaded) : []
            let body = Self.forwardedBody(note: note, original: original)
            let noteHTML = try arguments.string("html")
            let html = noteHTML.map { Self.forwardedHTML(note: $0, original: original) }
            if mode == .send {
                try await self.authorizeSend(
                    tool: "forward_message", from: nil, to: to, cc: cc, bcc: bcc, subject: subject, body: body, attachments: files,
                    originalLink: original.summary.mailLink)
            }
            let started = (try? self.store.maxMessageRowID()) ?? .max
            let handle = try await automation.compose(
                OutgoingMessage(to: to, cc: cc, bcc: bcc, subject: subject, body: body, html: html, attachments: files), mode: mode)
            let draftID = mode == .draft ? await self.settleDraft(handle, subject: subject, after: started) : nil
            let skipped = includeAttachments ? original.attachments.count - downloaded.count : 0
            return ToolReply(
                json: .obj(self.draftResult(mode, draftID: draftID) + [
                    ("forwarded", .int(id)), ("to", .array(to.map { .string($0) })),
                    ("attachments", files.isEmpty ? nil : .int(Int64(files.count))),
                    ("attachments_not_downloaded", skipped > 0 ? .int(Int64(skipped)) : nil),
                ]),
                summary: "forward \(mode.rawValue): \(Render.truncate(subject, 60))", messageID: draftID ?? id)
        }
    }

    var openInMail: ToolDefinition {
        ToolDefinition(
            tool: Self.tool(
                "open_in_mail", "Show in Mail", "Open a message in Mail so the user can see it.",
                Schema.object(["id": Schema.integer("Message id")], required: ["id"]), kind: .compose, idempotent: true),
            kind: .compose
        ) { [automation] arguments in
            let store = try self.store
            let id = try arguments.id("id")
            let message = try store.message(id: id)
            #if os(macOS)
            // A message:// link needs no Apple Events or automation permission.
            if let link = message.mailLink, let url = URL(string: link) {
                let opened = await MainActor.run { NSWorkspace.shared.open(url) }
                if opened { return ToolReply(json: .obj([("opened", .int(id))]), summary: "opened \(id)", messageID: id) }
            }
            #endif
            guard let mailbox = try store.mailbox(id: message.mailboxID) else { throw ToolError("Mailbox of message \(id) not found") }
            try await automation.open(id, in: MailboxTarget(mailbox))
            return ToolReply(json: .obj([("opened", .int(id))]), summary: "opened \(id)")
        }
    }
}
