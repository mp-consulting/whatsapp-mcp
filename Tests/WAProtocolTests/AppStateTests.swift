import Foundation
import Testing

@testable import WAProtocol

@Suite struct AppStateTests {
    let keyID = Data([0, 0, 0, 0, 0, 1])
    let keys = AppStateKeys(keyData: Data(0..<32))
    let anna = "33600000001@s.whatsapp.net"
    let hidden = "100000000000001@lid"

    func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// A `SyncActionValue` with a contact action (3) or a hidden-id contact action (61).
    func contactAction(_ name: String, first: String? = nil, lid: String? = nil, phone: String? = nil, field: Int = 3) -> Data {
        ProtoWriter { value in
            value.message(field) {
                $0.string(1, name)
                $0.string(2, first)
                if field == 3 {
                    $0.string(3, lid)
                    $0.string(5, phone)
                }
            }
        }.data
    }

    func record(_ index: [String], _ action: Data, _ operation: AppStateMutation.Operation = .set, keys: AppStateKeys? = nil) throws -> Data {
        try AppStateMutation.seal(index: index, action: action, operation: operation, keyID: keyID, keys: keys ?? self.keys).data
    }

    func mutation(_ index: [String], _ action: Data, _ operation: AppStateMutation.Operation = .set) throws -> AppStateMutation {
        try #require(AppStateMutation(record: try ProtoMessage(record(index, action, operation)), operation: operation))
    }

    /// Values worked out apart from this code, from the reference's formulas.
    @Test func keysAndMACsMatchTheReference() {
        #expect(hex(keys.index) == "61387bcf643616a68bd611a45516b3980418323087d78bf08c615645549434b4")
        let mac = keys.contentMAC(operation: .set, content: Data(repeating: 0x11, count: 48), keyID: keyID)
        #expect(hex(mac) == "cd36170a648438be3e03374586d7b734b2e3712927f718b5c9e793d5457a6196")
        let index = keys.indexMAC(Data(#"["contact","33600000001@s.whatsapp.net"]"#.utf8))
        #expect(hex(index) == "1939456d9be0dbd71bf44a0cc7f665471d15e3fa0352d5560af77d742a32e562")
    }

    @Test func aMutationOpensOnlyWithItsKey() throws {
        let sealed = try mutation(["contact", anna], contactAction("Anna Müller", first: "Anna"))
        let opened = try sealed.open(with: keys)
        #expect(opened.index == ["contact", anna])
        #expect(opened.action.message(3)?.string(1) == "Anna Müller")

        #expect(throws: (any Error).self) { try sealed.open(with: AppStateKeys(keyData: Data(repeating: 7, count: 32))) }
        var tampered = sealed
        tampered.value[20] ^= 1
        #expect(throws: (any Error).self) { try tampered.open(with: self.keys) }
        var moved = sealed
        moved.indexMAC = keys.indexMAC(Data(#"["contact","33600000009@s.whatsapp.net"]"#.utf8))
        #expect(throws: (any Error).self) { try moved.open(with: self.keys) }
        // A removal is sealed with another operation byte: read as a set, its MAC fails.
        var flipped = sealed
        flipped.operation = .remove
        #expect(throws: (any Error).self) { try flipped.open(with: self.keys) }
    }

    @Test func contactsAreReadAndTheRestPassedOver() throws {
        let mutations = [
            try mutation(["contact", anna], contactAction("Anna Müller", first: "Anna", lid: hidden)),
            try mutation(["contact", hidden], contactAction("Ben", phone: "33600000002@s.whatsapp.net")),
            try mutation(["lid_contact", "100000000000003@lid"], contactAction("Carla", field: 61)),
            try mutation(["mute", anna], ProtoWriter { $0.message(4) { $0.bool(1, true) } }.data),
            // A set under a contact index with some other action must not read as a removal.
            try mutation(["contact", anna], ProtoWriter { $0.message(4) { $0.bool(1, true) } }.data),
            try mutation(["contact", "33600000004@s.whatsapp.net"], Data(), .remove),
            try #require(
                AppStateMutation(
                    record: try ProtoMessage(record(["contact", anna], contactAction("X"), keys: AppStateKeys(keyData: Data(repeating: 9, count: 32)))),
                    operation: .set)),
        ]
        let read = AppStatePatchList.contacts(in: mutations) { _ in self.keys }
        #expect(read.unreadable == 1)
        #expect(read.contacts.map(\.jid.description) == [anna, hidden, "100000000000003@lid", "33600000004@s.whatsapp.net"])
        #expect(read.contacts[0].fullName == "Anna Müller")
        #expect(read.contacts[0].firstName == "Anna")
        #expect(read.contacts[0].otherJID?.description == hidden)
        #expect(read.contacts[1].otherJID?.description == "33600000002@s.whatsapp.net")
        #expect(read.contacts[2].fullName == "Carla")
        #expect(read.contacts[3].fullName == nil)

        let missing = AppStatePatchList.contacts(in: mutations) { _ in nil }
        #expect(missing.contacts.isEmpty)
        #expect(missing.unreadable == mutations.count)
    }

    @Test func aCollectionIsReadFromSnapshotAndPatches() async throws {
        let first = try record(["contact", anna], contactAction("Anna"))
        let second = try record(["contact", hidden], contactAction("Ben"))
        let third = try record(["contact", "33600000004@s.whatsapp.net"], Data(), .remove)
        let snapshot = ProtoWriter { writer in
            writer.message(1) { $0.uint(1, UInt64(7)) }
            writer.bytes(2, first)
        }.data
        let external = ProtoWriter { list in
            list.message(1) {
                $0.uint(1, UInt64(1))
                $0.bytes(2, third)
            }
        }.data
        let inline = ProtoWriter { patch in
            patch.message(1) { $0.uint(1, UInt64(8)) }
            patch.message(2) {
                $0.uint(1, UInt64(0))
                $0.bytes(2, second)
            }
        }.data
        let outside = ProtoWriter { patch in
            patch.message(1) { $0.uint(1, UInt64(9)) }
            patch.message(3) { $0.string(2, "/external") }
        }.data
        let collection = Node(
            "collection", ["name": "critical_unblock_low", "has_more_patches": "true"],
            [
                Node("snapshot", [:], ProtoWriter { $0.string(2, "/snapshot") }.data),
                Node("patches", [:], [Node("patch", [:], inline), Node("patch", [:], outside)]),
            ])
        let list = try await WAClient.patchList(from: collection) { reference in
            reference.string(2) == "/snapshot" ? snapshot : external
        }
        #expect(list.version == 9)
        #expect(list.hasMore)
        #expect(list.mutations.map(\.operation) == [.set, .set, .remove])
        let read = AppStatePatchList.contacts(in: list.mutations) { _ in self.keys }
        #expect(read.unreadable == 0)
        #expect(read.contacts.map(\.fullName) == ["Anna", "Ben", nil])

        let empty = try await WAClient.patchList(from: Node("collection", ["name": "critical_unblock_low"])) { _ in Data() }
        #expect(empty.version == nil)
        #expect(empty.mutations.isEmpty)
        #expect(!empty.hasMore)
    }

    @Test func theStoreRemembersHowFarACollectionWasRead() throws {
        let store = MemoryWAStore()
        #expect(try store.appStateVersion(collection: "critical_unblock_low") == nil)
        try store.saveAppStateVersion(collection: "critical_unblock_low", version: 12)
        #expect(try store.appStateVersion(collection: "critical_unblock_low") == 12)
        try store.reset()
        #expect(try store.appStateVersion(collection: "critical_unblock_low") == nil)
    }
}
