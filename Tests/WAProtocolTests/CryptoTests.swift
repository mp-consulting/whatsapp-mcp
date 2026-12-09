import CryptoKit
import Foundation
import Testing

@testable import WAProtocol

@Suite struct CryptoTests {
    @Test func edwardsBasePointMatchesX25519() throws {
        // The Edwards point a·B maps to the Montgomery u = (1 + y) / (1 - y), CryptoKit's public key for a.
        for _ in 0..<5 {
            let pair = KeyPair()
            let encoded = [UInt8](EdwardsPoint.base.multiplied(by: Scalar(littleEndian: pair.privateKey)).encoded())
            var yBytes = encoded
            yBytes[31] &= 0x7F
            let y = FieldElement(littleEndian: yBytes)
            let u = (FieldElement.one + y) * (FieldElement.one - y).inverted()
            #expect(Data(u.bytes) == pair.publicKey)
        }
    }

    @Test func signaturesVerify() throws {
        for length in [0, 1, 33, 200] {
            let pair = KeyPair()
            let message = Random.bytes(length)
            let signature = pair.sign(message)
            #expect(signature.count == 64)
            #expect(Curve.verify(publicKey: pair.publicKey, message: message, signature: signature))
            #expect(!Curve.verify(publicKey: pair.publicKey, message: message + [1], signature: signature))
            #expect(!Curve.verify(publicKey: KeyPair().publicKey, message: message, signature: signature))
        }
    }

    @Test func scalarReduction() {
        // order - 1, order and order + 1 reduce to order - 1, 0 and 1.
        let order = Scalar.order
        #expect(Scalar.reduce(order + [0, 0, 0, 0]).limbs == [0, 0, 0, 0])
        #expect(Scalar.reduce(FieldElement.add(order, [1, 0, 0, 0]).0).limbs == [1, 0, 0, 0])
        #expect(Scalar.reduce(FieldElement.subtract(order, [1, 0, 0, 0]).0).limbs == FieldElement.subtract(order, [1, 0, 0, 0]).0)
    }

    @Test func aesAndZlibRoundTrip() throws {
        let key = Random.bytes(32)
        let iv = Random.bytes(16)
        let text = Random.bytes(1000)
        #expect(try AESCBC.decrypt(try AESCBC.encrypt(text, key: key, iv: iv), key: key, iv: iv) == text)
        #expect(try AESCTR.crypt(try AESCTR.crypt(text, key: key, iv: iv), key: key, iv: iv) == text)
        let sealed = try AESGCM.seal(text, key: key, nonce: AESGCM.nonce(counter: 7), additional: Data([1, 2]))
        #expect(try AESGCM.open(sealed, key: key, nonce: AESGCM.nonce(counter: 7), additional: Data([1, 2])) == text)
        let repeated = Data(repeating: 65, count: 5000)
        #expect(try Zlib.inflate(try Zlib.deflate(repeated)) == repeated)
    }
}

@Suite struct NodeTests {
    @Test func roundTrip() throws {
        let node = Node(
            "iq", ["id": "1234.56-7", "to": .jid(.server), "type": "get", "xmlns": "w:p", "hex": "ABCDEF012", "who": .jid(JID("123456:7@s.whatsapp.net")!)],
            [Node("ping"), Node("ref", [:], Data([1, 2, 3])), Node("custom-tag-that-is-no-token", ["participant": .jid(JID("99@lid")!)])])
        let decoded = try Node.decode(frame: node.encoded())
        #expect(decoded.description == node.description)
        #expect(decoded.child("ref")?.bytes == Data([1, 2, 3]))
        #expect(decoded.jid("who")?.device == 7)
    }

    @Test func jidForms() {
        #expect(JID("123:4@s.whatsapp.net")?.description == "123:4@s.whatsapp.net")
        #expect(JID("s.whatsapp.net") == .server)
        #expect(JID("123-456@g.us")?.isGroup == true)
        #expect(JID("5:2@lid")?.signalAddress == "5_1.2")
    }

    @Test func protoRoundTrip() throws {
        let data = ProtoWriter { w in
            w.uint(1, UInt64(300))
            w.string(2, "héllo")
            w.message(3) { $0.bool(1, true); $0.bytes(2, Data([9])) }
            w.fixed32(9, 0xDEADBEEF)
        }.data
        let message = try ProtoMessage(data)
        #expect(message.uint(1) == 300)
        #expect(message.string(2) == "héllo")
        #expect(message.message(3)?.bool(1) == true)
        #expect(message.message(3)?.bytes(2) == Data([9]))
        #expect(message.uint(9) == 0xDEADBEEF)
    }
}
