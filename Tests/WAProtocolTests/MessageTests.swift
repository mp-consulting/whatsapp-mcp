import Foundation
import Testing

@testable import WAProtocol

@Suite struct MessageTests {
    let chat = JID(user: "33600000001", server: JID.userServer)

    @Test func textAndQuote() throws {
        let plain = MessageContent(try ProtoMessage(MessageBuilder.text("hello")))
        #expect(plain.kind == .text)
        #expect(plain.text == "hello")
        let quote = MessageBuilder.Quote(id: "ABC", sender: chat, text: "before")
        let data = MessageBuilder.text("answer", quote: quote, mentions: [chat])
        let content = MessageContent(try ProtoMessage(data))
        #expect(content.text == "answer")
        #expect(content.quotedID == "ABC")
        #expect(content.quotedSender == chat)
        #expect(content.mentions == [chat])
        #expect(MessageContent.stanzaType(try ProtoMessage(data)) == "text")
    }

    @Test func reactionEditRevoke() throws {
        let reaction = try ProtoMessage(MessageBuilder.reaction("👍", chat: chat, id: "M1", fromMe: false, sender: chat))
        #expect(MessageContent(reaction).kind == .reaction)
        #expect(MessageContent(reaction).targetID == "M1")
        #expect(MessageContent.stanzaType(reaction) == "reaction")
        #expect(MessageContent.editAttribute(reaction) == nil)
        let removed = try ProtoMessage(MessageBuilder.reaction("", chat: chat, id: "M1", fromMe: false, sender: chat))
        #expect(MessageContent.editAttribute(removed) == "7")

        let edit = try ProtoMessage(MessageBuilder.edit(chat: chat, id: "M2", text: "fixed"))
        #expect(MessageContent(edit).kind == .edit)
        #expect(MessageContent(edit).text == "fixed")
        #expect(MessageContent(edit).targetID == "M2")
        #expect(MessageContent.editAttribute(edit) == "1")

        let revoke = try ProtoMessage(MessageBuilder.revoke(chat: chat, id: "M3"))
        #expect(MessageContent(revoke).kind == .revoke)
        #expect(MessageContent.editAttribute(revoke) == "7")
    }

    /// Found on live accounts: without this marking WhatsApp acknowledges a reaction and delivers it to nobody.
    @Test func whatChangesAnOlderMessageHidesItsDecryptFailure() throws {
        let hidden = [
            MessageBuilder.reaction("👍", chat: chat, id: "M1", fromMe: false, sender: chat), MessageBuilder.reaction("", chat: chat, id: "M1", fromMe: true, sender: nil),
            MessageBuilder.edit(chat: chat, id: "M2", text: "fixed"), MessageBuilder.revoke(chat: chat, id: "M3"),
            ProtoWriter { $0.message(50) { $0.string(1, "vote") } }.data,
        ]
        for data in hidden {
            let message = try ProtoMessage(data)
            #expect(MessageContent.hidesDecryptFailure(message))
            // On every kind of part: to a person, to a group, the first message of a session, a resend.
            for type in ["msg", "pkmsg", "skmsg"] {
                #expect(MessageContent.encAttributes(type: type, for: message)["decrypt-fail"] == "hide")
            }
            #expect(MessageContent.encAttributes(type: "msg", for: message, count: 2)["decrypt-fail"] == "hide")
        }
        let text = try ProtoMessage(MessageBuilder.text("Bonjour"))
        #expect(!MessageContent.hidesDecryptFailure(text))
        let plain = MessageContent.encAttributes(type: "msg", for: text)
        #expect(plain["decrypt-fail"] == nil)
        #expect(plain["v"] == "2")
        #expect(plain["type"] == "msg")
        #expect(MessageContent.encAttributes(type: "msg", for: text, count: 3)["count"] == .int(3))
    }

    @Test func mediaAndLocation() throws {
        var reference = MediaReference(kind: .document)
        reference.mimetype = "application/pdf"
        reference.fileName = "invoice.pdf"
        reference.fileLength = 1234
        reference.mediaKey = Data(repeating: 7, count: 32)
        reference.directPath = "/v/t62/abc?ccb=1"
        let message = try ProtoMessage(MessageBuilder.media(reference, caption: "here"))
        let content = MessageContent(message)
        #expect(content.kind == .document)
        #expect(content.text == "here")
        #expect(content.media?.fileName == "invoice.pdf")
        #expect(content.media?.mediaKey == reference.mediaKey)
        #expect(content.media?.directPath == reference.directPath)
        #expect(MessageContent.stanzaType(message) == "media")
        #expect(MessageContent.mediaType(message) == "document")

        let place = MessageContent(try ProtoMessage(MessageBuilder.location(latitude: 48.85, longitude: 2.35, name: "Paris")))
        #expect(place.kind == .location)
        #expect(place.latitude == 48.85)
        #expect(place.longitude == 2.35)
        #expect(place.text == "Paris")
    }

    @Test func wrappersComeOff() throws {
        let inner = MessageBuilder.text("secret")
        let ephemeral = ProtoWriter { $0.message(40) { $0.bytes(1, inner) } }.data
        let sent = ProtoWriter { writer in
            writer.message(31) {
                $0.string(1, "33600000001@s.whatsapp.net")
                $0.bytes(2, ephemeral)
            }
        }.data
        #expect(MessageContent(try ProtoMessage(sent)).text == "secret")
        let once = ProtoWriter { $0.message(55) { $0.bytes(1, inner) } }.data
        #expect(MessageContent(try ProtoMessage(once)).isViewOnce)
    }

    @Test func padding() throws {
        let data = Data("some message".utf8)
        for _ in 0..<50 { #expect(try WAClient.unpad(WAClient.pad(data)) == data) }
        #expect(throws: (any Error).self) { try WAClient.unpad(Data([1, 2, 0])) }
        #expect(throws: (any Error).self) { try WAClient.unpad(Data([9, 9])) }
    }

    @Test func mediaEncryption() throws {
        let keys = MediaKeys(mediaKey: Data(repeating: 3, count: 32), info: MediaReference.Kind.image.keyInfo)
        let file = Data((0..<1000).map { UInt8($0 % 251) })
        let sealed = try keys.seal(file)
        #expect(sealed.count == 1008 + 10)
        #expect(try keys.open(sealed) == file)
        var broken = sealed
        broken[5] ^= 1
        #expect(throws: (any Error).self) { try keys.open(broken) }
    }

    @Test func participantHash() {
        let one = JID(user: "111", server: JID.userServer, device: 2)
        let two = JID(user: "222", server: JID.lidServer)
        let hash = WAClient.participantHash([one, two])
        #expect(hash.hasPrefix("2:"))
        #expect(hash.count == 10)
        #expect(hash == WAClient.participantHash([two, one]))
    }

    @Test func keyBundleFromNodes() {
        let key = KeyPair()
        let signed = SignedPreKey(id: 7, signedBy: key)
        let user = Node("user", [:], [
            Node("registration", [:], Data.bigEndian(UInt32(4242))), Node("identity", [:], key.publicKey),
            WAClient.keyNode(id: 99, publicKey: KeyPair().publicKey), WAClient.keyNode(signed),
        ])
        let bundle = WAClient.bundle(in: user)
        #expect(bundle?.registrationID == 4242)
        #expect(bundle?.preKeyID == 99)
        #expect(bundle?.signedPreKeyID == 7)
        #expect(bundle?.signedPreKeySignature == signed.signature)
    }

    @Test func aContactCardReadsBackWithItsNumbers() throws {
        let content = MessageContent(try ProtoMessage(MessageBuilder.contact(name: "Dupont; Jean", phones: ["+33 6 00 00 00 01", "442079460000"])))
        #expect(content.kind == .contact)
        #expect(content.text == "Dupont; Jean")
        let card = try #require(content.vcards.first)
        #expect(card.contains("FN:Dupont\\; Jean"))
        #expect(card.contains("TEL;type=CELL;waid=33600000001:+33600000001"))
        #expect(MessageBuilder.phones(inVCard: card) == ["+33600000001", "+442079460000"])
        #expect(MessageBuilder.phones(inVCard: "BEGIN:VCARD\r\nTEL;TYPE=HOME: 01 23 45 \r\nEND:VCARD") == ["01 23 45"])
    }

    @Test func anInvitationLinkGivesItsCode() {
        #expect(WAClient.inviteCode("https://chat.whatsapp.com/AbCdEfGhIjKlMnOpQrStUv?mode=x") == "AbCdEfGhIjKlMnOpQrStUv")
        #expect(WAClient.inviteCode(" chat.whatsapp.com/AbCdEfGhIjKlMnOpQrStUv ") == "AbCdEfGhIjKlMnOpQrStUv")
        #expect(WAClient.inviteCode("AbCdEfGhIjKlMnOpQrStUv") == "AbCdEfGhIjKlMnOpQrStUv")
        #expect(WAClient.inviteCode("https://example.com/AbCdEfGhIjKlMnOpQrStUv") == nil)
        #expect(WAClient.inviteCode("short") == nil)
    }

    @Test func aRefusedAddCarriesWhatAnInvitationNeeds() throws {
        let reply = Node("iq", [:], [Node("add", [:], [
            Node("participant", ["jid": "33600000001@s.whatsapp.net", "error": "403"], [Node("add_request", ["code": "XYZ", "expiration": "1790000000"])]),
            Node("participant", ["jid": "33600000002@s.whatsapp.net", "error": "200"]),
        ])])
        let results = WAClient.memberResults(in: reply, change: .add)
        #expect(results.map(\.error) == [403, nil])
        #expect(results[0].inviteCode == "XYZ")
        #expect(results[0].inviteExpiration == 1_790_000_000)
        let invitation = MessageContent(try ProtoMessage(MessageBuilder.groupInvite(group: try #require(JID("120363000000000001@g.us")), name: "Famille", code: "XYZ", expiration: 1_790_000_000)))
        #expect(invitation.kind == .text)
        #expect(invitation.text?.contains("Famille") == true)
    }

    @Test func aProfilePictureIsOnlyFetchedFromWhatsApp() {
        func reply(_ attrs: [String: Node.Attr]) -> Node { Node("iq", [:], [Node("picture", attrs)]) }
        #expect(WAClient.pictureURL(in: reply(["url": "https://pps.whatsapp.net/v/t61/1.jpg?oh=a"]))?.host == "pps.whatsapp.net")
        #expect(WAClient.pictureURL(in: reply(["url": "https://example.com/1.jpg"])) == nil)
        #expect(WAClient.pictureURL(in: reply(["url": "https://evilwhatsapp.net/1.jpg"])) == nil)
        #expect(WAClient.pictureURL(in: reply(["url": "http://pps.whatsapp.net/1.jpg"])) == nil)
        #expect(WAClient.pictureURL(in: reply(["status": "204"])) == nil)
    }

    @Test func anIncomingCallIsRead() throws {
        let node = Node("call", ["from": "100000000000002@lid", "t": "1780000000", "id": "x"], [
            Node("offer", ["call-id": "ABC", "call-creator": "100000000000002@lid", "caller_pn": "33600000001@s.whatsapp.net"], [Node("audio"), Node("video")])
        ])
        let call = try #require(WAClient.call(from: node))
        #expect(call.id == "ABC")
        #expect(call.from.description == "33600000001@s.whatsapp.net")
        #expect(call.isVideo)
        #expect(call.date == Date(timeIntervalSince1970: 1_780_000_000))
        #expect(WAClient.call(from: Node("call", ["from": "100000000000002@lid"], [Node("terminate", ["call-id": "ABC"])])) == nil)
    }

    @Test func followedChannelsAndTheirPostsAreRead() throws {
        let json = #"{"xwa2_newsletter_subscribed":[{"id":"120363000000000009@newsletter","thread_metadata":{"name":{"text":"Mairie"},"description":{"text":"Infos"},"subscribers_count":"1200"},"viewer_metadata":{"mute":"ON","role":"SUBSCRIBER"}},{"id":"nope"}]}"#
        let data = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let channels = WAClient.channels(in: data)
        #expect(channels.count == 1)
        #expect(channels.first?.name == "Mairie")
        #expect(channels.first?.followers == 1200)
        #expect(channels.first?.isMuted == true)
        let reply = Node("iq", [:], [Node("messages", [:], [
            Node("message", ["id": "B", "server_id": "102", "t": "1780000100"], [Node("plaintext", [:], MessageBuilder.text("Marché samedi")), Node("views_count", ["count": "40"])]),
            Node("message", ["id": "A", "server_id": "101", "t": "1780000000"], [Node("plaintext", [:], MessageBuilder.text("Bonjour"))]),
            Node("message", ["id": "C", "server_id": "103", "t": "1780000200"]),
        ])])
        let posts = WAClient.channelMessages(in: reply)
        #expect(posts.map(\.id) == ["A", "B"])
        #expect(posts.last?.content.text == "Marché samedi")
        #expect(posts.last?.views == 40)
    }

    @Test func aPollsStanzaSaysItIsANewPoll() throws {
        let poll = try ProtoMessage(MessageBuilder.poll("Quel jour ?", options: ["Samedi", "Dimanche"]))
        #expect(MessageContent.stanzaType(poll) == "poll")
        #expect(MessageContent.pollType(poll) == "creation")
        #expect(MessageContent.pollType(try ProtoMessage(MessageBuilder.text("x"))) == nil)
    }
}
