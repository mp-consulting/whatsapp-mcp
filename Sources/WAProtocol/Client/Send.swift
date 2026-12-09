import Foundation

public struct SentMessage: Sendable {
    public var id: String
    public var chat: JID
    public var timestamp: Date
}

extension WAClient {
    public var ownJID: JID? { device.id?.nonAD }

    /// A new message id, in the form WhatsApp Web makes them.
    public func newMessageID() -> String {
        var seed = Data()
        let now = UInt64(Date().timeIntervalSince1970)
        seed.append(contentsOf: (0..<8).reversed().map { UInt8(truncatingIfNeeded: now >> (UInt64($0) * 8)) })
        if let own = device.id { seed.append(Data("\(own.user)@c.us".utf8)) }
        seed.append(Random.bytes(16))
        return "3EB0" + Hash.sha256(seed).prefix(9).hex.uppercased()
    }

    /// Sends a message protobuf to a person or a group, and returns once the server has it.
    @discardableResult
    public func send(message: Data, to chat: JID, id: String? = nil) async throws -> SentMessage {
        guard isConnected, let ownID = device.id else { throw WAError("not connected to WhatsApp") }
        let id = id ?? newMessageID()
        let parsed = try ProtoMessage(message)
        var attrs: [String: Node.Attr] = ["id": .string(id), "type": .string(MessageContent.stanzaType(parsed))]
        if let edit = MessageContent.editAttribute(parsed) { attrs["edit"] = .string(edit) }
        let mediaType = MessageContent.mediaType(parsed)
        // A reaction, an edit or a deletion that cannot be decrypted must not show as a "waiting for this message" bubble.
        let hideFailure = attrs["edit"] != nil || attrs["type"] == "reaction" || MessageContent.unwrap(parsed).message.has(50)
        var content: [Node] = []
        var allDevices: [JID] = []
        var includeIdentity = false
        let target = chat.nonAD

        if target.isGroup {
            let group = try await groupInfo(target)
            let byLID = group.addressingMode == "lid"
            guard let own = byLID ? device.lid : ownID else { throw WAError("this device has no hidden id yet; reconnect and try again") }
            let sender = own.signalAddress
            let cipher = GroupCipher(store: store)
            let distribution = try cipher.distributionMessage(group: target.description, sender: sender)
            let encrypted = try cipher.encrypt(Self.pad(message), group: target.description, sender: sender)
            allDevices = try await devices(of: group.participants.map(\.jid))
            let known = senderKeyRecipients[target] ?? []
            let recipients = allDevices.filter { !isThisDevice($0) && !known.contains($0) }
            let keyMessage = ProtoWriter { writer in
                writer.message(2) {
                    $0.string(1, target.description)
                    $0.bytes(2, distribution)
                }
            }.data
            let (nodes, usedPreKey) = try await encrypt(for: recipients, hideFailure: hideFailure) { _ in keyMessage }
            includeIdentity = usedPreKey
            if !nodes.isEmpty { content.append(Node("participants", [:], nodes)) }
            var enc: [String: Node.Attr] = ["v": "2", "type": "skmsg"]
            if let mediaType { enc["mediatype"] = .string(mediaType) }
            if hideFailure { enc["decrypt-fail"] = "hide" }
            content.append(Node("enc", enc, encrypted))
            senderKeyRecipients[target] = known.union(recipients)
            attrs["to"] = .jid(target)
            attrs["addressing_mode"] = byLID ? "lid" : "pn"
            attrs["phash"] = .string(Self.participantHash(allDevices))
        } else if target.isUser {
            var to = target
            if to.server == JID.userServer, let lid = try await lid(for: to) {
                attrs["peer_recipient_pn"] = .jid(to)
                to = lid
            }
            guard let own = (to.isLID ? device.lid : ownID)?.nonAD else { throw WAError("this device has no hidden id yet; reconnect and try again") }
            allDevices = try await devices(of: to == own ? [to] : [to, own])
            let forOwnDevices = ProtoWriter { writer in
                writer.message(31) {
                    $0.string(1, to.description)
                    $0.bytes(2, message)
                }
            }.data
            let (nodes, usedPreKey) = try await encrypt(for: allDevices.filter { !isThisDevice($0) }, mediaType: mediaType, hideFailure: hideFailure) { device in
                device.user == own.user && to != own ? forOwnDevices : message
            }
            guard !nodes.isEmpty else { throw WAError("\(target.user) has no device to send to. Is the number on WhatsApp?") }
            includeIdentity = usedPreKey
            content.append(Node("participants", [:], nodes))
            attrs["to"] = .jid(to)
            if let token = try? store.privacyToken(user: to), Date().timeIntervalSince(token.date) < 28 * 86400 {
                content.append(Node("tctoken", [:], token.token))
            }
        } else {
            throw WAError("cannot send to \(target)")
        }
        if includeIdentity, let account = device.account { content.append(Node("device-identity", [:], account)) }

        rememberSent(id: id, to: target, message: message)
        let ack = try await request(Node("message", attrs, content), id: id)
        if let error = ack.int("error"), error != 0 {
            if error == 421 || error == 475 { deviceCache = [:] }
            throw WAError("WhatsApp did not accept the message (error \(error))")
        }
        if let expected = ack.string("phash"), let ours = attrs["phash"]?.description, expected != ours {
            // The server knows other devices than we do: ask again before the next message.
            for device in allDevices { deviceCache[device.nonAD] = nil }
            groupCache[target] = nil
            senderKeyRecipients[target] = nil
        }
        return SentMessage(id: id, chat: canonical(target), timestamp: ack.date("t") ?? Date())
    }

    func isThisDevice(_ jid: JID) -> Bool {
        guard let own = device.id else { return false }
        return jid.device == own.device && isOwn(jid)
    }

    /// One `<to>` per device, starting sessions where there are none. `plaintext` is asked for each device.
    func encrypt(
        for devices: [JID], mediaType: String? = nil, hideFailure: Bool = false, plaintext: (JID) -> Data
    ) async throws -> (nodes: [Node], usedPreKey: Bool) {
        let cipher = SessionCipher(store: store, device: device)
        let missing = try devices.filter { try !cipher.hasSession(signalAddress($0)) }
        if !missing.isEmpty {
            let bundles = try await fetchBundles(missing)
            for (jid, bundle) in bundles {
                do { try cipher.process(bundle: bundle, address: signalAddress(jid)) } catch { log("keys of \(jid.server) device \(jid.device) rejected: \(error)") }
            }
        }
        var nodes: [Node] = []
        var usedPreKey = false
        for jid in devices {
            let address = signalAddress(jid)
            guard try cipher.hasSession(address) else { continue }
            let encrypted = try cipher.encrypt(Self.pad(plaintext(jid)), to: address)
            if encrypted.type == "pkmsg" { usedPreKey = true }
            var enc: [String: Node.Attr] = ["v": "2", "type": .string(encrypted.type)]
            if let mediaType { enc["mediatype"] = .string(mediaType) }
            if hideFailure { enc["decrypt-fail"] = "hide" }
            nodes.append(Node("to", ["jid": .jid(jid)], [Node("enc", enc, encrypted.data)]))
        }
        return (nodes, usedPreKey)
    }

    static func participantHash(_ devices: [JID]) -> String {
        let names = devices.map { "\($0.user).\($0.rawAgent):\($0.device)@\($0.server)" }.sorted()
        let hash = Hash.sha256(Data(names.joined().utf8)).prefix(6)
        return "2:" + hash.base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    private func rememberSent(id: String, to: JID, message: Data) {
        if recentSent[id] == nil { recentSentOrder.append(id) }
        recentSent[id] = (to, message)
        while recentSentOrder.count > 256 { recentSent[recentSentOrder.removeFirst()] = nil }
    }

    /// A device could not decrypt something this client sent: encrypt it again for that device alone.
    func handleRetry(_ node: Node, id: String, from: JID) async throws {
        guard let sent = recentSent[id], let retry = node.child("retry") else { return }
        let count = retry.int("count") ?? 1
        guard count < 6 else { return }
        let isGroup = from.isGroup || from.isBroadcast
        guard let requester = isGroup ? node.jid("participant") : from else { return }
        let cipher = SessionCipher(store: store, device: device)
        let address = signalAddress(requester)
        if let keys = node.child("keys"), let registration = node.child("registration"), let bundle = Self.bundle(in: Node("user", [:], [registration, keys])) {
            try cipher.process(bundle: bundle, address: address)
        } else if try count >= 2 || !cipher.hasSession(address) {
            try? store.deleteSession(address: address)
            guard let bundle = try await fetchBundles([requester])[requester] else { throw WAError("no keys for the device that asked") }
            try cipher.process(bundle: bundle, address: address)
        }
        var plaintext = sent.message
        if isGroup {
            guard let own = (requester.isLID ? device.lid : device.id) else { return }
            let distribution = try GroupCipher(store: store).distributionMessage(group: sent.to.description, sender: own.signalAddress)
            var writer = ProtoWriter()
            writer.raw(sent.message)
            writer.message(2) {
                $0.string(1, sent.to.description)
                $0.bytes(2, distribution)
            }
            plaintext = writer.data
        } else if isOwn(requester) {
            let destination = node.jid("recipient")?.nonAD ?? sent.to
            plaintext = ProtoWriter { writer in
                writer.message(31) {
                    $0.string(1, destination.description)
                    $0.bytes(2, sent.message)
                }
            }.data
        }
        let parsed = try ProtoMessage(sent.message)
        let encrypted = try cipher.encrypt(Self.pad(plaintext), to: address)
        var attrs: [String: Node.Attr] = ["id": .string(id), "type": .string(MessageContent.stanzaType(parsed))]
        attrs["to"] = node.attrs["from"]
        attrs["t"] = retry.attrs["t"] ?? node.attrs["t"]
        attrs["participant"] = node.attrs["participant"]
        attrs["recipient"] = node.attrs["recipient"]
        if !isGroup { attrs["device_fanout"] = "false" }
        if let edit = MessageContent.editAttribute(parsed) { attrs["edit"] = .string(edit) }
        var enc: [String: Node.Attr] = ["v": "2", "type": .string(encrypted.type), "count": .int(count)]
        if let mediaType = MessageContent.mediaType(parsed) { enc["mediatype"] = .string(mediaType) }
        if attrs["edit"] != nil || attrs["type"] == "reaction" || MessageContent.unwrap(parsed).message.has(50) { enc["decrypt-fail"] = "hide" }
        var content = [Node("enc", enc, encrypted.data)]
        if encrypted.type == "pkmsg", let account = device.account { content.append(Node("device-identity", [:], account)) }
        try await send(Node("message", attrs, content))
    }

    // MARK: Presence

    /// Shows this account as online (or not). While it is online, the phone stops notifying.
    public func setPresence(available: Bool) async throws {
        guard let name = device.pushName, !name.isEmpty else { return }
        try await send(Node("presence", ["type": available ? "available" : "unavailable", "name": .string(name)]))
    }

    /// Shows "typing…" in a chat, or stops showing it.
    public func setTyping(_ typing: Bool, in chat: JID) async throws {
        guard let own = device.id else { return }
        try await send(Node("chatstate", ["from": .jid(own), "to": .jid(chat.nonAD)], [Node(typing ? "composing" : "paused")]))
    }
}
