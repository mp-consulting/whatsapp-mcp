import Foundation
import WAProtocol
import WhatsAppStore

/// Turns what the connection reports into rows of the chat store.
struct Ingest {
    let chats: ChatStore
    let session: SessionStore
    /// The account's own address.
    var own: String
    /// The account's hidden id, when the phone gave one.
    var ownLID: JID?

    /// The address to file a person under: the phone number when it is known.
    func canonical(_ jid: JID) -> String {
        let plain = jid.nonAD
        if plain.isLID, let phone = try? session.phone(forLID: plain) { return phone.description }
        return plain.description
    }

    /// The addresses one person goes by: the number, and the hidden id when it is known.
    func addresses(_ address: String) -> [JID] {
        guard let jid = JID(address)?.nonAD else { return [] }
        if jid.isLID { return [jid] + ((try? session.phone(forLID: jid)).flatMap { $0 }.map { [$0] } ?? []) }
        var all = [jid]
        if let lid = (try? session.lid(forPhone: jid)).flatMap({ $0 }) { all.append(lid) }
        if address == own, let mine = ownLID, !all.contains(mine) { all.append(mine) }
        return all
    }

    static func record(chat: String, id: String, sender: String, fromMe: Bool, date: Date, content: MessageContent) -> MessageRecord? {
        let kind: String
        var text = content.text
        switch content.kind {
        case .text, .image, .video, .audio, .document, .sticker, .location: kind = content.kind.rawValue
        case .contact:
            kind = "contact"
            // The card's numbers go with the name, so the contact can be found and written to.
            let numbers = content.vcards.flatMap { MessageBuilder.phones(inVCard: $0) }
            text = ([content.text ?? ""] + numbers).filter { !$0.isEmpty }.joined(separator: "\n")
        case .poll:
            kind = "poll"
            text = ([content.text ?? ""] + content.pollOptions.map { "• " + $0 }).joined(separator: "\n")
        case .reaction, .edit, .revoke, .pollVote, .system, .unknown: return nil
        }
        var record = MessageRecord(chat: chat, id: id, sender: sender, isFromMe: fromMe, date: date, kind: kind, text: text)
        if let seconds = content.expiration, seconds > 0 { record.expiresAt = date.addingTimeInterval(TimeInterval(seconds)) }
        record.isViewOnce = content.isViewOnce
        record.quotedID = content.quotedID
        record.isForwarded = content.isForwarded
        record.latitude = content.latitude
        record.longitude = content.longitude
        if content.isViewOnce {
            // Meant to be seen once, on the phone: what it shows is not kept here.
            record.text = nil
            if let media = content.media { record.attachment = Attachment(kind: media.kind.rawValue, mimetype: media.mimetype, fileName: nil, size: nil, seconds: nil, isVoiceNote: media.isVoiceNote, localPath: nil) }
        } else if let media = content.media {
            record.attachment = Attachment(
                kind: media.kind.rawValue, mimetype: media.mimetype, fileName: media.fileName, size: media.fileLength, seconds: media.seconds,
                isVoiceNote: media.isVoiceNote, localPath: nil)
            record.mediaReference = try? JSONEncoder().encode(media)
        }
        return record
    }

    /// Applies one message's content: a new row, or a change to an older one.
    func apply(
        _ db: ChatStore.Writer, chat: String, id: String, sender: String, fromMe: Bool, date: Date, content: MessageContent, status: Message.Status?,
        live: Bool, starred: Bool = false
    ) throws {
        switch content.kind {
        case .reaction:
            if let target = content.targetID {
                try db.applyReaction(chat: chat, messageID: target, sender: sender, emoji: content.text ?? "", date: date)
            }
        case .edit:
            if let target = content.targetID { try db.applyEdit(chat: chat, id: target, text: content.text, from: sender) }
        case .revoke:
            if let target = content.targetID { try db.applyRevoke(chat: chat, id: target, from: sender) }
        case .pollVote:
            guard let target = content.targetID, let payload = content.voteCiphertext, let iv = content.voteIV,
                let poll = try db.pollSecret(chat: chat, id: target)
            else { return }
            // Each side may be named by number or by hidden id: the one that opens the vote is the right pair.
            let creators = addresses(poll.fromMe ? own : poll.creator)
            let voters = addresses(fromMe ? own : sender)
            for creator in creators {
                for voter in voters {
                    guard let picked = PollVote.open(payload, iv: iv, secret: poll.secret, pollID: target, creator: creator, voter: voter) else { continue }
                    let names = poll.options.filter { picked.contains(PollVote.optionHash($0)) }
                    try db.saveVote(chat: chat, pollID: target, voter: sender, options: names, date: date)
                    return
                }
            }
        case .system:
            // The chat's timer was changed (0: turned off).
            if live, let seconds = content.expiration { try db.setEphemeral(chat, seconds: seconds) }
        default:
            // What a live message carries is the chat's timer now: one without it means the timer is off.
            if live, content.kind != .unknown { try db.setEphemeral(chat, seconds: content.expiration ?? 0) }
            guard var record = Ingest.record(chat: chat, id: id, sender: sender, fromMe: fromMe, date: date, content: content) else { return }
            record.status = fromMe ? (status ?? .sent) : nil
            record.isStarred = starred
            try db.saveMessage(record, live: live)
            if content.kind == .poll {
                try db.savePoll(chat: chat, id: id, secret: content.messageSecret, selectable: content.pollSelectable, options: content.pollOptions)
            }
        }
    }

    func live(_ message: IncomingMessage) throws {
        let chat = message.chat.isGroup || message.chat.isBroadcast ? message.chat.description : canonical(message.chat)
        let sender = message.isFromMe ? own : canonical(message.sender)
        try chats.write { db in
            if !message.isFromMe, let name = message.pushName, !name.isEmpty { try db.upsertContact(sender, pushName: name) }
            if chat == JID.statusBroadcast.description {
                // A contact's status update: kept for a day, as on the phone, and never counted as unread.
                guard !message.isFromMe, message.timestamp > Date().addingTimeInterval(-Self.statusLife) else { return }
                var content = message.content
                content.expiration = Int(Self.statusLife)
                try apply(db, chat: chat, id: message.id, sender: sender, fromMe: false, date: message.timestamp, content: content, status: nil, live: false)
                return
            }
            try apply(
                db, chat: chat, id: message.id, sender: sender, fromMe: message.isFromMe, date: message.timestamp, content: message.content,
                status: .sent, live: !message.isOffline || !message.isFromMe)
        }
    }

    static let statusLife: TimeInterval = 24 * 3600

    /// A call that rang: who and when, nothing more.
    func call(_ call: IncomingCall) throws {
        let chat = canonical(call.from)
        try chats.write { try $0.saveCall(id: call.id, chat: chat, date: call.date, video: call.isVideo, group: call.group?.description) }
    }

    /// What the phone changed besides messages. Flags only touch chats that exist here.
    func synced(_ changes: [SyncedChange]) throws {
        var names: [SyncedContact] = []
        for change in changes { if case .contact(let contact) = change { names.append(contact) } }
        if !names.isEmpty { try contacts(names) }
        func address(_ jid: JID) -> String { jid.isGroup || jid.isBroadcast ? jid.description : canonical(jid) }
        // Read before the write opens: the store is not entered twice.
        let mine = Set((try? chats.groups(with: own)) ?? [])
        var files: [String] = []
        defer { Ingest.removeDownloads(files) }
        try chats.write { db in
            for change in changes {
                switch change {
                case .contact: break
                case .muted(let chat, let until):
                    // "Until turned back on" is kept as a date far away.
                    let date = until.map { $0 == .distantFuture ? Date(timeIntervalSince1970: 4_102_444_800) : $0 }
                    try db.setChatFlags(address(chat), mutedUntil: .some(date))
                case .pinned(let chat, let pinned): try db.setChatFlags(address(chat), pinned: pinned)
                case .archived(let chat, let archived): try db.setChatFlags(address(chat), archived: archived)
                case .read(let chat, let read, let at): try db.markRead(chat: address(chat), read, ifNothingAfter: at)
                case .cleared(let chat, let through, let keep): files += try db.clearChat(address(chat), through: through, keepStarred: keep)
                case .starred(let chat, let id, let starred): try db.setStarred(chat: address(chat), id: id, starred)
                case .messageDeleted(let chat, let id): files += try db.deleteMessage(chat: address(chat), id: id)
                case .deleted(let chat, let through): files += try delete(db, chat: address(chat), through: through, stillIn: mine.contains(address(chat)))
                }
            }
        }
    }

    /// A chat deleted on the phone or from here. A group this number is still in keeps its row: it is still a group of theirs.
    /// Returns the downloaded files of what went, for ``removeDownloads(_:)`` once the write is through.
    func delete(_ db: ChatStore.Writer, chat: String, through: Date, stillIn: Bool) throws -> [String] {
        try db.deleteChat(chat, through: through, forgetGroup: chat.hasSuffix("@g.us") && !stillIn)
    }

    /// Removes files this daemon downloaded. A file the user sent from elsewhere on the Mac is theirs and stays.
    static func removeDownloads(_ files: [String]) {
        let folder = StorePaths.mediaDirectory.standardizedFileURL.path + "/"
        for file in files where URL(fileURLWithPath: file).standardizedFileURL.path.hasPrefix(folder) {
            try? FileManager.default.removeItem(atPath: file)
            // Each download has its own folder: it goes when it is empty.
            let parent = URL(fileURLWithPath: file).deletingLastPathComponent().standardizedFileURL.path
            if parent + "/" != folder, (try? FileManager.default.contentsOfDirectory(atPath: parent))?.isEmpty == true { try? FileManager.default.removeItem(atPath: parent) }
        }
    }

    /// Names from the phone's address book. A contact with no name was removed there: its saved name goes.
    func contacts(_ contacts: [SyncedContact]) throws {
        for contact in contacts {
            // The phone says which number a hidden id belongs to: remember it, so both file under the number.
            guard let other = contact.otherJID, contact.jid.isLID != other.isLID else { continue }
            let lid = contact.jid.isLID ? contact.jid : other
            let phone = contact.jid.isLID ? other : contact.jid
            if (try? session.phone(forLID: lid)) ?? nil == nil { try session.saveLIDMapping(lid: lid, phone: phone) }
        }
        try chats.write { db in
            for contact in contacts {
                let jid = canonical(contact.jid)
                if contact.jid.isLID, jid != contact.jid.description { try db.mergeAddress(contact.jid.description, into: jid) }
                let name = [contact.fullName, contact.firstName].compactMap { $0?.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
                try db.setSavedName(jid, name)
            }
        }
    }

    func receipt(_ receipt: Receipt) throws {
        let chat = receipt.chat.isGroup ? receipt.chat.description : canonical(receipt.chat)
        try chats.write { db in
            switch receipt.kind {
            case .delivered: try db.raiseStatus(chat: chat, ids: receipt.ids, to: .delivered)
            // In a group every member reports: the first one is enough to call it read.
            case .read: try db.raiseStatus(chat: chat, ids: receipt.ids, to: .read)
            case .played: try db.raiseStatus(chat: chat, ids: receipt.ids, to: .played)
            case .readSelf: try db.markRead(chat: chat)
            case .other: break
            }
        }
    }

    /// One chunk of the history the phone shares. Returns how many messages were new.
    @discardableResult
    func history(_ history: ProtoMessage) throws -> Int {
        var added = 0
        try chats.write { db in
            for name in history.messages(7) {
                guard let jid = name.string(1).flatMap({ JID($0) }), let pushName = name.string(2), !pushName.isEmpty, pushName != "-" else { continue }
                try db.upsertContact(canonical(jid), pushName: pushName)
            }
            for conversation in history.messages(2) {
                guard let jid = conversation.string(1).flatMap({ JID($0) }), !jid.isNewsletter, jid != .statusBroadcast else { continue }
                let chat = jid.isGroup || jid.isBroadcast ? jid.description : canonical(jid)
                let name = conversation.string(13) ?? conversation.string(38)
                let stamp = [conversation.int(5), conversation.int(12)].compactMap { $0 }.max()
                let muted = conversation.int(25).map { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }
                try db.upsertChat(
                    chat, name: jid.isGroup ? nil : name, lastMessageAt: stamp.flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil },
                    unread: conversation.int(6).map { max(0, $0) }, archived: conversation.bool(16), pinned: conversation.int(24).map { $0 > 0 },
                    mutedUntil: muted)
                if jid.isGroup {
                    if let name, !name.isEmpty {
                        try db.saveGroup(chat, subject: name, topic: nil, owner: nil, created: nil, isAnnouncement: false, members: nil)
                    }
                } else if jid.isUser, let name, !name.isEmpty, !name.hasPrefix("+"), name.contains(where: \.isLetter) {
                    // The name the phone's address book has for them.
                    try db.upsertContact(chat, savedName: name)
                } else if jid.isUser {
                    try db.upsertContact(chat)
                }
                for wrapper in conversation.messages(2) {
                    guard let info = wrapper.message(1), let key = info.message(1), let id = key.string(3), let body = info.message(2) else { continue }
                    let fromMe = key.bool(2) ?? false
                    let participant = (key.string(4) ?? info.string(5)).flatMap { JID($0) }
                    let sender = fromMe ? own : (jid.isGroup || jid.isBroadcast ? participant.map(canonical) ?? chat : chat)
                    let date = Date(timeIntervalSince1970: TimeInterval(info.int(3) ?? 0))
                    let status = info.int(4).flatMap { Message.Status(rawValue: $0) }
                    if !fromMe, let pushName = info.string(19), !pushName.isEmpty { try db.upsertContact(sender, pushName: pushName) }
                    let content = MessageContent(body)
                    guard let record = Ingest.record(chat: chat, id: id, sender: sender, fromMe: fromMe, date: date, content: content) else { continue }
                    var saved = record
                    saved.status = fromMe ? status : nil
                    saved.isStarred = info.bool(17) ?? false
                    if try db.saveMessage(saved, live: false) { added += 1 }
                    for reaction in info.messages(41) {
                        guard let reactionKey = reaction.message(1) else { continue }
                        let reactor =
                            reactionKey.bool(2) == true
                            ? own : (reactionKey.string(4).flatMap { JID($0) }.map(canonical) ?? (jid.isGroup ? nil : chat))
                        guard let reactor, let emoji = reaction.string(2) else { continue }
                        let when = reaction.int(4).map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) } ?? date
                        try db.applyReaction(chat: chat, messageID: id, sender: reactor, emoji: emoji, date: when)
                    }
                }
            }
        }
        return added
    }

    func group(_ info: GroupInfo) throws {
        try chats.write { db in
            try db.saveGroup(
                info.jid.description, subject: info.name, topic: info.topic, owner: info.owner.map(canonical), created: info.created,
                isAnnouncement: info.isAnnounce,
                members: info.participants.map { (jid: $0.phone?.nonAD.description ?? canonical($0.jid), isAdmin: $0.isAdmin) })
            try db.setGroupLink(
                info.jid.description, community: info.community?.description, isCommunity: info.isCommunity, isAnnouncements: info.isCommunityAnnouncements)
        }
    }
}
