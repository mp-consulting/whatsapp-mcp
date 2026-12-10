import Foundation

/// Where an attachment's encrypted file is, and the keys to read it.
public struct MediaReference: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable {
        case image, video, audio, document, sticker

        var keyInfo: String {
            switch self {
            case .image, .sticker: "WhatsApp Image Keys"
            case .video: "WhatsApp Video Keys"
            case .audio: "WhatsApp Audio Keys"
            case .document: "WhatsApp Document Keys"
            }
        }

        var uploadType: String { self == .sticker ? "image" : rawValue }
    }

    public var kind: Kind
    public var mimetype: String?
    public var fileName: String?
    public var fileLength: Int?
    public var seconds: Int?
    public var width: Int?
    public var height: Int?
    public var isVoiceNote = false
    public var isGIF = false
    public var mediaKey: Data?
    public var fileSHA256: Data?
    public var fileEncSHA256: Data?
    public var directPath: String?
    public var url: String?
    /// A small JPEG shown until the file is fetched (outgoing images and videos).
    public var thumbnail: Data?

    public init(kind: Kind) { self.kind = kind }
}

/// What a message says, read out of its protobuf.
public struct MessageContent: Sendable {
    public enum Kind: String, Sendable {
        case text, image, video, audio, document, sticker, contact, location, poll, pollVote, reaction, edit, revoke, system, unknown
    }

    public var kind: Kind = .unknown
    /// The text, a caption, the reaction's emoji, a poll's question, or a contact's name.
    public var text: String?
    public var media: MediaReference?
    /// The message this one answers.
    public var quotedID: String?
    public var quotedSender: JID?
    public var mentions: [JID] = []
    /// The message a reaction, an edit or a deletion is about.
    public var targetID: String?
    public var targetFromMe = false
    public var isForwarded = false
    public var isViewOnce = false
    /// Seconds after which the chat's messages disappear, when set.
    public var expiration: Int?
    public var latitude: Double?
    public var longitude: Double?
    public var vcards: [String] = []
    public var pollOptions: [String] = []
    /// How many options one person may pick; 0: any number.
    public var pollSelectable = 0
    /// The secret a poll carries, which its votes are encrypted with.
    public var messageSecret: Data?
    /// A vote, still encrypted (``PollVote/open(_:iv:secret:pollID:creator:voter:)``).
    public var voteCiphertext: Data?
    public var voteIV: Data?
    public var linkTitle: String?

    public init() {}

    /// The innermost message, out of the wrappers WhatsApp puts around it.
    static func unwrap(_ message: ProtoMessage) -> (message: ProtoMessage, viewOnce: Bool) {
        var current = message
        var viewOnce = false
        for _ in 0..<6 {
            if let sent = current.message(31)?.message(2) {
                current = sent
            } else if let inner = [40, 53, 58, 91].lazy.compactMap({ current.message($0)?.message(1) }).first {
                current = inner
            } else if let inner = [37, 55, 59].lazy.compactMap({ current.message($0)?.message(1) }).first {
                current = inner
                viewOnce = true
            } else {
                break
            }
        }
        return (current, viewOnce)
    }

    public init(_ wrapped: ProtoMessage) {
        let (message, viewOnce) = MessageContent.unwrap(wrapped)
        isViewOnce = viewOnce
        var context: ProtoMessage?
        // MessageContextInfo (35), on the wrapper or inside it: the message secret (3).
        messageSecret = message.message(35)?.bytes(3) ?? wrapped.message(35)?.bytes(3)

        func media(_ kind: MediaReference.Kind, _ part: ProtoMessage, mime: Int, sha: Int, length: Int, key: Int, encSHA: Int, path: Int)
            -> MediaReference
        {
            var reference = MediaReference(kind: kind)
            reference.url = part.string(1)
            reference.mimetype = part.string(mime)
            reference.fileSHA256 = part.bytes(sha)
            reference.fileLength = part.int(length)
            reference.mediaKey = part.bytes(key)
            reference.fileEncSHA256 = part.bytes(encSHA)
            reference.directPath = part.string(path)
            return reference
        }

        if let text = message.string(1), !text.isEmpty {
            kind = .text
            self.text = text
        } else if let part = message.message(6) {
            kind = .text
            text = part.string(1)
            linkTitle = part.string(6)
            context = part.message(17)
        } else if let part = message.message(3) {
            kind = .image
            text = part.string(3)
            var reference = media(.image, part, mime: 2, sha: 4, length: 5, key: 8, encSHA: 9, path: 11)
            reference.height = part.int(6)
            reference.width = part.int(7)
            self.media = reference
            if part.bool(25) == true { isViewOnce = true }
            context = part.message(17)
        } else if let part = message.message(9) ?? message.message(66) {
            kind = .video
            text = part.string(7)
            var reference = media(.video, part, mime: 2, sha: 3, length: 4, key: 6, encSHA: 11, path: 13)
            reference.seconds = part.int(5)
            reference.isGIF = part.bool(8) ?? false
            reference.height = part.int(9)
            reference.width = part.int(10)
            self.media = reference
            context = part.message(17)
        } else if let part = message.message(8) {
            kind = .audio
            var reference = media(.audio, part, mime: 2, sha: 3, length: 4, key: 7, encSHA: 8, path: 9)
            reference.seconds = part.int(5)
            reference.isVoiceNote = part.bool(6) ?? false
            self.media = reference
            context = part.message(17)
        } else if let part = message.message(7) {
            kind = .document
            text = part.string(20)
            var reference = media(.document, part, mime: 2, sha: 4, length: 5, key: 7, encSHA: 9, path: 10)
            reference.fileName = part.string(8) ?? part.string(3)
            self.media = reference
            context = part.message(17)
        } else if let part = message.message(26) ?? message.message(74)?.message(1)?.message(26) {
            kind = .sticker
            var reference = MediaReference(kind: .sticker)
            reference.url = part.string(1)
            reference.fileSHA256 = part.bytes(2)
            reference.fileEncSHA256 = part.bytes(3)
            reference.mediaKey = part.bytes(4)
            reference.mimetype = part.string(5)
            reference.directPath = part.string(8)
            reference.fileLength = part.int(9)
            self.media = reference
            context = part.message(17)
        } else if let part = message.message(4) {
            kind = .contact
            text = part.string(1)
            vcards = part.string(16).map { [$0] } ?? []
            context = part.message(17)
        } else if let part = message.message(13) {
            kind = .contact
            text = part.string(1)
            vcards = part.messages(2).compactMap { $0.string(16) }
            context = part.message(17)
        } else if let part = message.message(5) ?? message.message(18) {
            kind = .location
            latitude = part.double(1)
            longitude = part.double(2)
            text = [part.string(3), part.string(4), part.string(11)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
            if text?.isEmpty == true { text = nil }
            context = part.message(17)
        } else if let part = message.message(46) {
            kind = .reaction
            text = part.string(2)
            let key = part.message(1)
            targetID = key?.string(3)
            targetFromMe = key?.bool(2) ?? false
        } else if let part = message.message(49) ?? message.message(60) ?? message.message(64) {
            kind = .poll
            text = part.string(2)
            pollOptions = part.messages(3).compactMap { $0.string(1) }
            pollSelectable = part.int(4) ?? 0
            context = part.message(5)
        } else if let part = message.message(50) {
            // PollUpdateMessage: the poll's key (1) and the encrypted vote (2: payload 1, IV 2).
            kind = .pollVote
            let key = part.message(1)
            targetID = key?.string(3)
            targetFromMe = key?.bool(2) ?? false
            voteCiphertext = part.message(2)?.bytes(1)
            voteIV = part.message(2)?.bytes(2)
        } else if let part = message.message(12) {
            let key = part.message(1)
            targetID = key?.string(3)
            targetFromMe = key?.bool(2) ?? false
            switch part.uint(2) ?? 0 {
            case 0 where key != nil: kind = .revoke
            case 14:
                kind = .edit
                if let edited = part.message(14) {
                    let inner = MessageContent(edited)
                    text = inner.text
                    mentions = inner.mentions
                }
            case 3:
                kind = .system
                expiration = part.int(4)
            default: kind = .system
            }
        } else if let part = message.message(28) {
            kind = .text
            text = [part.string(4), part.string(6)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
            context = part.message(7)
        } else if let part = message.message(75) {
            kind = .text
            text = [part.string(3), part.string(4)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        }

        if let context {
            quotedID = context.string(1)
            quotedSender = context.string(2).flatMap { JID($0) }
            mentions = context.strings(15).compactMap { JID($0) }
            isForwarded = context.bool(22) ?? false
            if let seconds = context.int(25), seconds > 0 { expiration = seconds }
        }
    }

    /// The `type` WhatsApp wants on the `<message>` that carries this protobuf.
    static func stanzaType(_ wrapped: ProtoMessage) -> String {
        let message = unwrap(wrapped).message
        if message.has(46) { return "reaction" }
        if message.has(49) || message.has(60) || message.has(64) || message.has(50) { return "poll" }
        return mediaType(wrapped) == nil || message.has(6) ? "text" : "media"
    }

    /// What the `<meta>` of a poll's stanza says: a new poll, or a vote.
    static func pollType(_ wrapped: ProtoMessage) -> String? {
        let message = unwrap(wrapped).message
        if message.has(50) { return "vote" }
        return message.has(49) || message.has(60) || message.has(64) ? "creation" : nil
    }

    /// The `mediatype` WhatsApp wants on the `<enc>`.
    static func mediaType(_ wrapped: ProtoMessage) -> String? {
        let message = unwrap(wrapped).message
        if message.has(3) { return "image" }
        if message.has(26) { return "sticker" }
        if let video = message.message(9) { return video.bool(8) == true ? "gif" : "video" }
        if message.has(66) { return "ptv" }
        if let audio = message.message(8) { return audio.bool(6) == true ? "ptt" : "audio" }
        if message.has(7) { return "document" }
        if message.has(4) { return "vcard" }
        if message.has(13) { return "contact_array" }
        if message.has(5) { return "location" }
        if message.has(18) { return "livelocation" }
        if let text = message.message(6), text.has(6) { return "url" }
        return nil
    }

    /// True for what changes an older message (a reaction, an edit, a deletion, a poll vote): every `<enc>` of its
    /// stanza needs `decrypt-fail="hide"`, or WhatsApp acknowledges the message and delivers it to nobody.
    static func hidesDecryptFailure(_ wrapped: ProtoMessage) -> Bool {
        editAttribute(wrapped) != nil || stanzaType(wrapped) == "reaction" || unwrap(wrapped).message.has(50)
    }

    /// The attributes of an `<enc>`.
    static func encAttributes(type: String, for wrapped: ProtoMessage, count: Int? = nil) -> [String: Node.Attr] {
        var enc: [String: Node.Attr] = ["v": "2", "type": .string(type)]
        if let count { enc["count"] = .int(count) }
        if let mediaType = mediaType(wrapped) { enc["mediatype"] = .string(mediaType) }
        if hidesDecryptFailure(wrapped) { enc["decrypt-fail"] = "hide" }
        return enc
    }

    /// The `edit` attribute: an edit, or a deletion for everyone.
    static func editAttribute(_ wrapped: ProtoMessage) -> String? {
        let message = unwrap(wrapped).message
        if let part = message.message(12), let key = part.message(1) {
            switch part.uint(2) ?? 0 {
            case 0: return key.bool(2) == true ? "7" : "8"
            case 14: return "1"
            default: return nil
            }
        }
        if let reaction = message.message(46), (reaction.string(2) ?? "").isEmpty { return "7" }
        return nil
    }
}

/// Builders for the messages this client sends.
public enum MessageBuilder {
    public struct Quote: Sendable {
        public var id: String
        public var sender: JID
        public var text: String

        public init(id: String, sender: JID, text: String) {
            self.id = id
            self.sender = sender
            self.text = text
        }
    }

    /// The chat's timer, in seconds, for the messages built inside ``disappearing(after:_:)``.
    @TaskLocal static var expiration: Int?

    /// Builds a message that carries the chat's timer, so it disappears with the rest of the conversation.
    public static func disappearing(after seconds: Int, _ build: () throws -> Data) rethrows -> Data {
        try $expiration.withValue(seconds > 0 ? seconds : nil, operation: build)
    }

    public static func disappearing<T>(
        after seconds: Int, isolation: isolated (any Actor)? = #isolation, _ operation: () async throws -> T
    ) async rethrows -> T {
        try await $expiration.withValue(seconds > 0 ? seconds : nil, operation: operation, isolation: isolation)
    }

    static func context(quote: Quote?, mentions: [JID]) -> ProtoWriter? {
        let expiration = Self.expiration
        guard quote != nil || !mentions.isEmpty || expiration != nil else { return nil }
        return ProtoWriter { context in
            context.int(25, expiration)
            if let quote {
                context.string(1, quote.id)
                context.string(2, quote.sender.nonAD.description)
                context.message(3) { $0.string(1, quote.text) }
            }
            for mention in mentions { context.string(15, mention.nonAD.description) }
        }
    }

    static func key(chat: JID, id: String, fromMe: Bool, sender: JID?) -> ProtoWriter {
        ProtoWriter { key in
            key.string(1, chat.nonAD.description)
            key.bool(2, fromMe)
            key.string(3, id)
            if chat.isGroup, !fromMe, let sender { key.string(4, sender.nonAD.description) }
        }
    }

    public static func text(_ text: String, quote: Quote? = nil, mentions: [JID] = []) -> Data {
        ProtoWriter { message in
            if let context = context(quote: quote, mentions: mentions) {
                message.message(6) {
                    $0.string(1, text)
                    $0.message(17, context)
                }
            } else {
                message.string(1, text)
            }
        }.data
    }

    /// An emoji on a message; an empty one takes the reaction back.
    public static func reaction(_ emoji: String, chat: JID, id: String, fromMe: Bool, sender: JID?, at date: Date = Date()) -> Data {
        ProtoWriter { message in
            message.message(46) {
                $0.message(1, key(chat: chat, id: id, fromMe: fromMe, sender: sender))
                $0.string(2, emoji)
                $0.int(4, Int(date.timeIntervalSince1970 * 1000))
            }
        }.data
    }

    /// Deletes one of this account's messages for everyone.
    public static func revoke(chat: JID, id: String) -> Data {
        ProtoWriter { message in
            message.message(12) {
                $0.message(1, key(chat: chat, id: id, fromMe: true, sender: nil))
                $0.uint(2, UInt64(0))
            }
        }.data
    }

    public static func edit(chat: JID, id: String, text: String, at date: Date = Date()) -> Data {
        ProtoWriter { message in
            message.message(58) { wrapper in
                wrapper.message(1) { inner in
                    inner.message(12) {
                        $0.message(1, key(chat: chat, id: id, fromMe: true, sender: nil))
                        $0.uint(2, UInt64(14))
                        $0.message(14) { $0.string(1, text) }
                        $0.int(15, Int(date.timeIntervalSince1970 * 1000))
                    }
                }
            }
        }.data
    }

    /// An invitation to a group, for someone who cannot be added directly. The code comes from WhatsApp's refusal to add them.
    public static func groupInvite(group: JID, name: String, code: String, expiration: Int, caption: String? = nil) -> Data {
        ProtoWriter { message in
            message.message(28) {
                $0.string(1, group.nonAD.description)
                $0.string(2, code)
                $0.int(3, expiration)
                $0.string(4, name)
                $0.string(6, caption)
                $0.message(7, context(quote: nil, mentions: []))
            }
        }.data
    }

    /// A contact card: a name and phone numbers (digits with the country code). A number that is on WhatsApp opens a chat when tapped.
    public static func contact(name: String, phones: [String]) -> Data {
        ProtoWriter { message in
            message.message(4) {
                $0.string(1, name)
                $0.string(16, vcard(name: name, phones: phones))
                $0.message(17, context(quote: nil, mentions: []))
            }
        }.data
    }

    static func vcard(name: String, phones: [String]) -> String {
        func escaped(_ text: String) -> String {
            text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ";", with: "\\;").replacingOccurrences(of: ",", with: "\\,")
                .replacingOccurrences(of: "\n", with: " ")
        }
        var lines = ["BEGIN:VCARD", "VERSION:3.0", "N:;\(escaped(name));;;", "FN:\(escaped(name))"]
        for phone in phones {
            let digits = phone.filter(\.isNumber)
            if !digits.isEmpty { lines.append("TEL;type=CELL;waid=\(digits):+\(digits)") }
        }
        return (lines + ["END:VCARD"]).joined(separator: "\n")
    }

    /// The phone numbers of a contact card, as written in it.
    public static func phones(inVCard vcard: String) -> [String] {
        vcard.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.uppercased().hasPrefix("TEL"), let colon = line.lastIndex(of: ":") else { return nil }
            let number = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return number.isEmpty ? nil : number
        }
    }

    /// A poll. `selectable`: how many options one person may pick (0: any number). The secret is what votes are
    /// encrypted with: without it nobody's vote can be read.
    public static func poll(_ question: String, options: [String], selectable: Int = 1, secret: Data? = nil) -> Data {
        let secret = secret ?? Random.bytes(32)
        return ProtoWriter { message in
            message.message(35) { $0.bytes(3, secret) }
            message.message(49) { poll in
                poll.string(2, question)
                for option in options { poll.message(3) { $0.string(1, option) } }
                poll.uint(4, UInt64(max(0, min(selectable, options.count))))
                poll.message(5, context(quote: nil, mentions: []))
            }
        }.data
    }

    public static func location(latitude: Double, longitude: Double, name: String? = nil, address: String? = nil) -> Data {
        ProtoWriter { message in
            message.message(5) {
                $0.double(1, latitude)
                $0.double(2, longitude)
                $0.string(3, name)
                $0.string(4, address)
                $0.message(17, context(quote: nil, mentions: []))
            }
        }.data
    }

    /// A message for a file already uploaded (``WAClient/upload(_:kind:)``).
    public static func media(_ reference: MediaReference, caption: String? = nil, quote: Quote? = nil, mentions: [JID] = [], at date: Date = Date())
        -> Data
    {
        let context = context(quote: quote, mentions: mentions)
        let stamp = Int(date.timeIntervalSince1970)
        return ProtoWriter { message in
            switch reference.kind {
            case .image:
                message.message(3) {
                    $0.string(1, reference.url)
                    $0.string(2, reference.mimetype)
                    $0.string(3, caption)
                    $0.bytes(4, reference.fileSHA256)
                    $0.int(5, reference.fileLength)
                    $0.int(6, reference.height)
                    $0.int(7, reference.width)
                    $0.bytes(8, reference.mediaKey)
                    $0.bytes(9, reference.fileEncSHA256)
                    $0.string(11, reference.directPath)
                    $0.int(12, stamp)
                    $0.bytes(16, reference.thumbnail)
                    $0.message(17, context)
                }
            case .video:
                message.message(9) {
                    $0.string(1, reference.url)
                    $0.string(2, reference.mimetype)
                    $0.bytes(3, reference.fileSHA256)
                    $0.int(4, reference.fileLength)
                    $0.int(5, reference.seconds)
                    $0.bytes(6, reference.mediaKey)
                    $0.string(7, caption)
                    if reference.isGIF { $0.bool(8, true) }
                    $0.int(9, reference.height)
                    $0.int(10, reference.width)
                    $0.bytes(11, reference.fileEncSHA256)
                    $0.string(13, reference.directPath)
                    $0.int(14, stamp)
                    $0.bytes(16, reference.thumbnail)
                    $0.message(17, context)
                }
            case .audio:
                message.message(8) {
                    $0.string(1, reference.url)
                    $0.string(2, reference.mimetype)
                    $0.bytes(3, reference.fileSHA256)
                    $0.int(4, reference.fileLength)
                    $0.int(5, reference.seconds)
                    if reference.isVoiceNote { $0.bool(6, true) }
                    $0.bytes(7, reference.mediaKey)
                    $0.bytes(8, reference.fileEncSHA256)
                    $0.string(9, reference.directPath)
                    $0.int(10, stamp)
                    $0.message(17, context)
                }
            case .document:
                message.message(7) {
                    $0.string(1, reference.url)
                    $0.string(2, reference.mimetype)
                    $0.string(3, reference.fileName)
                    $0.bytes(4, reference.fileSHA256)
                    $0.int(5, reference.fileLength)
                    $0.bytes(7, reference.mediaKey)
                    $0.string(8, reference.fileName)
                    $0.bytes(9, reference.fileEncSHA256)
                    $0.string(10, reference.directPath)
                    $0.int(11, stamp)
                    $0.message(17, context)
                    $0.string(20, caption)
                }
            case .sticker:
                message.message(26) {
                    $0.string(1, reference.url)
                    $0.bytes(2, reference.fileSHA256)
                    $0.bytes(3, reference.fileEncSHA256)
                    $0.bytes(4, reference.mediaKey)
                    $0.string(5, reference.mimetype)
                    $0.string(8, reference.directPath)
                    $0.int(9, reference.fileLength)
                    $0.int(10, stamp)
                    $0.message(17, context)
                }
            }
        }.data
    }
}

/// Votes on a poll are encrypted with a key made from the poll's secret, its id, who made it and who votes.
public enum PollVote {
    static func key(secret: Data, pollID: String, creator: JID, voter: JID) -> (key: Data, additional: Data) {
        let voterText = voter.nonAD.description
        let info = Data((pollID + creator.nonAD.description + voterText + "Poll Vote").utf8)
        return (Hash.hkdf(secret, info: info, length: 32), Data((pollID + "\u{0}" + voterText).utf8))
    }

    /// The options a vote picks, each as the SHA-256 of its text (``optionHash(_:)``). Nil when the key does not fit.
    public static func open(_ payload: Data, iv: Data, secret: Data, pollID: String, creator: JID, voter: JID) -> [Data]? {
        let (key, additional) = key(secret: secret, pollID: pollID, creator: creator, voter: voter)
        guard let plain = try? AESGCM.open(payload, key: key, nonce: iv, additional: additional), let vote = try? ProtoMessage(plain) else { return nil }
        return vote.allBytes(1)
    }

    static func seal(_ options: [String], iv: Data, secret: Data, pollID: String, creator: JID, voter: JID) throws -> Data {
        let (key, additional) = key(secret: secret, pollID: pollID, creator: creator, voter: voter)
        let plain = ProtoWriter { vote in for option in options { vote.bytes(1, optionHash(option)) } }.data
        return try AESGCM.seal(plain, key: key, nonce: iv, additional: additional)
    }

    public static func optionHash(_ option: String) -> Data { Hash.sha256(Data(option.utf8)) }
}
