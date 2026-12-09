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

    func contacts(_ changes: [SyncedChange]) -> [SyncedContact] {
        changes.compactMap { if case .contact(let contact) = $0 { contact } else { nil } }
    }

    @Test func contactsAreReadAndTheRestPassedOver() throws {
        let mutations = [
            try mutation(["contact", anna], contactAction("Anna Müller", first: "Anna", lid: hidden)),
            try mutation(["contact", hidden], contactAction("Ben", phone: "33600000002@s.whatsapp.net")),
            try mutation(["lid_contact", "100000000000003@lid"], contactAction("Carla", field: 61)),
            try mutation(["setting_pushName"], Data()),
            // A set under a contact index with some other action must not read as a removal.
            try mutation(["contact", anna], ProtoWriter { $0.message(4) { $0.bool(1, true) } }.data),
            try mutation(["contact", "33600000004@s.whatsapp.net"], Data(), .remove),
            try #require(
                AppStateMutation(
                    record: try ProtoMessage(record(["contact", anna], contactAction("X"), keys: AppStateKeys(keyData: Data(repeating: 9, count: 32)))),
                    operation: .set)),
        ]
        let read = AppStatePatchList.changes(in: mutations) { _ in self.keys }
        let people = contacts(read.changes)
        #expect(read.unreadable == 1)
        #expect(people.map(\.jid.description) == [anna, hidden, "100000000000003@lid", "33600000004@s.whatsapp.net"])
        #expect(people[0].fullName == "Anna Müller")
        #expect(people[0].firstName == "Anna")
        #expect(people[0].otherJID?.description == hidden)
        #expect(people[1].otherJID?.description == "33600000002@s.whatsapp.net")
        #expect(people[2].fullName == "Carla")
        #expect(people[3].fullName == nil)

        let missing = AppStatePatchList.changes(in: mutations) { _ in nil }
        #expect(missing.changes.isEmpty)
        #expect(missing.unreadable == mutations.count)
    }

    @Test func chatFlagsAndReadMarksAreRead() throws {
        let group = "120363000000000001@g.us"
        let chat = try #require(JID(anna))
        func value(_ field: Int, at: Int = 1_780_000_000_000, _ build: (inout ProtoWriter) -> Void) -> Data {
            ProtoWriter { writer in
                writer.int(1, at)
                writer.message(field, build)
            }.data
        }
        let mutations = [
            try mutation(["mute", anna], value(4) { $0.bool(1, true); $0.int(2, -1) }),
            try mutation(["mute", group], value(4) { $0.bool(1, true); $0.int(2, 1_790_000_000_000) }),
            try mutation(["mute", anna], value(4) { $0.bool(1, false) }),
            try mutation(["mute", anna], Data(), .remove),
            try mutation(["pin_v1", anna], value(5) { $0.bool(1, true) }),
            try mutation(["pin_v1", anna], Data(), .remove),
            try mutation(["archive", anna], value(17) { $0.bool(1, true) }),
            try mutation(["archive", anna], value(17) { $0.bool(1, false) }),
            try mutation(["markChatAsRead", anna], value(20) { $0.bool(1, true) }),
            try mutation(["markChatAsRead", anna], value(20) { $0.bool(1, false) }),
            // An action that does not belong under its index says nothing.
            try mutation(["archive", anna], value(5) { $0.bool(1, true) }),
        ]
        let read = AppStatePatchList.changes(in: mutations) { _ in self.keys }
        let at = Date(timeIntervalSince1970: 1_780_000_000)
        #expect(read.unreadable == 0)
        #expect(
            read.changes == [
                .muted(chat: chat, until: .distantFuture),
                .muted(chat: try #require(JID(group)), until: Date(timeIntervalSince1970: 1_790_000_000)),
                .muted(chat: chat, until: nil), .muted(chat: chat, until: nil),
                .pinned(chat: chat, true), .pinned(chat: chat, false),
                .archived(chat: chat, true), .archived(chat: chat, false),
                .read(chat: chat, true, at: at), .read(chat: chat, false, at: at),
            ])
    }

    let name = "critical_unblock_low"

    func sha(_ data: Data) -> String { hex(Hash.sha256(data)) }

    /// Values worked out apart from this code, from the reference's formulas.
    @Test func theCollectionHashMatchesTheReference() throws {
        let first = Data(0..<32)
        let second = Data(repeating: 0x22, count: 32)
        func entry(_ index: UInt8, _ mac: Data, _ operation: AppStateMutation.Operation = .set) throws -> AppStateMutation {
            let record = ProtoWriter { record in
                record.message(1) { $0.bytes(1, Data(repeating: index, count: 32)) }
                record.message(2) { $0.bytes(1, Data(repeating: 0, count: 48) + mac) }
                record.message(3) { $0.bytes(1, self.keyID) }
            }.data
            return try #require(AppStateMutation(record: try ProtoMessage(record), operation: operation))
        }
        var state = AppStateHash()
        var filed = state.apply([try entry(1, first)]) { _ in nil }
        #expect(sha(state.hash) == "2668a5e95fce259a0fce36d3c1ca694a080832efc9364aa93c3802578e9f5625")
        #expect(filed == [Data(repeating: 1, count: 32): .some(first)])
        state.version = 7
        let snapshotMAC = keys.snapshotMAC(state, name: name)
        #expect(hex(snapshotMAC) == "b3cc0c5ca0db9070d50d631cdf6f2e5e22f79e404a38d26341e759c716c4b374")
        let patch = AppStatePatch(version: 8, mutations: [try entry(1, first), try entry(2, second)], snapshotMAC: snapshotMAC)
        #expect(hex(keys.patchMAC(patch, name: name)) == "0c68275ed60a44a21de196a9d4c12ff45e5f907aafe022184c273d959961da9e")

        // Overwriting an index takes its old value out; so does removing it.
        filed = state.apply([try entry(1, second)]) { $0 == Data(repeating: 1, count: 32) ? first : nil }
        #expect(sha(state.hash) == "4236c5788ee1afe0e4a71ab11d2fc892a0fed3c4b6a36d2f6e17239bf69608d5")
        filed = state.apply([try entry(1, Data(count: 32), .remove)]) { _ in second }
        #expect(state.hash == Data(count: 128))
        #expect(filed.count == 1 && filed[Data(repeating: 1, count: 32)] == .some(nil))
        // Within one patch a later entry sees the earlier one, not what is stored.
        _ = state.apply([try entry(3, first), try entry(3, second), try entry(3, Data(count: 32), .remove)]) { _ in nil }
        #expect(state.hash == Data(count: 128))
    }

    /// A snapshot or patch signed the way the phone does, leading from `state`.
    func signed(_ mutations: [AppStateMutation], after state: AppStateHash, version: UInt64, snapshot: Bool = false, stored: [Data: Data] = [:]) -> AppStatePatch {
        var next = snapshot ? AppStateHash() : state
        _ = next.apply(mutations) { stored[$0] }
        next.version = version
        var patch = AppStatePatch(isSnapshot: snapshot, version: version, mutations: mutations, snapshotMAC: keys.snapshotMAC(next, name: name), keyID: keyID)
        if !snapshot { patch.patchMAC = keys.patchMAC(patch, name: name) }
        return patch
    }

    @Test func aMissingOrForgedPatchIsNoticed() throws {
        let one = try mutation(["contact", anna], contactAction("Anna"))
        let two = try mutation(["contact", hidden], contactAction("Ben"))
        let three = try mutation(["contact", anna], contactAction("Anna M."))
        var stored: [Data: Data] = [:]
        var state = AppStateHash()
        func take(_ patch: AppStatePatch, keys: AppStateKeys? = nil) throws {
            let filed = try patch.verify(name: name, state: &state, keys: { _ in keys ?? self.keys }) { stored[$0] }
            if patch.isSnapshot { stored = [:] }
            for (index, value) in filed { stored[index] = value }
        }
        let snapshot = signed([one], after: state, version: 5, snapshot: true)
        try take(snapshot)
        #expect(state.version == 5)
        let second = signed([two], after: state, version: 6, stored: stored)
        var later = state
        _ = later.apply([two]) { stored[$0] }
        later.version = 6
        let third = signed([three], after: later, version: 7, stored: stored)

        // The third without the second: the hash is off and it does not follow directly.
        #expect(throws: (any Error).self) { try take(third) }
        #expect(state.version == 5)
        // A patch with a forged signature, or signed for another collection's key.
        var forged = second
        forged.patchMAC = Data(repeating: 1, count: 32)
        #expect(throws: (any Error).self) { try take(forged) }
        #expect(throws: (any Error).self) { try take(second, keys: AppStateKeys(keyData: Data(repeating: 9, count: 32))) }
        // A snapshot that leaves an entry out.
        var short = signed([one, two], after: state, version: 9, snapshot: true)
        short.mutations.removeLast()
        #expect(throws: (any Error).self) { try take(short) }
        #expect(state.version == 5)

        try take(second)
        try take(third)
        #expect(state.version == 7)
        #expect(stored.count == 2)
        #expect(stored[three.indexMAC] == three.valueMAC)
        // Without the key nothing can be checked: the state still moves on.
        var blind = state
        _ = try forged.verify(name: name, state: &blind, keys: { _ in nil }) { stored[$0] }
        #expect(blind.version == 6)
    }

    @Test func aCollectionIsReadFromSnapshotAndPatches() async throws {
        let first = try record(["contact", anna], contactAction("Anna"))
        let second = try record(["contact", hidden], contactAction("Ben"))
        let third = try record(["contact", "33600000004@s.whatsapp.net"], Data(), .remove)
        let snapshot = ProtoWriter { writer in
            writer.message(1) { $0.uint(1, UInt64(7)) }
            writer.bytes(2, first)
            writer.bytes(3, Data(repeating: 3, count: 32))
            writer.message(4) { $0.bytes(1, self.keyID) }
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
            patch.bytes(4, Data(repeating: 4, count: 32))
            patch.bytes(5, Data(repeating: 5, count: 32))
            patch.message(6) { $0.bytes(1, self.keyID) }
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
        #expect(list.hasMore)
        #expect(list.patches.map(\.version) == [7, 8, 9])
        #expect(list.patches.map(\.isSnapshot) == [true, false, false])
        #expect(list.patches[0].snapshotMAC == Data(repeating: 3, count: 32))
        #expect(list.patches[1].snapshotMAC == Data(repeating: 4, count: 32))
        #expect(list.patches[1].patchMAC == Data(repeating: 5, count: 32))
        #expect(list.patches[2].keyID == nil)
        #expect(list.keyIDs == [keyID])
        #expect(list.patches.flatMap(\.mutations).map(\.operation) == [.set, .set, .remove])
        let read = AppStatePatchList.changes(in: list.patches.flatMap(\.mutations)) { _ in self.keys }
        #expect(read.unreadable == 0)
        #expect(contacts(read.changes).map(\.fullName) == ["Anna", "Ben", nil])

        let empty = try await WAClient.patchList(from: Node("collection", ["name": "critical_unblock_low"])) { _ in Data() }
        #expect(empty.patches.isEmpty)
        #expect(!empty.hasMore)
    }

    @Test func theStoreRemembersHowFarACollectionWasRead() throws {
        let store = MemoryWAStore()
        let index = Data(repeating: 1, count: 32)
        #expect(try store.appState(collection: name) == nil)
        try store.saveAppState(
            collection: name, state: AppStateHash(version: 12, hash: Data(repeating: 7, count: 128)), filed: [index: .some(Data([1]))], replacing: false)
        #expect(try store.appState(collection: name)?.version == 12)
        #expect(try store.appStateValueMAC(collection: name, index: index) == Data([1]))
        #expect(try store.appStateValueMAC(collection: "regular_low", index: index) == nil)
        try store.saveAppState(collection: name, state: AppStateHash(version: 13), filed: [index: Data?.none], replacing: false)
        #expect(try store.appStateValueMAC(collection: name, index: index) == nil)
        try store.saveAppState(collection: name, state: AppStateHash(version: 14), filed: [index: .some(Data([2]))], replacing: false)
        try store.saveAppState(collection: name, state: AppStateHash(version: 20), filed: [:], replacing: true)
        #expect(try store.appStateValueMAC(collection: name, index: index) == nil)
        try store.resetAppState(collection: name)
        #expect(try store.appState(collection: name) == nil)
    }

    @Test func aKeyThePhoneNeverSendsStopsBlockingAfterADay() async throws {
        let store = MemoryWAStore()
        let client = try WAClient(store: store)
        let now = Date()
        // Not connected: the request itself goes nowhere, the bookkeeping is what counts.
        #expect(await client.askedLongAgo(for: [keyID], now: now) == false)
        #expect(try store.appStateKeyAsked(id: keyID) == now)
        #expect(await client.askedLongAgo(for: [keyID], now: now.addingTimeInterval(3600)) == false)
        #expect(try store.appStateKeyAsked(id: keyID) == now)
        #expect(await client.askedLongAgo(for: [keyID], now: now.addingTimeInterval(90_000)) == true)
        // Asking again does not start the day over: the next round and the next collection go on too.
        #expect(try store.appStateKeyAsked(id: keyID) == now)
        #expect(await client.askedLongAgo(for: [keyID], now: now.addingTimeInterval(90_010)) == true)
        // A new unknown key beside the old one makes it wait again.
        #expect(await client.askedLongAgo(for: [keyID, Data([9])], now: now.addingTimeInterval(200_000)) == false)
    }
}
