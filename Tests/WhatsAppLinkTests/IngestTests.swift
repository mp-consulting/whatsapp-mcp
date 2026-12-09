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
