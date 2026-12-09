import Foundation

extension WAClient {
    static let wantedPreKeys = 50
    static let minPreKeys = 5

    /// Makes sure the server holds one-time pre-keys other devices can start sessions with.
    func ensurePreKeys() async throws {
        let reply = try await sendIQ(namespace: "encrypt", type: "get", content: [Node("count")])
        let onServer = reply.child("count")?.int("value") ?? 0
        let uploaded = try store.uploadedPreKeyCount()
        guard onServer < WAClient.minPreKeys || uploaded < WAClient.minPreKeys else { return }
        try await uploadPreKeys(count: onServer == 0 && uploaded == 0 ? 812 : WAClient.wantedPreKeys)
    }

    func uploadPreKeys(count: Int) async throws {
        var pending = try store.unuploadedPreKeys()
        if pending.count < count { pending += try generatePreKeys(count - pending.count) }
        pending = Array(pending.prefix(count))
        guard let last = pending.last else { return }
        let keys = try pending.map { Self.keyNode(id: $0.id, publicKey: try KeyPair(privateKey: $0.privateKey).publicKey) }
        _ = try await sendIQ(
            namespace: "encrypt", type: "set",
            content: [
                Node("registration", [:], Data.bigEndian(device.registrationID)),
                Node("type", [:], Data([Curve.keyType])),
                Node("identity", [:], device.identityKey.publicKey),
                Node("list", [:], keys),
                Self.keyNode(device.signedPreKey),
            ])
        try store.markPreKeysUploaded(upTo: last.id)
        log("uploaded \(pending.count) pre-keys")
    }

    func generatePreKeys(_ count: Int) throws -> [(id: UInt32, privateKey: Data)] {
        let first = device.nextPreKeyID
        let keys = (0..<UInt32(count)).map { (id: first + $0, privateKey: KeyPair().privateKey) }
        try store.savePreKeys(keys)
        try updateDevice { $0.nextPreKeyID = first + UInt32(count) }
        return keys
    }

    static func keyNode(id: UInt32, publicKey: Data) -> Node {
        Node("key", [:], [Node("id", [:], Data.bigEndian(id, bytes: 3)), Node("value", [:], publicKey)])
    }

    static func keyNode(_ signed: SignedPreKey) -> Node {
        Node("skey", [:], [
            Node("id", [:], Data.bigEndian(signed.id, bytes: 3)), Node("value", [:], signed.keyPair.publicKey),
            Node("signature", [:], signed.signature),
        ])
    }

    /// The published keys of other devices, to start sessions with them.
    func fetchBundles(_ devices: [JID]) async throws -> [JID: PreKeyBundle] {
        guard !devices.isEmpty else { return [:] }
        let reply = try await sendIQ(
            namespace: "encrypt", type: "get",
            content: [Node("key", [:], devices.map { Node("user", ["jid": .jid($0), "reason": "identity"]) })])
        var bundles: [JID: PreKeyBundle] = [:]
        for user in reply.child("list")?.children(tagged: "user") ?? [] {
            guard let jid = user.jid("jid"), let bundle = Self.bundle(in: user) else { continue }
            bundles[jid] = bundle
        }
        return bundles
    }

    /// A bundle from a `<user>` of a key reply, or from a retry receipt.
    static func bundle(in node: Node) -> PreKeyBundle? {
        guard node.child("error") == nil, let registration = node.child("registration")?.bytes, registration.count == 4 else { return nil }
        let keys = node.child("keys") ?? node
        guard let identity = keys.child("identity")?.bytes, identity.count == 32, let signed = keys.child("skey"),
            let signedID = signed.child("id")?.bytes, let signedValue = signed.child("value")?.bytes, signedValue.count == 32,
            let signature = signed.child("signature")?.bytes, signature.count == 64
        else { return nil }
        func number(_ bytes: Data) -> UInt32 { bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        var bundle = PreKeyBundle(
            registrationID: number(registration), identityKey: identity, signedPreKeyID: number(signedID), signedPreKey: signedValue,
            signedPreKeySignature: signature)
        if let key = keys.child("key"), let id = key.child("id")?.bytes, let value = key.child("value")?.bytes, value.count == 32 {
            bundle.preKeyID = number(id)
            bundle.preKey = value
        }
        return bundle
    }
}
