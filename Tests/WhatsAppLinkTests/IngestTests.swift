import Foundation
import Testing
import WAProtocol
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
}
