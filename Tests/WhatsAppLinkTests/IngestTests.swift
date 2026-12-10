import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import WAProtocol
import WhatsAppStore

@testable import WhatsAppLink

@Suite struct IngestTests {
    let anna = "33600000001@s.whatsapp.net"
    let ben = "33600000002@s.whatsapp.net"
    let hidden = "100000000000002@lid"
    let family = "120363000000000001@g.us"
    let chats: ChatStore
    let session: SessionStore
    let start = Date(timeIntervalSince1970: 1_780_000_000)

    init() throws {
        let folder = NSTemporaryDirectory() + "wa-ingest-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        chats = try ChatStore(path: folder + "/chats.sqlite", readOnly: false)
        session = try SessionStore(path: folder + "/session.sqlite")
        let chats = self.chats
        session.onNewMapping = { lid, phone in try? chats.write { try $0.mergeAddress(lid.description, into: phone.description) } }
    }

    var ingest: Ingest { Ingest(chats: chats, session: session, own: "33699999999@s.whatsapp.net") }

    func jid(_ text: String) throws -> JID { try #require(JID(text)) }

    func message(_ chat: String, _ id: String, at date: Date) throws {
        try chats.write { try $0.saveMessage(MessageRecord(chat: chat, id: id, sender: chat, isFromMe: false, date: date, kind: "text", text: "x"), live: true) }
    }

    @Test func addressBookNamesAreStoredUnderTheNumber() throws {
        // Ben wrote from his hidden id before anything said which number it is.
        try message(hidden, "B1", at: start)
        try chats.write { try $0.upsertContact(hidden, pushName: "benny") }
        try ingest.synced([
            .contact(SyncedContact(jid: try jid(anna), fullName: "Anna Müller", firstName: "Anna")),
            .contact(SyncedContact(jid: try jid(ben), otherJID: try jid(hidden), fullName: "  ", firstName: "Ben")),
        ])
        #expect(chats.contactName(anna) == "Anna Müller")
        // An empty full name falls back to the first name; the hidden id's chat moved under the number.
        #expect(chats.contactName(ben) == "Ben")
        #expect(try session.phone(forLID: try jid(hidden))?.description == ben)
        #expect(try chats.chat(hidden) == nil)
        #expect(try chats.message(chat: ben, id: "B1") != nil)
        #expect(try chats.contacts(matching: "benny", limit: 5).first?.jid == ben)

        // Deleted from the address book: the saved name goes, the name he chose stays.
        try ingest.synced([.contact(SyncedContact(jid: try jid(hidden)))])
        #expect(chats.contactName(ben) == "benny")
        // A removal for someone never seen leaves nothing behind.
        let before = try chats.contacts(limit: 100).count
        try ingest.synced([.contact(SyncedContact(jid: try jid("33600000077@s.whatsapp.net")))])
        #expect(try chats.contacts(limit: 100).count == before)
    }

    @Test func flagsOnlyTouchChatsThatExist() throws {
        try message(anna, "A1", at: start)
        try message(family, "F1", at: start)
        try ingest.synced([
            .archived(chat: try jid(anna), true), .pinned(chat: try jid(family), true), .muted(chat: try jid(family), until: .distantFuture),
            .muted(chat: try jid(anna), until: start.addingTimeInterval(3600)), .archived(chat: try jid(ben), true),
        ])
        let direct = try #require(try chats.chat(anna))
        let group = try #require(try chats.chat(family))
        #expect(direct.isArchived)
        #expect(!direct.isPinned)
        #expect(direct.mutedUntil == start.addingTimeInterval(3600))
        #expect(group.isPinned)
        #expect((group.mutedUntil ?? .distantPast) > Date().addingTimeInterval(86_400 * 3650))
        #expect(try chats.chat(ben) == nil)

        try ingest.synced([.archived(chat: try jid(anna), false), .pinned(chat: try jid(family), false), .muted(chat: try jid(family), until: nil)])
        #expect(try chats.chat(anna)?.isArchived == false)
        #expect(try chats.chat(family)?.isPinned == false)
        #expect(try chats.chat(family)?.mutedUntil == nil)
    }

    @Test func aReadMarkOlderThanTheLastMessageIsIgnored() throws {
        try message(anna, "A1", at: start)
        try message(anna, "A2", at: start.addingTimeInterval(600))
        #expect(try chats.chat(anna)?.unread == 2)
        try ingest.synced([.read(chat: try jid(anna), true, at: start.addingTimeInterval(60))])
        #expect(try chats.chat(anna)?.unread == 2)
        try ingest.synced([.read(chat: try jid(anna), true, at: start.addingTimeInterval(900))])
        #expect(try chats.chat(anna)?.unread == 0)
        // Marked unread by hand: it shows as waiting again.
        try ingest.synced([.read(chat: try jid(anna), false, at: start.addingTimeInterval(1000))])
        #expect(try chats.chat(anna)?.unread == 1)
    }

    @Test func theSessionStoreKeepsCollectionState() throws {
        let name = "regular_low"
        let index = Data(repeating: 1, count: 32)
        #expect(try session.appState(collection: name) == nil)
        try session.saveAppState(
            collection: name, state: AppStateHash(version: 3, hash: Data(repeating: 5, count: 128)), filed: [index: .some(Data([1, 2]))], replacing: false)
        #expect(try session.appState(collection: name) == AppStateHash(version: 3, hash: Data(repeating: 5, count: 128)))
        #expect(try session.appStateValueMAC(collection: name, index: index) == Data([1, 2]))
        #expect(try session.appStateValueMAC(collection: "regular_high", index: index) == nil)
        try session.saveAppState(collection: name, state: AppStateHash(version: 4), filed: [index: Data?.none], replacing: false)
        #expect(try session.appStateValueMAC(collection: name, index: index) == nil)
        try session.saveAppState(collection: name, state: AppStateHash(version: 5), filed: [index: .some(Data([3]))], replacing: false)
        try session.saveAppState(collection: name, state: AppStateHash(version: 9), filed: [:], replacing: true)
        #expect(try session.appStateValueMAC(collection: name, index: index) == nil)
        #expect(try session.appState(collection: name)?.version == 9)

        let asked = Date(timeIntervalSince1970: 1_780_000_000)
        #expect(try session.appStateKeyAsked(id: Data([7])) == nil)
        try session.saveAppStateKeyAsked(id: Data([7]), at: asked)
        #expect(try session.appStateKeyAsked(id: Data([7])) == asked)
        try session.resetAppState(collection: name)
        #expect(try session.appState(collection: name) == nil)
        try session.reset()
        #expect(try session.appStateKeyAsked(id: Data([7])) == nil)
    }

    @Test func aChatDeletedOnThePhoneGoesHereToo() throws {
        try message(anna, "A1", at: start)
        try message(anna, "A2", at: start.addingTimeInterval(100))
        try chats.write { try $0.applyReaction(chat: self.anna, messageID: "A1", sender: self.anna, emoji: "👍", date: self.start) }
        // A deletion that does not know about the second message leaves it, and the chat.
        try ingest.synced([.deleted(chat: try jid(anna), through: start.addingTimeInterval(50))])
        #expect(try chats.message(chat: anna, id: "A1") == nil)
        #expect(try chats.message(chat: anna, id: "A2") != nil)
        #expect(try chats.chat(anna) != nil)
        try ingest.synced([.deleted(chat: try jid(anna), through: start.addingTimeInterval(100))])
        #expect(try chats.chat(anna) == nil)
        #expect(try chats.counts().messages == 0)

        // A group this number is still in keeps its row; one it left goes with what was known of it.
        let me = "33699999999@s.whatsapp.net"
        let gone = "120363000000000002@g.us"
        try chats.write {
            try $0.saveGroup(self.family, subject: "Famille", topic: nil, owner: nil, created: nil, isAnnouncement: false, members: [(me, true), (self.anna, false)])
            try $0.saveGroup(gone, subject: "Ancien", topic: nil, owner: nil, created: nil, isAnnouncement: false, members: [(self.anna, true)])
        }
        try message(family, "G1", at: start)
        try message(gone, "G2", at: start)
        try ingest.synced([.deleted(chat: try jid(family), through: start), .deleted(chat: try jid(gone), through: start)])
        #expect(try chats.group(family) != nil)
        #expect(try chats.group(gone) == nil)
        #expect(try chats.chat(gone) == nil)
        #expect(try chats.counts().messages == 0)

        // An old deletion read again does not take a chat that came back since.
        try message(anna, "A3", at: start.addingTimeInterval(500))
        try chats.write { try $0.deleteChat(self.anna, through: self.start.addingTimeInterval(500)) }
        try chats.write { try $0.upsertChat(self.anna, kind: .direct, name: nil, lastMessageAt: self.start.addingTimeInterval(900)) }
        try ingest.synced([.deleted(chat: try jid(anna), through: start.addingTimeInterval(100))])
        #expect(try chats.chat(anna) != nil)
    }

    @Test func starsClearedChatsAndMessagesDeletedForMeFollowThePhone() throws {
        try message(anna, "A1", at: start)
        try message(anna, "A2", at: start.addingTimeInterval(10))
        try message(anna, "A3", at: start.addingTimeInterval(20))
        try ingest.synced([.starred(chat: try jid(anna), id: "A1", true)])
        #expect(try chats.message(chat: anna, id: "A1")?.isStarred == true)
        try ingest.synced([.messageDeleted(chat: try jid(anna), id: "A2")])
        #expect(try chats.message(chat: anna, id: "A2") == nil)
        // Emptied with "keep starred": the star survives; then without.
        try ingest.synced([.cleared(chat: try jid(anna), through: start.addingTimeInterval(20), keepStarred: true)])
        #expect(try chats.message(chat: anna, id: "A1") != nil)
        #expect(try chats.message(chat: anna, id: "A3") == nil)
        try ingest.synced([.starred(chat: try jid(anna), id: "A1", false), .cleared(chat: try jid(anna), through: start.addingTimeInterval(20), keepStarred: false)])
        #expect(try chats.counts().messages == 0)
        #expect(try chats.chat(anna) != nil)
    }

    @Test func votesAreReadWhoeverIsNamedByNumberOrHiddenID() throws {
        let secret = Data(repeating: 7, count: 32)
        let poll = MessageContent(try ProtoMessage(MessageBuilder.poll("Quand ?", options: ["Samedi", "Dimanche"], selectable: 1, secret: secret)))
        #expect(poll.kind == .poll)
        #expect(poll.messageSecret == secret)
        #expect(poll.pollSelectable == 1)
        let me = "33699999999@s.whatsapp.net"
        try chats.write { try self.ingest.apply($0, chat: self.family, id: "P1", sender: me, fromMe: true, date: self.start, content: poll, status: .sent, live: true) }
        #expect(try chats.poll(chat: family, id: "P1")?.options.map(\.name) == ["Samedi", "Dimanche"])

        // Ben is known by number here, and votes under his hidden id.
        try session.saveLIDMapping(lid: try jid(hidden), phone: try jid(ben))
        func vote(_ options: [String], from voter: String, filedAs sender: String, at date: Date) throws {
            let iv = Data(repeating: 9, count: 12)
            let sealed = try PollVote.seal(options, iv: iv, secret: secret, pollID: "P1", creator: try jid(me), voter: try jid(voter))
            let message = ProtoWriter { message in
                message.message(50) {
                    $0.message(1, MessageBuilder.key(chat: try! self.jid(self.family), id: "P1", fromMe: false, sender: try! self.jid(me)))
                    $0.message(2) {
                        $0.bytes(1, sealed)
                        $0.bytes(2, iv)
                    }
                }
            }.data
            let content = MessageContent(try ProtoMessage(message))
            #expect(content.kind == .pollVote)
            try chats.write { try self.ingest.apply($0, chat: self.family, id: UUID().uuidString, sender: sender, fromMe: false, date: date, content: content, status: nil, live: true) }
        }
        try vote(["Dimanche"], from: hidden, filedAs: ben, at: start.addingTimeInterval(10))
        try vote(["Samedi"], from: anna, filedAs: anna, at: start.addingTimeInterval(20))
        var read = try #require(try chats.poll(chat: family, id: "P1"))
        #expect(read.options.map(\.voters) == [[anna], [ben]])
        #expect(read.canReadVotes)
        // Ben changes his mind; an older vote arriving late changes nothing; Anna takes hers back.
        try vote(["Samedi"], from: hidden, filedAs: ben, at: start.addingTimeInterval(30))
        try vote(["Dimanche"], from: hidden, filedAs: ben, at: start.addingTimeInterval(15))
        try vote([], from: anna, filedAs: anna, at: start.addingTimeInterval(40))
        read = try #require(try chats.poll(chat: family, id: "P1"))
        #expect(read.options.map(\.voters) == [[ben], []])
        // A vote sealed for someone else's poll opens nothing.
        #expect(PollVote.open(Data(repeating: 0, count: 40), iv: Data(repeating: 9, count: 12), secret: secret, pollID: "P1", creator: try jid(me), voter: try jid(anna)) == nil)
        // The poll goes with its message.
        try chats.write { try $0.deleteMessage(chat: self.family, id: "P1") }
        #expect(try chats.poll(chat: family, id: "P1") == nil)
    }

    @Test func disappearingAndViewOnceMessagesAreRespected() throws {
        // A message built for a chat with a one-day timer carries it, whatever its kind.
        let text = MessageBuilder.disappearing(after: 86_400) { MessageBuilder.text("à demain") }
        let poll = MessageBuilder.disappearing(after: 86_400) { MessageBuilder.poll("Q", options: ["A", "B"]) }
        #expect(MessageContent(try ProtoMessage(text)).expiration == 86_400)
        #expect(MessageContent(try ProtoMessage(poll)).expiration == 86_400)
        #expect(MessageContent(try ProtoMessage(MessageBuilder.text("sans"))).expiration == nil)

        let now = Date()
        func receive(_ id: String, _ raw: Data, at date: Date) throws {
            let content = MessageContent(try ProtoMessage(raw))
            try chats.write { try self.ingest.apply($0, chat: self.anna, id: id, sender: self.anna, fromMe: false, date: date, content: content, status: nil, live: true) }
        }
        try receive("E1", text, at: now.addingTimeInterval(-90_000))
        try receive("E2", text, at: now)
        #expect(chats.ephemeral(anna) == 86_400)
        #expect(try chats.message(chat: anna, id: "E2")?.expiresAt != nil)
        // The first one's day is over.
        try chats.write { try $0.purgeExpired(now: now) }
        #expect(try chats.message(chat: anna, id: "E1") == nil)
        #expect(try chats.message(chat: anna, id: "E2") != nil)
        // A message without a timer: the chat's timer is off again.
        try receive("E3", MessageBuilder.text("plus de minuteur"), at: now)
        #expect(chats.ephemeral(anna) == 0)

        // A photo to be seen once: that it came is kept, not what it shows.
        var reference = MediaReference(kind: .image)
        reference.mimetype = "image/jpeg"
        reference.mediaKey = Data(repeating: 1, count: 32)
        reference.directPath = "/v/once"
        let photo = MessageBuilder.media(reference, caption: "secret")
        let once = ProtoWriter { $0.message(55) { $0.bytes(1, photo) } }.data
        try receive("V1", once, at: now)
        let stored = try #require(try chats.message(chat: anna, id: "V1"))
        #expect(stored.isViewOnce)
        #expect(stored.kind == "image")
        #expect(stored.text == nil)
        #expect(try chats.mediaReference(chat: anna, id: "V1") == nil)
    }

    @Test func whatAFileSaysIsKeptWithItsMessageAndFound() throws {
        try chats.write {
            var photo = MessageRecord(chat: self.anna, id: "I1", sender: self.anna, isFromMe: false, date: self.start, kind: "image", text: "le menu")
            photo.attachment = Attachment(kind: "image", mimetype: "image/jpeg", fileName: nil, size: 10, seconds: nil, isVoiceNote: false, localPath: nil)
            try $0.saveMessage(photo, live: true)
            try $0.saveMediaText(chat: self.anna, id: "I1", kind: "image", language: nil, text: "Blanquette de veau 18 €")
            // Asked twice: kept once.
            try $0.saveMediaText(chat: self.anna, id: "I1", kind: "image", language: nil, text: "autre")
        }
        let stored = try #require(try chats.message(chat: anna, id: "I1"))
        #expect(stored.text == "le menu\n\nBlanquette de veau 18 €")
        #expect(stored.textSource == "image")
        #expect(try chats.mediaText(chat: anna, id: "I1")?.text == "Blanquette de veau 18 €")
        var query = MessageQuery()
        query.text = "blanquette"
        #expect(try chats.messages(query).map(\.id) == ["I1"])
        // Heard again in another language: the earlier text gives way, the caption stays.
        try chats.write { try $0.saveMediaText(chat: self.anna, id: "I1", kind: "image", language: "pt-PT", text: "Vitela 18 €", replace: true) }
        #expect(try chats.message(chat: anna, id: "I1")?.text == "le menu\n\nVitela 18 €")
        #expect(try chats.messages(query).isEmpty)
        try chats.write { try $0.deleteMessage(chat: self.anna, id: "I1") }
        #expect(try chats.mediaText(chat: anna, id: "I1") == nil)
    }

    @Test func textIsReadInAPicture() throws {
        let size = CGSize(width: 900, height: 240)
        let context = try #require(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: "Rendez-vous samedi 10h", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 64, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ]))
        context.textPosition = CGPoint(x: 40, y: 90)
        CTLineDraw(line, context)
        let text = try MediaText.text(inImage: try #require(context.makeImage()))
        #expect(text.lowercased().contains("samedi"))
    }

    @Test func statusUpdatesAreKeptADayAndStayOutOfTheChats() throws {
        func post(_ id: String, _ text: String, at date: Date, fromMe: Bool = false) throws -> IncomingMessage {
            let raw = MessageBuilder.text(text)
            return IncomingMessage(
                id: id, chat: .statusBroadcast, sender: try jid(anna), isFromMe: fromMe, timestamp: date, pushName: nil,
                content: MessageContent(try ProtoMessage(raw)), raw: raw)
        }
        let now = Date()
        try ingest.live(try post("S1", "En vacances à Lisbonne", at: now.addingTimeInterval(-3600)))
        try ingest.live(try post("S2", "hier", at: now.addingTimeInterval(-30 * 3600)))
        try ingest.live(try post("S3", "le mien", at: now, fromMe: true))
        var query = MessageQuery()
        query.chat = "status@broadcast"
        let kept = try chats.messages(query)
        #expect(kept.map(\.id) == ["S1"])
        #expect(kept.first?.sender == anna)
        #expect(try #require(kept.first?.expiresAt) > now.addingTimeInterval(22 * 3600))
        // Not a chat, not unread, not in a search across chats.
        #expect(try chats.chats().isEmpty)
        var search = MessageQuery()
        search.text = "Lisbonne"
        #expect(try chats.messages(search).isEmpty)
        #expect(try chats.write { try $0.purgeExpired(now: now.addingTimeInterval(24 * 3600)) }.isEmpty)
        #expect(try chats.messages(query).isEmpty)
    }

    @Test func whatIsKeptBesideAChatFollowsItWhenAddressesMerge() throws {
        try chats.write {
            var poll = MessageRecord(chat: self.hidden, id: "P1", sender: self.hidden, isFromMe: false, date: self.start, kind: "poll", text: "Quel jour ?")
            poll.expiresAt = self.start.addingTimeInterval(3600)
            try $0.saveMessage(poll, live: true)
            try $0.savePoll(chat: self.hidden, id: "P1", secret: Data(repeating: 1, count: 32), selectable: 1, options: ["Samedi", "Dimanche"])
            try $0.saveVote(chat: self.hidden, pollID: "P1", voter: self.hidden, options: ["Samedi"], date: self.start)
            try $0.setEphemeral(self.hidden, seconds: 3600)
            try $0.mergeAddress(self.hidden, into: self.anna)
        }
        #expect(chats.ephemeral(anna) == 3600)
        let poll = try #require(try chats.poll(chat: anna, id: "P1"))
        #expect(poll.canReadVotes)
        #expect(poll.options.first?.voters == [anna])
        #expect(try chats.message(chat: anna, id: "P1")?.expiresAt != nil)
        #expect(try chats.write { try $0.purgeExpired(now: self.start.addingTimeInterval(7200)) }.isEmpty)
        #expect(try chats.message(chat: anna, id: "P1") == nil)
    }

    @Test func aGroupKnowsItsCommunity() throws {
        let community = "120363000000000050@g.us"
        var parent = GroupInfo(jid: try jid(community), name: "Résidence", participants: [])
        parent.isCommunity = true
        var child = GroupInfo(jid: try jid(family), name: "Jardin", participants: [])
        child.community = try jid(community)
        try ingest.group(parent)
        try ingest.group(child)
        #expect(try chats.group(family)?.community == community)
        let stored = try #require(try chats.group(community))
        #expect(stored.isCommunity)
        #expect(stored.communityGroups == [family])
        child.community = nil
        try ingest.group(child)
        #expect(try chats.group(family)?.community == nil)
        let reply = Node("iq", [:], [Node("sub_groups", [:], [Node("group", ["id": "120363000000000051", "subject": "Annonces"], [Node("default_sub_group")]), Node("group", ["id": "120363000000000052@g.us", "subject": "Jardin"])])])
        let listed = WAClient.communityGroups(in: reply)
        #expect(listed.map(\.jid.description) == ["120363000000000051@g.us", "120363000000000052@g.us"])
        #expect(listed.map(\.isAnnouncements) == [true, false])
    }

    @Test func aCallThatRangIsListed() throws {
        try ingest.synced([.contact(SyncedContact(jid: try jid(anna), fullName: "Anna Martin"))])
        let call = IncomingCall(id: "C1", from: try jid(anna), date: start, isVideo: true, group: nil)
        try ingest.call(call)
        try ingest.call(call)
        let calls = try chats.calls()
        #expect(calls.count == 1)
        #expect(calls.first?.chat == anna)
        #expect(calls.first?.name == "Anna Martin")
        #expect(calls.first?.isVideo == true)
    }

    @Test func theNewestKeyIsKeptAcrossSaves() throws {
        try session.saveAppStateKey(id: Data([0, 1, 0, 0, 0, 3]), key: Data([3]), date: nil)
        try session.saveAppStateKey(id: Data([0, 9, 0, 0, 0, 2]), key: Data([2]), date: nil)
        #expect(try session.latestAppStateKeyID() == Data([0, 1, 0, 0, 0, 3]))
        try session.markAppStateKeyUsed(id: Data([0, 9, 0, 0, 0, 2]), at: start)
        #expect(try session.latestAppStateKeyID() == Data([0, 9, 0, 0, 0, 2]))
        // Saving the key again without a date does not make it look older.
        try session.saveAppStateKey(id: Data([0, 9, 0, 0, 0, 2]), key: Data([2]), date: nil)
        #expect(try session.latestAppStateKeyID() == Data([0, 9, 0, 0, 0, 2]))
        #expect(try session.appStateKey(id: Data([0, 9, 0, 0, 0, 2])) == Data([2]))
    }

    @Test func aRemovedSenderKeyIsGone() throws {
        try session.saveSenderKey(group: family, sender: "33699999999.0", record: Data([1, 2]))
        try session.saveSenderKey(group: family, sender: "33600000001.0", record: Data([3]))
        try session.removeSenderKey(group: family, sender: "33699999999.0")
        #expect(try session.senderKey(group: family, sender: "33699999999.0") == nil)
        #expect(try session.senderKey(group: family, sender: "33600000001.0") == Data([3]))
    }
}

/// The daemon's group calls, as far as they go without a connection.
@Suite struct DaemonGroupTests {
    func jid(_ text: String) throws -> JID { try #require(JID(text)) }

    @Test func peopleAreAddressesOfPeople() throws {
        #expect(try LinkDaemon.people(["33600000001@s.whatsapp.net", "100000000000002@lid", "33600000003:4@s.whatsapp.net"]).map(\.description)
            == ["33600000001@s.whatsapp.net", "100000000000002@lid", "33600000003@s.whatsapp.net"])
        #expect(try LinkDaemon.people(nil).isEmpty)
        #expect(throws: LinkDaemon.RequestError.self) { try LinkDaemon.people(["120363000000000001@g.us"]) }
        #expect(throws: LinkDaemon.RequestError.self) { try LinkDaemon.people(["not an address"]) }
    }

    @Test func refusalsAreSaidInWords() {
        #expect(LinkDaemon.groupRefusal(IQError(code: 403, text: "forbidden")).contains("admin"))
        #expect(LinkDaemon.groupRefusal(IQError(code: 401, text: "")).contains("admin"))
        #expect(LinkDaemon.groupRefusal(IQError(code: 404, text: "")).contains("does not know that group"))
        #expect(LinkDaemon.groupRefusal(IQError(code: 406, text: "")).contains("did not accept"))
        #expect(LinkDaemon.groupRefusal(IQError(code: 429, text: "")).contains("too many"))
        #expect(LinkDaemon.groupRefusal(IQError(code: 500, text: "")).contains("500"))
    }

    @Test func membersNamedByHiddenIdAreNotReportedMissing() throws {
        let anna = try jid("33600000001@s.whatsapp.net")
        let ben = try jid("33600000002@s.whatsapp.net")
        let cleo = try jid("33600000003@s.whatsapp.net")
        let benHidden = try jid("100000000000002@lid")
        let me = try jid("33699999999@s.whatsapp.net")
        let participants = [
            GroupInfo.Participant(jid: me, phone: me, lid: nil, isAdmin: true), GroupInfo.Participant(jid: anna, phone: anna, lid: nil, isAdmin: false),
            // Ben comes back by hidden id only.
            GroupInfo.Participant(jid: benHidden, phone: nil, lid: benHidden, isAdmin: false),
        ]
        func canonical(_ jid: JID) -> String { jid.nonAD.description }
        // With the mapping stored, only Cleo is missing.
        let known = LinkDaemon.notAdded([anna, ben, cleo], to: participants, canonical: canonical, lid: { $0 == ben ? benHidden : nil }, phone: { $0 == benHidden ? ben : nil })
        #expect(known == [cleo.description])
        // Asked for by hidden id, found by number.
        let byNumber = [GroupInfo.Participant(jid: ben, phone: ben, lid: nil, isAdmin: false)]
        #expect(LinkDaemon.notAdded([benHidden], to: byNumber, canonical: canonical, lid: { $0 == ben ? benHidden : nil }, phone: { $0 == benHidden ? ben : nil }).isEmpty)
        // Without any mapping there is nothing to match Ben by.
        #expect(LinkDaemon.notAdded([anna, ben], to: participants, canonical: canonical, lid: { _ in nil }, phone: { _ in nil }) == [ben.description])
        #expect(LinkDaemon.notAdded([], to: participants, canonical: canonical, lid: { _ in nil }, phone: { _ in nil }).isEmpty)
    }
}
