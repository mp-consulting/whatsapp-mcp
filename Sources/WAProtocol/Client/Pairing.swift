import Foundation

extension WAClient {
    /// The server offers pairing references; each makes one QR code.
    func handlePairDevice(_ node: Node) async throws {
        guard let id = node.string("id"), let pairDevice = node.child("pair-device") else { return }
        try await send(Node("iq", ["to": .jid(.server), "id": .string(id), "type": "result"]))
        let noise = device.noiseKey.publicKey.base64EncodedString()
        let identity = device.identityKey.publicKey.base64EncodedString()
        let secret = device.advSecret.base64EncodedString()
        let codes = pairDevice.children(tagged: "ref").compactMap { $0.bytes }.map { ref in
            // The last field is the client type: 9, "another web client".
            "https://wa.me/settings/linked_devices#\(String(decoding: ref, as: UTF8.self)),\(noise),\(identity),\(secret),9"
        }
        emit(.qr(codes: codes))
    }

    /// The phone scanned the code and signed this device's identity key into the account.
    func handlePairSuccess(_ node: Node) async {
        guard let id = node.string("id"), let success = node.child("pair-success") else { return }
        do {
            guard let container = success.child("device-identity")?.bytes, let jid = success.child("device")?.jid("jid") else {
                throw PairingFailure(code: 500, text: "internal-error", message: "the pairing message is incomplete")
            }
            let lid = success.child("device")?.jid("lid")
            let reply = try pairingReply(container: container)
            try updateDevice {
                $0.id = jid
                $0.lid = lid
                $0.account = reply.account
                $0.platform = success.child("platform")?.string("name")
                $0.businessName = success.child("biz")?.string("name")
            }
            if let lid {
                try store.saveLIDMapping(lid: lid.nonAD, phone: jid.nonAD)
                // The phone's own identity key, under its hidden address.
                try store.saveIdentity(address: lid.nonAD.signalAddress, key: reply.accountKey)
            }
            expectedDisconnect = true
            try await send(Node("iq", ["to": .jid(.server), "type": "result", "id": .string(id)], [
                Node("pair-device-sign", [:], [
                    Node("device-identity", ["key-index": .int(reply.keyIndex)], reply.selfSigned)
                ])
            ]))
            log("paired")
            emit(.paired(jid))
        } catch let failure as PairingFailure {
            try? await send(Node("iq", ["to": .jid(.server), "type": "error", "id": .string(id)], [
                Node("error", ["code": .int(failure.code), "text": .string(failure.text)])
            ]))
            emit(.pairingFailed(failure.message))
        } catch {
            emit(.pairingFailed(String(describing: error)))
        }
    }

    struct PairingFailure: Error {
        var code: Int
        var text: String
        var message: String
    }

    struct PairingReply {
        /// `ADVSignedDeviceIdentity` with our signature, to keep (it goes with the first message to every contact).
        var account: Data
        /// The same without the account's key, to send back.
        var selfSigned: Data
        var accountKey: Data
        var keyIndex: Int
    }

    /// Checks the phone's proof (an HMAC under the QR's secret and the account's signature over our identity key)
    /// and countersigns.
    func pairingReply(container: Data) throws -> PairingReply {
        // ADVSignedDeviceIdentityHMAC { details (1), HMAC (2), accountType (3) }
        guard let outer = try? ProtoMessage(container), let details = outer.bytes(1), let hmac = outer.bytes(2) else {
            throw PairingFailure(code: 500, text: "internal-error", message: "the device identity cannot be read")
        }
        let hosted = outer.uint(3) == 1
        let expected = hosted
            ? Hash.hmacSHA256(key: device.advSecret, Data([6, 5]), details) : Hash.hmacSHA256(key: device.advSecret, details)
        guard Hash.constantTimeEqual(expected, hmac) else {
            throw PairingFailure(code: 401, text: "hmac-mismatch", message: "the phone's reply does not match the code that was shown")
        }
        // ADVSignedDeviceIdentity { details (1), accountSignatureKey (2), accountSignature (3), deviceSignature (4) }
        guard let signed = try? ProtoMessage(details), let identityDetails = signed.bytes(1), let accountKey = signed.bytes(2),
            let accountSignature = signed.bytes(3), accountKey.count == 32, accountSignature.count == 64,
            let fields = try? ProtoMessage(identityDetails)
        else { throw PairingFailure(code: 500, text: "internal-error", message: "the signed device identity cannot be read") }
        // ADVDeviceIdentity { rawID (1), timestamp (2), keyIndex (3), accountType (4), deviceType (5) }
        let hostedDevice = fields.uint(5) == 1
        let accountMessage = Data(hostedDevice ? [6, 5] : [6, 0]) + identityDetails + device.identityKey.publicKey
        guard Curve.verify(publicKey: accountKey, message: accountMessage, signature: accountSignature) else {
            throw PairingFailure(code: 401, text: "signature-mismatch", message: "the account's signature does not verify")
        }
        let deviceSignature = device.identityKey.sign(Data([6, 1]) + identityDetails + device.identityKey.publicKey + accountKey)
        let account = ProtoWriter { w in
            w.bytes(1, identityDetails)
            w.bytes(2, accountKey)
            w.bytes(3, accountSignature)
            w.bytes(4, deviceSignature)
        }.data
        let selfSigned = ProtoWriter { w in
            w.bytes(1, identityDetails)
            w.bytes(3, accountSignature)
            w.bytes(4, deviceSignature)
        }.data
        return PairingReply(account: account, selfSigned: selfSigned, accountKey: accountKey, keyIndex: fields.int(3) ?? 0)
    }
}
