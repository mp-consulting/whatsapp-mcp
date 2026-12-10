import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WAProtocol
import WhatsAppStore

/// The one process that holds the WhatsApp connection: it files what arrives into the chat store and sends what
/// the MCP servers and the menu bar app ask for over its socket.
public actor LinkDaemon {
    public enum State: String, Sendable {
        /// No phone linked, and not trying.
        case unlinked
        /// Showing codes for the phone to scan.
        case pairing
        case connecting
        case connected
        /// WhatsApp will not talk to this device until something changes.
        case refused
    }

    let session: SessionStore
    let chats: ChatStore
    let client: WAClient
    let log: @Sendable (String) -> Void

    var state: State = .unlinked
    var detail: String?
    var qrCodes: [String] = []
    var qrIndex = 0
    var qrTask: Task<Void, Never>?
    var connectedSince: Date?
    var lastHistory: Date?
    var historyChunks = 0
    var own = ""
    private var lastPurge = Date.distantPast
    let started = Date()

    public init(log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        self.log = log
        session = try SessionStore(path: StorePaths.sessionDatabase.path)
        chats = try ChatStore(path: StorePaths.chatDatabase.path, readOnly: false)
        client = try WAClient(store: session, log: log)
        let chats = self.chats
        session.onNewMapping = { lid, phone in
            try? chats.write { try $0.mergeAddress(lid.description, into: phone.description) }
        }
    }

    var ingest: Ingest { Ingest(chats: chats, session: session, own: own, ownLID: (try? session.loadDevice())?.lid?.nonAD) }

    /// Runs until the process ends.
    public func run() async {
        own = chats.ownJID ?? ""
        if await client.isPaired {
            state = .connecting
            await client.start()
        }
        for await event in client.events { await handle(event) }
    }

    private func handle(_ event: WAEvent) async {
        switch event {
        case .qr(let codes):
            state = .pairing
            detail = nil
            qrCodes = codes
            qrIndex = 0
            qrTask?.cancel()
            qrTask = Task { [weak self] in
                // The first code is good for a minute, the others for twenty seconds each.
                for index in codes.indices {
                    try? await Task.sleep(nanoseconds: (index == 0 ? 60 : 20) * 1_000_000_000)
                    if Task.isCancelled { return }
                    await self?.advanceQR(to: index + 1)
                }
            }
        case .paired(let jid):
            qrTask?.cancel()
            qrCodes = []
            state = .connecting
            detail = nil
            log("paired as device \(jid.device)")
        case .pairingFailed(let reason):
            detail = reason
        case .connected:
            qrTask?.cancel()
            qrCodes = []
            state = .connected
            detail = nil
            connectedSince = Date()
            await didConnect()
        case .disconnected(let reason):
            if state == .connected {
                state = .connecting
                detail = reason
            }
        case .loggedOut(let reason):
            state = .unlinked
            detail = reason
            await client.stop()
        case .refused(let reason):
            state = .refused
            detail = reason
        case .message(let message):
            do { try ingest.live(message) } catch { log("storing a message failed: \(error)") }
            purgeExpired()
        case .receipt(let receipt):
            try? ingest.receipt(receipt)
        case .historySync(let history):
            do {
                let added = try ingest.history(history)
                historyChunks += 1
                lastHistory = Date()
                log("history chunk stored: \(added) new messages")
            } catch {
                log("storing history failed: \(error)")
            }
        case .offlineSyncCompleted: break
        case .call(let call):
            do { try ingest.call(call) } catch { log("storing a call failed: \(error)") }
        case .contactsChanged:
            Task { await self.refreshGroups() }
        case .synced(let changes, let collection):
            do {
                try ingest.synced(changes)
                log("phone state: \(changes.count) changes stored")
            } catch {
                log("storing phone state failed: \(error)")
                // The client has already moved past these: have it read that collection from the start next time.
                Task { await self.client.forgetAppState(collection) }
            }
        }
    }

    private func advanceQR(to index: Int) async {
        guard state == .pairing else { return }
        if index < qrCodes.count {
            qrIndex = index
        } else {
            // Nobody scanned: stop asking WhatsApp for codes until someone wants to link again.
            qrCodes = []
            state = .unlinked
            detail = "The code expired."
            await client.stop()
        }
    }

    private func didConnect() async {
        guard let jid = await client.ownJID else { return }
        let address = jid.description
        if let previous = chats.ownJID, previous != address {
            // Another account: its chats do not belong with the previous one's.
            try? chats.erase()
        }
        try? chats.setMeta("own_jid", address)
        own = address
        await refreshGroups()
    }

    func refreshGroups() async {
        do {
            let groups = try await client.joinedGroups()
            for group in groups { try ingest.group(group) }
            // A group this number was removed from, or left on the phone, is no longer in the list.
            let own = self.own
            // Only when the list is whole: an empty or half-read answer must not take this number out of its groups.
            let unreadable = await client.unreadableJoinedGroups
            if !own.isEmpty, !groups.isEmpty, unreadable == 0 {
                try chats.write { try $0.keepMemberships(of: own, to: groups.map(\.jid.description)) }
            }
            log("groups refreshed: \(groups.count)")
        } catch {
            log("refreshing groups failed: \(error)")
        }
    }

    // MARK: Requests

    struct RequestError: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    /// One request from the socket, answered as JSON.
    public func handle(request data: Data) async -> Data {
        func encode(_ object: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{\"ok\":false}".utf8) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let method = object["method"] as? String else {
            return encode(["ok": false, "error": "not a request"])
        }
        let params = object["params"] as? [String: Any] ?? [:]
        do {
            return encode(["ok": true, "result": try await dispatch(method, params)])
        } catch {
            return encode(["ok": false, "error": String(describing: error)])
        }
    }

    private func dispatch(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        purgeExpired()
        guard ["send_text", "send_file", "send_location", "send_poll", "send_contact"].contains(method), let chat = try? chat(params) else {
            return try await run(method, params)
        }
        // A new message follows the chat's timer for disappearing messages, and may be announced by "typing…".
        try requireConnection()
        let address = chat.isGroup ? chat.description : ingest.canonical(chat)
        let typing = params["typing"] as? Bool == true
        if typing { await showTyping(in: chat, for: params["text"] as? String ?? params["caption"] as? String) }
        defer { if typing { Task { try? await self.client.setPresence(available: false) } } }
        return try await MessageBuilder.disappearing(after: chats.ephemeral(address)) { try await self.run(method, params) }
    }

    private func run(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        switch method {
        case "status": return status()
        case "link":
            if state == .unlinked || state == .refused {
                state = .pairing
                detail = nil
                await client.start()
            }
            return status()
        case "unlink":
            // WhatsApp is only told while connected: a daemon that just started gets a moment to get there,
            // or this Mac would stay in the phone's linked devices with its keys gone.
            for _ in 0..<50 where state == .connecting { try? await Task.sleep(nanoseconds: 200_000_000) }
            try await client.logout()
            await client.stop()
            if params["erase"] as? Bool == true { try chats.erase() }
            state = .unlinked
            detail = nil
            return status()
        case "stop":
            // After an update: the next client starts the new build. Answer first, then leave.
            log("daemon stopping on request")
            Task {
                try? await Task.sleep(nanoseconds: 200_000_000)
                exit(0)
            }
            return [:]
        case "reconnect":
            await client.reconnect()
            return status()
        case "send_text": return try await sendText(params)
        case "send_file": return try await sendFile(params)
        case "send_location": return try await sendLocation(params)
        case "send_poll": return try await sendPoll(params)
        case "send_contact": return try await sendContact(params)
        case "react": return try await react(params)
        case "edit": return try await edit(params)
        case "revoke": return try await revoke(params)
        case "mark_read": return try await markRead(params)
        case "download": return try await download(params)
        case "check_numbers": return try await checkNumbers(params)
        case "profile": return try await profile(params)
        case "channels": return try await channels()
        case "channel_messages": return try await channelMessages(params)
        case "create_group": return try await createGroup(params)
        case "group_members": return try await groupMembers(params)
        case "rename_group": return try await renameGroup(params)
        case "leave_group": return try await leaveGroup(params)
        case "group_invite": return try await groupInvite(params)
        case "group_from_link": return try await groupFromLink(params)
        case "join_group": return try await joinGroup(params)
        case "group_settings": return try await groupSettings(params)
        case "community_groups": return try await communityGroups(params)
        case "chat_state": return try await chatState(params)
        case "delete_chat": return try await deleteChat(params)
        case "clear_chat": return try await clearChat(params)
        case "message_state": return try await messageState(params)
        case "media_text": return try await mediaText(params)
        case "refresh_groups":
            try requireConnection()
            await refreshGroups()
            return [:]
        default: throw RequestError("unknown method \(method)")
        }
    }

    func status() -> [String: Any] {
        var out: [String: Any] = ["state": state.rawValue, "pid": Int(ProcessInfo.processInfo.processIdentifier)]
        if let detail { out["detail"] = detail }
        if state == .pairing, qrIndex < qrCodes.count { out["qr"] = qrCodes[qrIndex] }
        if !own.isEmpty, state != .unlinked || chats.ownJID != nil { out["jid"] = own }
        if let connectedSince, state == .connected { out["connected_since"] = Int(connectedSince.timeIntervalSince1970) }
        if let lastHistory { out["last_history"] = Int(lastHistory.timeIntervalSince1970) }
        out["history_chunks"] = historyChunks
        if let counts = try? chats.counts() {
            out["chats"] = counts.chats
            out["messages"] = counts.messages
        }
        return out
    }

    private func requireConnection() throws {
        switch state {
        case .connected: return
        case .unlinked, .pairing: throw RequestError("No phone is linked. Open the WhatsApp MCP app and scan the code with WhatsApp › Linked devices.")
        case .connecting: throw RequestError("Not connected to WhatsApp right now\(detail.map { " (\($0))" } ?? ""). Try again in a moment.")
        case .refused: throw RequestError(detail ?? "WhatsApp refused the connection.")
        }
    }

    private func chat(_ params: [String: Any]) throws -> JID {
        guard let text = params["chat"] as? String, let jid = JID(text), jid.isUser || jid.isGroup, !jid.user.isEmpty else {
            throw RequestError("chat must be a WhatsApp address (…@s.whatsapp.net or …@g.us)")
        }
        return jid.nonAD
    }

    /// Deletes the messages whose timer ran out, at most once a minute.
    private func purgeExpired() {
        guard Date().timeIntervalSince(lastPurge) > 60 else { return }
        lastPurge = Date()
        do {
            var files: [String] = []
            try chats.write { files = try $0.purgeExpired() }
            Ingest.removeDownloads(files)
        } catch { log("removing expired messages failed: \(error)") }
    }

    /// Shows "typing…" for a moment, as a person writing would, then lets the phone notify again.
    private func showTyping(in chat: JID, for text: String?) async {
        try? await client.setPresence(available: true)
        try? await client.setTyping(true, in: chat)
        let seconds = min(4, 1 + Double(text?.count ?? 20) / 40)
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Sends a built message and files it in the store.
    private func deliver(_ message: Data, to chat: JID, localPath: String? = nil) async throws -> [String: Any] {
        try requireConnection()
        let id = await client.newMessageID()
        let content = MessageContent(try ProtoMessage(message))
        let address = chat.isGroup ? chat.description : ingest.canonical(chat)
        let ingest = self.ingest
        let own = self.own
        // A new message is filed before it is sent, so one that fails stays visible as failed. A reaction, an edit
        // or a deletion changes an older row: only once WhatsApp took it.
        let isRow = Ingest.record(chat: address, id: id, sender: own, fromMe: true, date: Date(), content: content) != nil
        func file() throws {
            try chats.write { db in
                try ingest.apply(db, chat: address, id: id, sender: own, fromMe: true, date: Date(), content: content, status: .pending, live: true)
            }
        }
        if isRow { try file() }
        do {
            let sent = try await client.send(message: message, to: chat, id: id)
            if isRow {
                try chats.write { db in
                    try db.setStatus(chat: address, id: id, .sent)
                    if let localPath { try db.setLocalPath(chat: address, id: id, path: localPath) }
                }
            } else {
                try file()
            }
            return ["id": sent.id, "chat": address, "timestamp": Int(sent.timestamp.timeIntervalSince1970)]
        } catch {
            if isRow { try? chats.write { try $0.setStatus(chat: address, id: id, .failed) } }
            throw error
        }
    }

    private func quote(_ params: [String: Any], chat: JID) throws -> MessageBuilder.Quote? {
        guard let id = params["quoted_id"] as? String, !id.isEmpty else { return nil }
        let address = chat.isGroup ? chat.description : ingest.canonical(chat)
        guard let message = try chats.message(chat: address, id: id), let sender = JID(message.isFromMe ? own : message.sender) else {
            throw RequestError("no message \(id) in that chat to answer")
        }
        return MessageBuilder.Quote(id: id, sender: sender, text: message.text ?? "")
    }

    private func mentions(_ params: [String: Any]) -> [JID] {
        (params["mentions"] as? [String] ?? []).compactMap { JID($0) }
    }

    private func sendText(_ params: [String: Any]) async throws -> [String: Any] {
        let chat = try chat(params)
        guard let text = params["text"] as? String, !text.isEmpty else { throw RequestError("text is empty") }
        return try await deliver(MessageBuilder.text(text, quote: try quote(params, chat: chat), mentions: mentions(params)), to: chat)
    }

    private func sendContact(_ params: [String: Any]) async throws -> [String: Any] {
        let chat = try chat(params)
        guard let name = params["name"] as? String, !name.isEmpty, let phones = params["phones"] as? [String], !phones.isEmpty else {
            throw RequestError("a name and a phone number are needed")
        }
        return try await deliver(MessageBuilder.contact(name: name, phones: phones), to: chat)
    }

    private func sendPoll(_ params: [String: Any]) async throws -> [String: Any] {
        let chat = try chat(params)
        guard let question = params["question"] as? String, !question.isEmpty, let options = params["options"] as? [String], (2...12).contains(options.count)
        else { throw RequestError("a question and 2 to 12 options are needed") }
        let selectable = params["multiple"] as? Bool == true ? 0 : 1
        return try await deliver(MessageBuilder.poll(question, options: options, selectable: selectable), to: chat)
    }

    private func sendLocation(_ params: [String: Any]) async throws -> [String: Any] {
        let chat = try chat(params)
        guard let latitude = params["latitude"] as? Double, let longitude = params["longitude"] as? Double else {
            throw RequestError("latitude and longitude are needed")
        }
        return try await deliver(
            MessageBuilder.location(latitude: latitude, longitude: longitude, name: params["name"] as? String, address: params["address"] as? String),
            to: chat)
    }

    private func sendFile(_ params: [String: Any]) async throws -> [String: Any] {
        let chat = try chat(params)
        try requireConnection()
        guard let path = params["path"] as? String else { throw RequestError("path is needed") }
        let url = URL(fileURLWithPath: path)
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { throw RequestError("the file is empty") }
        guard data.count <= 100 * 1024 * 1024 else { throw RequestError("the file is over 100 MB") }
        let type = UTType(filenameExtension: url.pathExtension)
        let mimetype = type?.preferredMIMEType ?? "application/octet-stream"
        let asDocument = params["as_document"] as? Bool ?? false
        var kind = MediaReference.Kind.document
        let asSticker = params["sticker"] as? Bool ?? false
        let asGIF = params["gif"] as? Bool ?? false
        if asSticker {
            guard mimetype == "image/webp" else { throw RequestError("a sticker is a WebP image (512 × 512)") }
            kind = .sticker
        } else if asGIF {
            guard mimetype == "video/mp4" else { throw RequestError("WhatsApp plays GIFs from MP4 video: convert the file to MP4 first") }
            kind = .video
        } else if !asDocument {
            if mimetype == "image/jpeg" || mimetype == "image/png" {
                kind = .image
            } else if mimetype == "video/mp4" {
                kind = .video
            } else if mimetype.hasPrefix("audio/") {
                kind = .audio
            }
        }
        var reference = try await client.upload(data, kind: kind, mimetype: mimetype)
        reference.fileName = params["file_name"] as? String ?? url.lastPathComponent
        switch kind {
        case .image:
            if let source = CGImageSourceCreateWithData(data as CFData, nil) {
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                reference.width = properties?[kCGImagePropertyPixelWidth] as? Int
                reference.height = properties?[kCGImagePropertyPixelHeight] as? Int
                reference.thumbnail = Self.thumbnail(source)
            }
        case .video, .audio:
            let asset = AVURLAsset(url: url)
            if let duration = try? await asset.load(.duration), duration.seconds.isFinite { reference.seconds = Int(duration.seconds.rounded()) }
            if kind == .video, let track = try? await asset.loadTracks(withMediaType: .video).first, let size = try? await track.load(.naturalSize) {
                reference.width = Int(size.width)
                reference.height = Int(size.height)
            }
            if kind == .audio, params["voice_note"] as? Bool == true { reference.isVoiceNote = true }
            if kind == .video, asGIF { reference.isGIF = true }
        case .sticker:
            if let source = CGImageSourceCreateWithData(data as CFData, nil) {
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                reference.width = properties?[kCGImagePropertyPixelWidth] as? Int
                reference.height = properties?[kCGImagePropertyPixelHeight] as? Int
            }
        default: break
        }
        let caption = (params["caption"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let message = MessageBuilder.media(
            reference, caption: kind == .audio || kind == .sticker ? nil : caption, quote: try quote(params, chat: chat), mentions: mentions(params))
        return try await deliver(message, to: chat, localPath: path)
    }

    static func thumbnail(_ source: CGImageSource) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 96,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.5] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// The stored message a request names.
    private func target(_ params: [String: Any]) throws -> (chat: JID, message: Message) {
        let chat = try chat(params)
        guard let id = params["id"] as? String else { throw RequestError("id is needed") }
        let address = chat.isGroup || chat.isBroadcast ? chat.description : ingest.canonical(chat)
        guard let message = try chats.message(chat: address, id: id) else { throw RequestError("no message \(id) in that chat") }
        return (chat, message)
    }

    private func react(_ params: [String: Any]) async throws -> [String: Any] {
        let (chat, message) = try target(params)
        let emoji = params["emoji"] as? String ?? ""
        return try await deliver(
            MessageBuilder.reaction(emoji, chat: chat, id: message.id, fromMe: message.isFromMe, sender: JID(message.sender)), to: chat)
    }

    private func edit(_ params: [String: Any]) async throws -> [String: Any] {
        let (chat, message) = try target(params)
        guard message.isFromMe else { throw RequestError("only your own messages can be edited") }
        guard Date().timeIntervalSince(message.date) < 15 * 60 else { throw RequestError("WhatsApp lets a message be edited for 15 minutes only") }
        guard let text = params["text"] as? String, !text.isEmpty else { throw RequestError("text is empty") }
        return try await deliver(MessageBuilder.edit(chat: chat, id: message.id, text: text), to: chat)
    }

    private func revoke(_ params: [String: Any]) async throws -> [String: Any] {
        let (chat, message) = try target(params)
        guard message.isFromMe else { throw RequestError("only your own messages can be deleted for everyone") }
        return try await deliver(MessageBuilder.revoke(chat: chat, id: message.id), to: chat)
    }

    private func markRead(_ params: [String: Any]) async throws -> [String: Any] {
        let chat = try chat(params)
        try requireConnection()
        let address = chat.isGroup ? chat.description : ingest.canonical(chat)
        var messages: [Message] = []
        if let ids = params["ids"] as? [String], !ids.isEmpty {
            messages = try ids.compactMap { try chats.message(chat: address, id: $0) }.filter { !$0.isFromMe }
        } else {
            let unread = try chats.chat(address)?.unread ?? 0
            guard unread > 0 else { return ["marked": 0] }
            var query = MessageQuery()
            query.chat = address
            query.fromMe = false
            query.limit = min(unread, 100)
            messages = try chats.messages(query)
        }
        for (sender, group) in Dictionary(grouping: messages, by: \.sender) {
            try await client.markRead(chat: chat, ids: group.map(\.id), sender: chat.isGroup ? JID(sender) : nil)
        }
        try chats.write { try $0.markRead(chat: address) }
        return ["marked": messages.count]
    }

    private func download(_ params: [String: Any]) async throws -> [String: Any] {
        let (_, message) = try target(params)
        if let path = message.attachment?.localPath, FileManager.default.fileExists(atPath: path) { return ["path": path] }
        guard let attachment = message.attachment, let data = try chats.mediaReference(chat: message.chat, id: message.id) else {
            throw RequestError("that message has no file")
        }
        try requireConnection()
        let reference = try JSONDecoder().decode(MediaReference.self, from: data)
        let file = try await client.download(reference)
        var name = attachment.fileName ?? ""
        if name.isEmpty {
            let ending = attachment.mimetype.flatMap { UTType(mimeType: String($0.prefix { $0 != ";" })) }?.preferredFilenameExtension
            name = "\(attachment.kind)-\(message.id)" + (ending.map { "." + $0 } ?? "")
        }
        name = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let folder = StorePaths.mediaDirectory.appendingPathComponent(message.id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let destination = folder.appendingPathComponent(name)
        try file.write(to: destination, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        try chats.write { try $0.setLocalPath(chat: message.chat, id: message.id, path: destination.path) }
        return ["path": destination.path, "size": file.count]
    }

    /// What is said in a voice note, or written in a photo or a PDF: worked out on this Mac, once, and kept with the message.
    private func mediaText(_ params: [String: Any]) async throws -> [String: Any] {
        let (_, message) = try target(params)
        func answer(_ kind: String, _ language: String?, _ text: String) -> [String: Any] {
            var out: [String: Any] = ["chat": message.chat, "id": message.id, "kind": kind, "text": text]
            if let language { out["language"] = language }
            return out
        }
        // Kept from the first time, unless a voice note is now asked for in another language.
        let asked = (params["language"] as? String)?.lowercased().replacingOccurrences(of: "_", with: "-")
        let known = try chats.mediaText(chat: message.chat, id: message.id)
        if let known {
            let sameLanguage = asked.map { (known.language ?? "").lowercased().hasPrefix($0.split(separator: "-").first.map(String.init) ?? $0) } ?? true
            if known.kind != "transcript" || sameLanguage { return answer(known.kind, known.language, known.text) }
        }
        guard let attachment = message.attachment else { throw RequestError("that message has no file") }
        guard !message.isViewOnce else { throw RequestError("that message was sent to be seen once: it is only on the phone") }
        let mime = String((attachment.mimetype ?? "").prefix { $0 != ";" })
        let kind: String
        switch attachment.kind {
        case "audio": kind = "transcript"
        case "image", "sticker": kind = "image"
        case "document" where mime == "application/pdf": kind = "pdf"
        case "document" where mime.hasPrefix("image/"): kind = "image"
        default: throw RequestError("only voice notes, audio, photos and PDFs can be read this way")
        }
        guard let path = try await download(params)["path"] as? String else { throw RequestError("the file could not be fetched") }
        let url = URL(fileURLWithPath: path)
        var language: String?
        var text: String
        do {
            switch kind {
            case "transcript": (text, language) = try await MediaText.transcript(of: url, language: params["language"] as? String)
            case "pdf": text = try MediaText.text(inPDFAt: url)
            default: text = try MediaText.text(inImageAt: url)
            }
        } catch let failure as MediaText.Failure { throw RequestError(failure.description) }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let found = (kind, language, text)
        let again = known != nil
        try chats.write { try $0.saveMediaText(chat: message.chat, id: message.id, kind: found.0, language: found.1, text: found.2, replace: again) }
        return answer(kind, language, text)
    }

    private func people(_ params: [String: Any], _ key: String) throws -> [JID] { try Self.people(params[key]) }

    static func people(_ raw: Any?) throws -> [JID] {
        try (raw as? [String] ?? []).map { text in
            guard let jid = JID(text), jid.isUser else { throw RequestError("\(text) is not a person's address") }
            return jid.nonAD
        }
    }

    private func group(_ params: [String: Any]) throws -> JID {
        guard let jid = (params["group"] as? String).flatMap({ JID($0) }), jid.isGroup else { throw RequestError("group must be a group address") }
        return jid
    }

    /// Reads a group again after a change, so the local copy shows it.
    private func store(group jid: JID) async {
        do { try ingest.group(try await client.groupInfo(jid, cached: false)) } catch { log("reading a group after a change failed: \(error)") }
    }

    private func results(_ results: [GroupMemberResult]) -> [[String: Any]] {
        results.map { result in
            var out: [String: Any] = ["jid": ingest.canonical(result.jid)]
            if let error = result.error { out["error"] = error }
            return out
        }
    }

    /// WhatsApp answers a refused group change with a bare code: say what it means.
    private func groupCall<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        do { return try await body() } catch let error as IQError { throw RequestError(Self.groupRefusal(error)) }
    }

    static func groupRefusal(_ error: IQError) -> String {
        switch error.code {
        case 401, 403: "WhatsApp refused: only an admin of the group can do that."
        case 404: "WhatsApp does not know that group (it may be gone, or this number is not in it)."
        case 406: "WhatsApp did not accept that name or those people."
        case 429: "WhatsApp says too many group changes were made lately. Wait before trying again."
        default: error.description
        }
    }

    /// The people asked for who are not among the group's participants. WhatsApp may name a participant by hidden id
    /// only, so each side is also matched through the other address of the same person.
    static func notAdded(_ members: [JID], to participants: [GroupInfo.Participant], canonical: (JID) -> String, lid: (JID) -> JID?, phone: (JID) -> JID?) -> [String] {
        var present = Set<String>()
        for participant in participants {
            for jid in [participant.jid, participant.phone, participant.lid].compactMap({ $0?.nonAD }) {
                present.insert(jid.description)
                present.insert(canonical(jid))
                if let other = jid.isLID ? phone(jid) : lid(jid) { present.insert(other.nonAD.description) }
            }
        }
        return members.filter { member in
            let known = [member.nonAD, lid(member.nonAD)?.nonAD, phone(member.nonAD)?.nonAD].compactMap { $0 }
            return !known.contains { present.contains($0.description) || present.contains(canonical($0)) }
        }.map(canonical)
    }

    private func createGroup(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        guard let name = (params["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            throw RequestError("a group needs a name")
        }
        let members = try people(params, "members")
        let info = try await groupCall { try await self.client.createGroup(name: name, participants: members) }
        let session = self.session
        let ingest = self.ingest
        // The group exists from here on: a local write that fails must not make this look like a failure.
        do {
            try ingest.group(info)
            try chats.write { try $0.upsertChat(info.jid.description, name: info.name, lastMessageAt: Date()) }
        } catch {
            log("storing a new group failed: \(error)")
        }
        let joined = Set(info.participants.map { ingest.canonical($0.phone ?? $0.jid) })
        let missing = Self.notAdded(
            members, to: info.participants, canonical: { ingest.canonical($0) }, lid: { (try? session.lid(forPhone: $0)) ?? nil },
            phone: { (try? session.phone(forLID: $0)) ?? nil })
        return ["group": info.jid.description, "name": info.name, "members": Array(joined).sorted(), "not_added": missing]
    }

    private func groupMembers(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let group = try group(params)
        guard let change = (params["change"] as? String).flatMap({ WAClient.GroupMemberChange(rawValue: $0) }) else {
            throw RequestError("change must be add, remove, promote or demote")
        }
        let members = try people(params, "members")
        guard !members.isEmpty else { return ["results": [[String: Any]]()] }
        let done = try await groupCall { try await self.client.changeGroupMembers(group, members, change) }
        await store(group: group)
        var out = results(done)
        // Someone who only accepts invitations gets one, when asked for: a message to them with the group's name.
        if change == .add, params["invite"] as? Bool == true {
            let name = (try? chats.group(group.description))?.subject ?? ""
            for (index, result) in done.enumerated() where result.error == 403 {
                guard let code = result.inviteCode, let expiration = result.inviteExpiration else { continue }
                do {
                    // An invitation is a message in that person's chat: it follows the chat's timer like any other.
                    let person = result.jid.nonAD
                    _ = try await MessageBuilder.disappearing(after: chats.ephemeral(ingest.canonical(person))) {
                        try await self.deliver(MessageBuilder.groupInvite(group: group, name: name, code: code, expiration: expiration), to: person)
                    }
                    out[index]["invited"] = true
                } catch { log("sending a group invitation failed: \(error)") }
            }
        }
        return ["results": out]
    }

    private func link(_ params: [String: Any]) throws -> String {
        guard let code = (params["link"] as? String).flatMap({ WAClient.inviteCode($0) }) else { throw RequestError("that is not a WhatsApp group invitation link") }
        return code
    }

    private func linkCall<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        do { return try await body() } catch let error as IQError {
            switch error.code {
            case 410: throw RequestError("That invitation link was replaced or turned off: ask for a new one.")
            case 406, 404: throw RequestError("WhatsApp does not know that invitation link.")
            case 401, 403: throw RequestError("WhatsApp refused: this number was removed from that group, or cannot join it.")
            case 409: throw RequestError("This number is already in that group.")
            default: throw RequestError(Self.groupRefusal(error))
            }
        }
    }

    /// What an invitation link leads to, without joining.
    private func groupFromLink(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let code = try link(params)
        let info = try await linkCall { try await self.client.group(fromInvite: code) }
        var out: [String: Any] = ["group": info.jid.description, "name": info.name, "members": info.memberCount ?? info.participants.count]
        if let topic = info.topic, !topic.isEmpty { out["description"] = topic }
        if info.needsApproval { out["needs_approval"] = true }
        if info.isCommunity { out["community"] = true }
        return out
    }

    private func joinGroup(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let code = try link(params)
        let joined = try await linkCall { try await self.client.joinGroup(invite: code) }
        if joined.pending { return ["group": joined.group.description, "pending": true] }
        await store(group: joined.group)
        return ["group": joined.group.description, "joined": true, "name": (try? chats.group(joined.group.description))?.subject ?? ""]
    }

    /// The description and what only admins may do.
    private func groupSettings(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let group = try group(params)
        var done: [String: Any] = ["group": group.description]
        if let text = params["description"] as? String {
            try await groupCall { try await self.client.setGroupDescription(group, text) }
            done["description"] = text
        }
        let settings: [(String, (Bool) -> GroupSetting)] = [
            ("admins_only_messages", { .announce($0) }), ("admins_only_info", { .locked($0) }), ("approve_new_members", { .approval($0) }),
            ("admins_only_add", { .adminsAdd($0) }),
        ]
        for (key, make) in settings {
            guard let value = params[key] as? Bool else { continue }
            let setting = make(value)
            try await groupCall { try await self.client.setGroupSetting(group, setting) }
            done[key] = value
        }
        await store(group: group)
        return done
    }

    /// Every group of a community, with whether this number is in it.
    private func communityGroups(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let community = try group(params)
        let found = try await groupCall { try await self.client.communityGroups(community) }
        return [
            "groups": found.map { entry -> [String: Any] in
                var out: [String: Any] = ["group": entry.jid.description, "name": entry.name]
                if entry.isAnnouncements { out["announcements"] = true }
                if (try? chats.group(entry.jid.description)) ?? nil != nil { out["joined"] = true }
                return out
            }
        ]
    }

    private func renameGroup(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let group = try group(params)
        guard let name = (params["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            throw RequestError("a group needs a name")
        }
        try await groupCall { try await self.client.setGroupName(group, name) }
        await store(group: group)
        return ["group": group.description, "name": name]
    }

    private func leaveGroup(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let group = try group(params)
        try await groupCall { try await self.client.leaveGroup(group) }
        let own = self.own
        try? chats.write { try $0.removeGroupMember(group: group.description, member: own) }
        return ["group": group.description, "left": true]
    }

    /// The newest message of a chat, which the phone checks an archive or a deletion against.
    private func lastMessage(_ address: String) throws -> (last: LastMessage?, date: Date?) {
        var query = MessageQuery()
        query.chat = address
        query.limit = 1
        guard let message = try chats.messages(query).first else { return (nil, nil) }
        return (LastMessage(id: message.id, isFromMe: message.isFromMe, sender: message.isFromMe ? nil : JID(message.sender), date: message.date), message.date)
    }

    /// Mute, pin, archive: written to the phone's state, so the phone and the other devices show it too.
    private func chatState(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let chat = try chat(params)
        let address = chat.isGroup ? chat.description : ingest.canonical(chat)
        var done: [String: Any] = ["chat": address]
        if let seconds = (params["mute_until"] as? NSNumber)?.doubleValue {
            // 0: not muted; below 0: until turned back on.
            let until: Date? = seconds == 0 ? nil : (seconds < 0 ? .distantFuture : Date(timeIntervalSince1970: seconds))
            try await client.setChatState(chat, .mute(until: until))
            let stored = until.map { $0 == .distantFuture ? Date(timeIntervalSince1970: 4_102_444_800) : $0 }
            try? chats.write { try $0.setChatFlags(address, mutedUntil: .some(stored)) }
            done["muted"] = until != nil
        }
        if let archived = params["archived"] as? Bool {
            try await client.setChatState(chat, .archive(archived, last: try lastMessage(address).last))
            try? chats.write { try $0.setChatFlags(address, archived: archived, pinned: archived ? false : nil) }
            done["archived"] = archived
        }
        if let read = params["read"] as? Bool {
            let newest = try lastMessage(address)
            try await client.setChatState(chat, .read(read, last: newest.last))
            try? chats.write { try $0.markRead(chat: address, read, ifNothingAfter: newest.date ?? Date()) }
            done["read"] = read
        }
        if let pinned = params["pinned"] as? Bool {
            try await client.setChatState(chat, .pin(pinned))
            try? chats.write { try $0.setChatFlags(address, pinned: pinned) }
            done["pinned"] = pinned
        }
        return done
    }

    /// Empties a chat on the phone, the other devices and here; the chat stays in the list.
    private func clearChat(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let chat = try chat(params)
        let address = chat.isGroup ? chat.description : ingest.canonical(chat)
        let newest = try lastMessage(address)
        try await client.setChatState(chat, .clear(last: newest.last))
        let through = newest.date ?? Date()
        do {
            var files: [String] = []
            try chats.write { files = try $0.clearChat(address, through: through) }
            Ingest.removeDownloads(files)
        } catch { log("emptying a chat here failed: \(error)") }
        return ["chat": address, "cleared": true]
    }

    /// Stars a message, or deletes it on this account only.
    private func messageState(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let chat = try chat(params)
        let address = chat.isGroup ? chat.description : ingest.canonical(chat)
        guard let id = params["id"] as? String, let message = try chats.message(chat: address, id: id) else { throw RequestError("no such message in that chat") }
        let target = LastMessage(id: message.id, isFromMe: message.isFromMe, sender: message.isFromMe ? nil : JID(message.sender), date: message.date)
        if let starred = params["starred"] as? Bool {
            try await client.setChatState(chat, .star(starred, message: target))
            try? chats.write { try $0.setStarred(chat: address, id: id, starred) }
            return ["chat": address, "id": id, "starred": starred]
        }
        guard params["delete"] as? Bool == true else { throw RequestError("starred or delete is needed") }
        try await client.setChatState(chat, .deleteMessage(target))
        do {
            var files: [String] = []
            try chats.write { files = try $0.deleteMessage(chat: address, id: id) }
            Ingest.removeDownloads(files)
        } catch { log("deleting a message here failed: \(error)") }
        return ["chat": address, "id": id, "deleted": true]
    }

    /// Deletes a chat on the phone, the other devices and here.
    private func deleteChat(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let chat = try chat(params)
        let address = chat.isGroup ? chat.description : ingest.canonical(chat)
        if chat.isGroup, try chats.groups(with: own).contains(address) {
            throw RequestError("This number is still in that group: leave it first. WhatsApp only deletes a group's chat after that.")
        }
        // Asked before the user is: what would be refused is said first.
        if params["check"] as? Bool == true { return ["chat": address] }
        let newest = try lastMessage(address)
        try await client.setChatState(chat, .delete(last: newest.last))
        let ingest = self.ingest
        let through = newest.date ?? Date()
        do {
            var files: [String] = []
            try chats.write { files = try ingest.delete($0, chat: address, through: through, stillIn: false) }
            Ingest.removeDownloads(files)
        } catch { log("deleting a chat here failed: \(error)") }
        return ["chat": address, "deleted": true]
    }

    private func groupInvite(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let group = try group(params)
        let reset = params["reset"] as? Bool ?? false
        let link = try await groupCall { try await self.client.groupInviteLink(group, reset: reset) }
        return ["group": group.description, "link": link]
    }

    /// A person's "about" text and their picture (or a group's picture), as WhatsApp shows them to this account.
    private func profile(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let chat = try chat(params)
        let address = chat.isGroup ? chat.description : ingest.canonical(chat)
        var out: [String: Any] = ["chat": address]
        if !chat.isGroup {
            let found = try await client.userInfo([chat])
            if let about = (found[chat.nonAD] ?? found.values.first)?.status, !about.isEmpty { out["about"] = about }
        }
        guard params["picture"] as? Bool != false, let url = try await client.profilePictureURL(chat) else { return out }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty, data.count <= 5 * 1024 * 1024 else { return out }
        let folder = StorePaths.mediaDirectory.appendingPathComponent("profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(String(address.prefix { $0 != "@" }) + ".jpg")
        try data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        out["picture"] = file.path
        return out
    }

    /// The channels this number follows. Asked of WhatsApp each time: nothing of them is kept here.
    private func channels() async throws -> [String: Any] {
        try requireConnection()
        let found = try await client.followedChannels()
        return [
            "channels": found.map { channel -> [String: Any] in
                var out: [String: Any] = ["channel": channel.jid.description, "name": channel.name]
                if let about = channel.about { out["about"] = about }
                if let followers = channel.followers { out["followers"] = followers }
                if channel.isMuted { out["muted"] = true }
                return out
            }
        ]
    }

    private func channelMessages(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        guard let jid = (params["channel"] as? String).flatMap({ JID($0) }), jid.isNewsletter else { throw RequestError("that is not a channel's address") }
        let count = min(max(params["limit"] as? Int ?? 20, 1), 100)
        let posts = try await client.channelMessages(jid, count: count)
        return [
            "messages": posts.compactMap { post -> [String: Any]? in
                guard let record = Ingest.record(chat: jid.description, id: post.id, sender: jid.description, fromMe: false, date: post.date, content: post.content)
                else { return nil }
                var out: [String: Any] = ["id": post.id, "at": post.date.timeIntervalSince1970, "kind": record.kind]
                if let text = record.text, !text.isEmpty { out["text"] = text }
                if let views = post.views { out["views"] = views }
                return out
            }
        ]
    }

    private func checkNumbers(_ params: [String: Any]) async throws -> [String: Any] {
        try requireConnection()
        let phones = (params["phones"] as? [String] ?? []).map { $0.filter(\.isNumber) }.filter { !$0.isEmpty }
        guard !phones.isEmpty else { return ["numbers": [String: String]()] }
        let found = try await client.isOnWhatsApp(phones)
        var numbers: [String: String] = [:]
        for (phone, jid) in found { numbers[phone] = ingest.canonical(jid) }
        return ["numbers": numbers]
    }
}

extension LinkDaemon {
    /// Runs the daemon in this process: takes the lock (one daemon per data folder), opens the socket, never returns.
    public static func main(log: @escaping @Sendable (String) -> Void) async throws -> Never {
        try FileManager.default.createDirectory(
            at: StorePaths.directory(for: StorePaths.account), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(StorePaths.daemonLock.path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw RequestError("Another WhatsApp MCP daemon is already running for this data folder.")
        }
        signal(SIGPIPE, SIG_IGN)
        // Started by another process, the daemon inherits what that one ignores: take the signals back.
        for number in [SIGTERM, SIGINT, SIGHUP] { signal(number, SIG_DFL) }
        let daemon = try LinkDaemon(log: log)
        let server = IPCServer(path: StorePaths.daemonSocket.path) { request in await daemon.handle(request: request) }
        try server.start()
        log("daemon started")
        await daemon.run()
        server.stop()
        exit(0)
    }
}
