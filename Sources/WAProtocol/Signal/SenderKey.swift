import Foundation

/// Signal's group messaging: each sender hands every member one "sender key" (a hash chain and a signing key) over
/// the pairwise sessions, then encrypts each group message once.
struct SenderChainKey: Codable, Sendable, Equatable {
    var iteration: UInt32
    var seed: Data

    var next: SenderChainKey { SenderChainKey(iteration: iteration + 1, seed: Hash.hmacSHA256(key: seed, Data([2]))) }

    var messageKey: SenderMessageKey {
        let derived = Hash.hkdf(Hash.hmacSHA256(key: seed, Data([1])), info: Data("WhisperGroup".utf8), length: 48)
        return SenderMessageKey(iteration: iteration, iv: derived.prefix(16), cipherKey: Data(derived.suffix(32)))
    }
}

struct SenderMessageKey: Codable, Sendable, Equatable {
    var iteration: UInt32
    var iv: Data
    var cipherKey: Data
}

struct SenderKeyState: Codable, Sendable, Equatable {
    var keyID: UInt32
    var chain: SenderChainKey
    var signingPublic: Data
    /// Present for our own key only.
    var signingPrivate: Data?
    var skipped: [SenderMessageKey] = []
}

struct SenderKeyRecord: Codable, Sendable, Equatable {
    var states: [SenderKeyState] = []

    init() {}

    init(data: Data) throws { self = try JSONDecoder().decode(SenderKeyRecord.self, from: data) }

    var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }
}

struct GroupCipher {
    let store: any WAStore

    private func record(group: String, sender: String) throws -> SenderKeyRecord {
        guard let data = try store.senderKey(group: group, sender: sender) else { return SenderKeyRecord() }
        return (try? SenderKeyRecord(data: data)) ?? SenderKeyRecord()
    }

    /// Our sender key for a group as a distribution message, creating the key when there is none.
    func distributionMessage(group: String, sender: String) throws -> Data {
        var record = try record(group: group, sender: sender)
        if record.states.first?.signingPrivate == nil {
            let signing = KeyPair()
            record.states = [
                SenderKeyState(
                    keyID: UInt32.random(in: 1...0x7FFF_FFFF), chain: SenderChainKey(iteration: 0, seed: Random.bytes(32)),
                    signingPublic: signing.publicKey, signingPrivate: signing.privateKey)
            ]
            try store.saveSenderKey(group: group, sender: sender, record: record.data)
        }
        let state = record.states[0]
        return Data([Signal.versionByte]) + ProtoWriter { w in
            w.uint(1, state.keyID)
            w.uint(2, state.chain.iteration)
            w.bytes(3, state.chain.seed)
            w.bytes(4, Curve.typed(state.signingPublic))
        }.data
    }

    /// Takes in someone's sender key for a group.
    func process(distributionMessage data: Data, group: String, sender: String) throws {
        guard let first = data.first, first >> 4 == Signal.version else { throw SignalError("unsupported sender key version") }
        let fields = try ProtoMessage(Data(data.dropFirst()))
        guard let id = fields.uint(1), let iteration = fields.uint(2), let seed = fields.bytes(3), let signing = fields.bytes(4) else {
            throw SignalError("incomplete sender key")
        }
        var record = try record(group: group, sender: sender)
        let keyID = UInt32(truncatingIfNeeded: id)
        record.states.removeAll { $0.keyID == keyID }
        record.states.insert(
            SenderKeyState(
                keyID: keyID, chain: SenderChainKey(iteration: UInt32(truncatingIfNeeded: iteration), seed: seed),
                signingPublic: try Curve.untyped(signing)), at: 0)
        if record.states.count > 5 { record.states.removeLast(record.states.count - 5) }
        try store.saveSenderKey(group: group, sender: sender, record: record.data)
    }

    func encrypt(_ plaintext: Data, group: String, sender: String) throws -> Data {
        var record = try record(group: group, sender: sender)
        guard var state = record.states.first, let signingKey = state.signingPrivate else { throw SignalError("no sender key for \(group)") }
        let key = state.chain.messageKey
        let ciphertext = try AESCBC.encrypt(plaintext, key: key.cipherKey, iv: key.iv)
        var message = Data([Signal.versionByte])
        message += ProtoWriter { w in
            w.uint(1, state.keyID)
            w.uint(2, key.iteration)
            w.bytes(3, ciphertext)
        }.data
        message += XEdDSA.sign(privateKey: signingKey, message: message)
        state.chain = state.chain.next
        record.states[0] = state
        try store.saveSenderKey(group: group, sender: sender, record: record.data)
        return message
    }

    func decrypt(_ message: Data, group: String, sender: String) throws -> Data {
        guard message.count > 65, let first = message.first, first >> 4 == Signal.version else { throw SignalError("bad sender key message") }
        let body = Data(message.dropLast(64))
        let fields = try ProtoMessage(Data(body.dropFirst()))
        guard let id = fields.uint(1), let iteration = fields.uint(2), let ciphertext = fields.bytes(3) else {
            throw SignalError("incomplete sender key message")
        }
        var record = try record(group: group, sender: sender)
        guard let index = record.states.firstIndex(where: { $0.keyID == UInt32(truncatingIfNeeded: id) }) else {
            throw SignalError("no sender key \(id) from \(sender) for \(group)")
        }
        var state = record.states[index]
        guard XEdDSA.verify(publicKey: state.signingPublic, message: body, signature: Data(message.suffix(64))) else {
            throw SignalError("bad sender key signature")
        }
        let wanted = UInt32(truncatingIfNeeded: iteration)
        let key: SenderMessageKey
        if state.chain.iteration > wanted {
            guard let position = state.skipped.firstIndex(where: { $0.iteration == wanted }) else {
                throw SignalError("group message \(wanted) was already decrypted")
            }
            key = state.skipped.remove(at: position)
        } else {
            guard wanted - state.chain.iteration <= Signal.maxSkip else { throw SignalError("group message is too far ahead") }
            while state.chain.iteration < wanted {
                state.skipped.append(state.chain.messageKey)
                state.chain = state.chain.next
            }
            if state.skipped.count > Int(Signal.maxSkip) { state.skipped.removeFirst(state.skipped.count - Int(Signal.maxSkip)) }
            key = state.chain.messageKey
            state.chain = state.chain.next
        }
        let plaintext = try AESCBC.decrypt(ciphertext, key: key.cipherKey, iv: key.iv)
        record.states[index] = state
        try store.saveSenderKey(group: group, sender: sender, record: record.data)
        return plaintext
    }
}
