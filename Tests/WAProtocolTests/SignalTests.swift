import Foundation
import Testing

@testable import WAProtocol

@Suite struct SignalTests {
    /// Two devices with their own stores; `bob` has published a bundle.
    func pair() throws -> (alice: SessionCipher, bob: SessionCipher, bundle: PreKeyBundle) {
        let alice = Device()
        let bob = Device()
        let aliceStore = MemoryWAStore()
        let bobStore = MemoryWAStore()
        let oneTime = KeyPair()
        try bobStore.savePreKeys([(id: 7, privateKey: oneTime.privateKey)])
        let bundle = PreKeyBundle(
            registrationID: bob.registrationID, identityKey: bob.identityKey.publicKey, signedPreKeyID: bob.signedPreKey.id,
            signedPreKey: bob.signedPreKey.keyPair.publicKey, signedPreKeySignature: bob.signedPreKey.signature, preKeyID: 7,
            preKey: oneTime.publicKey)
        return (SessionCipher(store: aliceStore, device: alice), SessionCipher(store: bobStore, device: bob), bundle)
    }

    @Test func conversation() throws {
        let (alice, bob, bundle) = try pair()
        try alice.process(bundle: bundle, address: "bob.0")
        let first = try alice.encrypt(Data("hello".utf8), to: "bob.0")
        #expect(first.type == "pkmsg")
        #expect(try bob.decrypt(preKeyMessage: first.data, from: "alice.0") == Data("hello".utf8))
        #expect(try bob.store.preKey(id: 7) == nil)
        // Until Bob answers, Alice keeps sending pre-key messages; Bob takes them into the same session.
        let second = try alice.encrypt(Data("again".utf8), to: "bob.0")
        #expect(second.type == "pkmsg")
        #expect(try bob.decrypt(preKeyMessage: second.data, from: "alice.0") == Data("again".utf8))
        let reply = try bob.encrypt(Data("hi".utf8), to: "alice.0")
        #expect(reply.type == "msg")
        #expect(try alice.decrypt(message: reply.data, from: "bob.0") == Data("hi".utf8))
        // Several ratchet turns, both ways.
        for round in 0..<6 {
            let a = try alice.encrypt(Data("a\(round)".utf8), to: "bob.0")
            #expect(a.type == "msg")
            #expect(try bob.decrypt(message: a.data, from: "alice.0") == Data("a\(round)".utf8))
            let b = try bob.encrypt(Data("b\(round)".utf8), to: "alice.0")
            #expect(try alice.decrypt(message: b.data, from: "bob.0") == Data("b\(round)".utf8))
        }
    }

    @Test func outOfOrderAndReplay() throws {
        let (alice, bob, bundle) = try pair()
        try alice.process(bundle: bundle, address: "bob.0")
        _ = try bob.decrypt(preKeyMessage: try alice.encrypt(Data("0".utf8), to: "bob.0").data, from: "alice.0")
        _ = try alice.decrypt(message: try bob.encrypt(Data("ok".utf8), to: "alice.0").data, from: "bob.0")
        let messages = try (1...4).map { try alice.encrypt(Data("m\($0)".utf8), to: "bob.0") }
        #expect(try bob.decrypt(message: messages[3].data, from: "alice.0") == Data("m4".utf8))
        #expect(try bob.decrypt(message: messages[0].data, from: "alice.0") == Data("m1".utf8))
        #expect(try bob.decrypt(message: messages[2].data, from: "alice.0") == Data("m3".utf8))
        #expect(throws: (any Error).self) { try bob.decrypt(message: messages[2].data, from: "alice.0") }
        var tampered = messages[1].data
        tampered[tampered.count - 12] ^= 1
        #expect(throws: (any Error).self) { try bob.decrypt(message: tampered, from: "alice.0") }
        #expect(try bob.decrypt(message: messages[1].data, from: "alice.0") == Data("m2".utf8))
    }

    @Test func groupMessages() throws {
        let sender = GroupCipher(store: MemoryWAStore())
        let receiver = GroupCipher(store: MemoryWAStore())
        let distribution = try sender.distributionMessage(group: "g", sender: "alice.0")
        #expect(try sender.distributionMessage(group: "g", sender: "alice.0") == distribution)
        try receiver.process(distributionMessage: distribution, group: "g", sender: "alice.0")
        let messages = try (0..<4).map { try sender.encrypt(Data("g\($0)".utf8), group: "g", sender: "alice.0") }
        #expect(try receiver.decrypt(messages[2], group: "g", sender: "alice.0") == Data("g2".utf8))
        #expect(try receiver.decrypt(messages[0], group: "g", sender: "alice.0") == Data("g0".utf8))
        #expect(try receiver.decrypt(messages[3], group: "g", sender: "alice.0") == Data("g3".utf8))
        #expect(throws: (any Error).self) { try receiver.decrypt(messages[3], group: "g", sender: "alice.0") }
        #expect(throws: (any Error).self) { try receiver.decrypt(messages[1], group: "g", sender: "bob.0") }
    }
}
