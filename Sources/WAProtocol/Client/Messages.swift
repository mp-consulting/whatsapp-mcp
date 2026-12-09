import Foundation

/// A message that arrived, decrypted.
public struct IncomingMessage: Sendable {
    public var id: String
    /// The conversation: a group, or the other person (by phone number when it is known).
    public var chat: JID
    /// Who wrote it (by phone number when it is known), without the device.
    public var sender: JID
    public var isFromMe: Bool
    public var timestamp: Date
    /// The name the sender gave themselves.
    public var pushName: String?
    public var content: MessageContent
    /// The message's protobuf, as sent.
    public var raw: Data
    /// Delivered while this device was offline.
    public var isOffline = false
}

/// News about messages this account sent (delivered, read, played), or read on another of its devices.
public struct Receipt: Sendable {
    public enum Kind: String, Sendable {
        case delivered, read, readSelf, played, other
    }

    public var kind: Kind
    public var chat: JID
    public var sender: JID
    public var ids: [String]
    public var timestamp: Date
}

/// Where a `<message>` comes from, read from its attributes.
struct MessageSource {
    var id: String
    var chat: JID
    /// With the device: the address the Signal session is under.
    var sender: JID
    var senderAlt: JID?
    var isFromMe: Bool
    var isGroup: Bool
    var timestamp: Date
    var pushName: String?
    var category: String?
}

extension WAClient {
    func isOwn(_ jid: JID) -> Bool {
        (device.id.map { $0.user == jid.user && jid.server == JID.userServer } ?? false)
            || (device.lid.map { $0.user == jid.user && jid.server == JID.lidServer } ?? false)
    }

    /// The phone-number address behind a hidden id, when it is known.
    public func canonical(_ jid: JID) -> JID {
        let plain = jid.nonAD
        guard plain.isLID, let phone = try? store.phone(forLID: plain) else { return plain }
        return phone
    }

    func source(of node: Node) -> MessageSource? {
        guard let id = node.string("id"), let from = node.jid("from") else { return nil }
        var source = MessageSource(
            id: id, chat: from.nonAD, sender: from, isFromMe: false, isGroup: false, timestamp: node.date("t") ?? Date(),
            pushName: node.string("notify"), category: node.string("category"))
        if from.isGroup || from.isBroadcast {
            guard let participant = node.jid("participant") else { return nil }
            source.isGroup = from.isGroup
            source.sender = participant
            source.isFromMe = isOwn(participant)
            source.senderAlt = participant.isLID ? node.jid("participant_pn") : node.jid("participant_lid")
        } else if from.isNewsletter || from.isBot {
            return nil
        } else if isOwn(from) {
            source.isFromMe = true
            if let recipient = node.jid("recipient") { source.chat = recipient.nonAD }
            let alt = source.chat.isLID ? node.jid("peer_recipient_pn") : node.jid("peer_recipient_lid")
            remember(source.chat, alt)
        } else {
            source.senderAlt = from.isLID ? node.jid("sender_pn") : node.jid("sender_lid")
        }
        remember(source.sender, source.senderAlt)
        if !source.isGroup, source.chat.isUser { chatAddress[canonical(source.chat)] = source.chat }
        return source
    }

    /// Records that a hidden id and a phone number are the same person.
    func remember(_ one: JID?, _ other: JID?) {
        guard let one, let other, !one.isEmpty, !other.isEmpty else { return }
        if one.isLID, other.server == JID.userServer {
            try? store.saveLIDMapping(lid: one.nonAD, phone: other.nonAD)
        } else if other.isLID, one.server == JID.userServer {
            try? store.saveLIDMapping(lid: other.nonAD, phone: one.nonAD)
        }
    }

    /// The Signal address of a device: under its hidden id when that is known, moving an older session there.
    func signalAddress(_ jid: JID) -> String {
        guard jid.server == JID.userServer, let lid = try? store.lid(forPhone: jid.nonAD) else { return jid.signalAddress }
        var target = lid
        target.device = jid.device
        let old = jid.signalAddress
        let new = target.signalAddress
        if let record = try? store.session(address: old) {
            if (try? store.session(address: new)) == nil { try? store.saveSession(address: new, record: record) }
            try? store.deleteSession(address: old)
        }
        return new
    }

    static func pad(_ message: Data) -> Data {
        let count = UInt8.random(in: 1...15)
        return message + Data(repeating: count, count: Int(count))
    }

    static func unpad(_ data: Data) throws -> Data {
        guard let last = data.last, last > 0, Int(last) <= data.count else { throw WAError("message padding is wrong") }
        return data.dropLast(Int(last))
    }

    // MARK: Messages

    func handleMessage(_ node: Node) async {
        guard let source = source(of: node) else {
            await acknowledge(node)
            return
        }
        let parts = node.children(tagged: "enc")
        guard !parts.isEmpty else {
            // Nothing this device can read (a message for another kind of client, or one the phone has yet to resend).
            await acknowledge(node)
            return
        }
        var decrypted = 0
        var failure: Error?
        for part in parts {
            guard let bytes = part.bytes, let type = part.string("type") else { continue }
            do {
                let cipher = SessionCipher(store: store, device: device)
                let address = signalAddress(source.sender)
                var plaintext: Data
                switch type {
                case "pkmsg": plaintext = try cipher.decrypt(preKeyMessage: bytes, from: address)
                case "msg": plaintext = try cipher.decrypt(message: bytes, from: address)
                case "skmsg":
                    plaintext = try GroupCipher(store: store).decrypt(bytes, group: node.string("from") ?? source.chat.description, sender: address)
                default: continue
                }
                if part.string("v") != "3" { plaintext = try Self.unpad(plaintext) }
                try await process(try ProtoMessage(plaintext), raw: plaintext, source: source, offline: node.string("offline") != nil)
                decrypted += 1
            } catch {
                failure = error
            }
        }
        await acknowledge(node)
        if let failure, decrypted == 0 {
            log("could not decrypt message \(source.id) (\(parts.compactMap { $0.string("type") }.joined(separator: ","))): \(failure)")
            await sendRetryReceipt(node, source: source)
            return
        }
        retryCounts[source.id] = nil
        var attrs = Self.receiptAttrs(id: source.id, node)
        if source.category == "peer" {
            attrs["type"] = "peer_msg"
        } else if source.isFromMe {
            attrs["type"] = "sender"
        } else {
            attrs["type"] = "inactive"
        }
        try? await send(Node("receipt", attrs))
    }

    static func receiptAttrs(id: String, _ node: Node) -> [String: Node.Attr] {
        var attrs: [String: Node.Attr] = ["id": .string(id)]
        attrs["to"] = node.attrs["from"]
        attrs["participant"] = node.attrs["participant"]
        attrs["recipient"] = node.attrs["recipient"]
        return attrs
    }

    func acknowledge(_ node: Node) async {
        guard let id = node.attrs["id"], let from = node.attrs["from"] else { return }
        var attrs: [String: Node.Attr] = ["class": .string(node.tag), "id": id, "to": from]
        attrs["participant"] = node.attrs["participant"]
        attrs["recipient"] = node.attrs["recipient"]
        if node.tag != "message" { attrs["type"] = node.attrs["type"] }
        try? await send(Node("ack", attrs))
    }

    private func process(_ message: ProtoMessage, raw: Data, source: MessageSource, offline: Bool) async throws {
        if let distribution = message.message(2), let key = distribution.bytes(2), source.isGroup || source.chat.isBroadcast {
            try GroupCipher(store: store).process(distributionMessage: key, group: source.chat.description, sender: signalAddress(source.sender))
        }
        var chat = source.chat
        var inner = message
        var innerRaw = raw
        if let sent = message.message(31), let wrapped = sent.bytes(2) {
            guard source.isFromMe else { return }
            inner = try ProtoMessage(wrapped)
            innerRaw = wrapped
            if let destination = sent.string(1).flatMap({ JID($0) }), !source.isGroup { chat = destination.nonAD }
        }
        if let control = inner.message(12), source.isFromMe {
            if let notification = control.message(6) {
                Task { await self.handleHistorySync(notification, messageID: source.id) }
                return
            }
            if let share = control.message(7) {
                for key in share.messages(1) {
                    guard let id = key.message(1)?.bytes(1), let data = key.message(2)?.bytes(1) else { continue }
                    // The key's own timestamp (3) is in milliseconds.
                    let made = key.message(2)?.int(3).flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0) / 1000) : nil }
                    try store.saveAppStateKey(id: id, key: data, date: made)
                }
                // With its keys, the address book can be read (for the first time, or after asking for a key).
                Task { await self.syncAppState() }
                return
            }
            if control.has(8) || control.has(9) || control.has(16) || control.has(17) || control.has(23) { return }
        }
        let content = MessageContent(inner)
        if content.kind == .unknown, message.has(2) { return }  // only a sender key
        emit(
            .message(
                IncomingMessage(
                    id: source.id, chat: source.isGroup ? chat : canonical(chat), sender: source.isFromMe ? (device.id?.nonAD ?? source.sender.nonAD) : canonical(source.sender),
                    isFromMe: source.isFromMe, timestamp: source.timestamp, pushName: source.isFromMe ? nil : source.pushName, content: content,
                    raw: innerRaw, isOffline: offline)))
    }

    // MARK: Retry receipts

    /// Asks the sender to encrypt a message again, with fresh keys from the second try on.
    func sendRetryReceipt(_ node: Node, source: MessageSource) async {
        let count = (retryCounts[source.id] ?? 0) + 1
        guard count <= 5 else { return }
        retryCounts[source.id] = count
        if retryCounts.count > 500 { retryCounts = [source.id: count] }
        var attrs = Self.receiptAttrs(id: source.id, node)
        attrs["type"] = "retry"
        var retry: [String: Node.Attr] = ["count": .int(count), "id": .string(source.id), "v": "1"]
        retry["t"] = node.attrs["t"]
        var content = [Node("retry", retry), Node("registration", [:], Data.bigEndian(device.registrationID))]
        if count > 1, let key = try? generatePreKeys(1).first, let publicKey = try? KeyPair(privateKey: key.privateKey).publicKey {
            try? store.markPreKeysUploaded(upTo: key.id)
            var keys = [
                Node("type", [:], Data([Curve.keyType])), Node("identity", [:], device.identityKey.publicKey),
                Self.keyNode(id: key.id, publicKey: publicKey), Self.keyNode(device.signedPreKey),
            ]
            if let account = device.account { keys.append(Node("device-identity", [:], account)) }
            content.append(Node("keys", [:], keys))
        }
        try? await send(Node("receipt", attrs, content))
    }

    // MARK: Receipts

    func handleReceipt(_ node: Node) async {
        defer { Task { await self.acknowledge(node) } }
        guard let id = node.string("id"), let from = node.jid("from") else { return }
        let type = node.string("type") ?? ""
        if type == "retry" {
            do { try await handleRetry(node, id: id, from: from) } catch { log("answering a retry for \(id) failed: \(error)") }
            return
        }
        let kind: Receipt.Kind
        switch type {
        case "", "delivery": kind = .delivered
        case "read": kind = .read
        case "read-self": kind = .readSelf
        case "played", "played-self": kind = .played
        default: kind = .other
        }
        guard kind != .other else { return }
        var ids = [id]
        ids += (node.child("list")?.children(tagged: "item") ?? []).compactMap { $0.string("id") }
        let own = isOwn(from)
        let chat: JID = own ? (node.jid("recipient")?.nonAD ?? from.nonAD) : from.nonAD
        let sender = from.isGroup || from.isBroadcast ? (node.jid("participant") ?? from) : from
        emit(
            .receipt(
                Receipt(
                    kind: own && kind == .read ? .readSelf : kind, chat: chat.isGroup ? chat : canonical(chat), sender: canonical(sender), ids: ids,
                    timestamp: node.date("t") ?? Date())))
    }

    /// Tells the senders their messages were read (blue ticks, if the account shows them).
    public func markRead(chat: JID, ids: [String], sender: JID? = nil) async throws {
        guard let first = ids.first else { return }
        var to = chat.nonAD
        if to.server == JID.userServer { to = chatAddress[to] ?? (try? store.lid(forPhone: to)) ?? to }
        var attrs: [String: Node.Attr] = [
            "id": .string(first), "type": "read", "to": .jid(to), "t": .int(Int(Date().timeIntervalSince1970)),
        ]
        if chat.isGroup || chat.isBroadcast, let sender {
            var participant = sender.nonAD
            if participant.server == JID.userServer, groupCache[chat.nonAD]?.addressingMode == "lid", let lid = try? store.lid(forPhone: participant) {
                participant = lid
            }
            attrs["participant"] = .jid(participant)
        }
        let rest = ids.dropFirst().map { Node("item", ["id": .string($0)]) }
        try await send(Node("receipt", attrs, rest.isEmpty ? .none : .nodes([Node("list", [:], Array(rest))])))
    }

    // MARK: Notifications

    func handleNotification(_ node: Node) async {
        defer { Task { await self.acknowledge(node) } }
        let from = node.jid("from")
        switch node.string("type") ?? "" {
        case "encrypt":
            if from == .server, let count = node.child("count")?.int("value"), count < WAClient.minPreKeys {
                Task { try? await self.uploadPreKeys(count: WAClient.wantedPreKeys) }
            } else if let from, node.child("identity") != nil {
                // The contact installed WhatsApp again: the sessions with their devices are gone.
                forgetSessions(with: from)
            }
        case "devices":
            for child in node.children {
                if let jid = child.jid("jid") ?? from { deviceCache[jid.nonAD] = nil }
                if let lid = child.jid("lid") { deviceCache[lid.nonAD] = nil }
            }
            senderKeyRecipients = [:]
        case "w:gp2":
            if let from {
                groupCache[from.nonAD] = nil
                senderKeyRecipients[from.nonAD] = nil
                // Someone left or was taken out: they hold the key this account's messages there were sent with.
                if node.child("remove") != nil || node.child("leave") != nil { forgetOwnSenderKey(from.nonAD) }
            }
            emit(.contactsChanged)
        case "privacy_token":
            guard let from else { break }
            for token in node.child("tokens")?.children(tagged: "token") ?? [] where token.string("type") == "trusted_contact" {
                guard let bytes = token.bytes else { continue }
                let user = (from.isLID ? from.nonAD : (try? store.lid(forPhone: from.nonAD)) ?? from.nonAD)
                try? store.savePrivacyToken(user: user, token: bytes, date: token.date("t") ?? Date())
            }
        case "server_sync":
            // The phone changed a collection (a contact was added or renamed).
            let names = node.children(tagged: "collection").compactMap { $0.string("name") }
            Task { await self.syncAppState(names) }
        case "account_sync":
            if node.child("devices") != nil, let own = device.id { deviceCache[own.nonAD] = nil }
            if let lid = device.lid { deviceCache[lid.nonAD] = nil }
        default: break
        }
    }

    func forgetSessions(with user: JID) {
        deviceCache[user.nonAD] = nil
        for device in 0..<100 {
            var jid = user.nonAD
            jid.device = UInt16(device)
            try? store.deleteSession(address: jid.signalAddress)
        }
    }
}
