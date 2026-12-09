import Foundation

/// The Signal protocol's pairwise sessions (X3DH key agreement and the double ratchet), wire-compatible with
/// libsignal's version 3 messages, which is what WhatsApp speaks.
public struct SignalError: Error, CustomStringConvertible, Sendable {
    public var description: String
    init(_ description: String) { self.description = description }
}

enum Signal {
    static let version: UInt8 = 3
    /// Current version in both nibbles.
    static let versionByte: UInt8 = version << 4 | version
    static let maxSkip: UInt32 = 2000
    static let macLength = 8

    /// (new root key, chain key) from a root key and a Diffie-Hellman result.
    static func ratchetRoot(_ root: Data, _ secret: Data) -> (root: Data, chain: Data) {
        let output = Hash.hkdf(secret, salt: root, info: Data("WhisperRatchet".utf8), length: 64)
        return (output.prefix(32), Data(output.suffix(32)))
    }
}

struct ChainKey: Codable, Sendable, Equatable {
    var key: Data
    var index: UInt32

    var next: ChainKey { ChainKey(key: Hash.hmacSHA256(key: key, Data([2])), index: index + 1) }

    var messageKeys: MessageKeys {
        let seed = Hash.hmacSHA256(key: key, Data([1]))
        let output = Hash.hkdf(seed, info: Data("WhisperMessageKeys".utf8), length: 80)
        return MessageKeys(
            cipherKey: output.prefix(32), macKey: output.subdata(in: output.startIndex + 32..<output.startIndex + 64),
            iv: Data(output.suffix(16)), index: index)
    }
}

struct MessageKeys: Codable, Sendable, Equatable {
    var cipherKey: Data
    var macKey: Data
    var iv: Data
    var index: UInt32
}

struct ReceiverChain: Codable, Sendable, Equatable {
    var ratchetKey: Data
    var chain: ChainKey
    /// Keys of messages that have not arrived yet (they can come out of order).
    var skipped: [MessageKeys] = []
}

struct PendingPreKey: Codable, Sendable, Equatable {
    var preKeyID: UInt32?
    var signedPreKeyID: UInt32
    var baseKey: Data
}

struct SessionState: Codable, Sendable, Equatable {
    var localIdentity: Data
    var remoteIdentity: Data
    var rootKey: Data
    var previousCounter: UInt32 = 0
    var senderRatchet: KeyPair
    var senderChain: ChainKey
    var receiverChains: [ReceiverChain] = []
    /// Set until the other side answers: our messages go out as pre-key messages that let it build the session.
    var pending: PendingPreKey?
    var localRegistrationID: UInt32
    var remoteRegistrationID: UInt32 = 0
    /// The initiator's base key: tells a repeated pre-key message from a new session.
    var baseKey: Data
}

/// What is stored per remote device: the session in use and the ones it replaced (messages encrypted under those
/// can still arrive).
struct SessionRecord: Codable, Sendable, Equatable {
    var current: SessionState?
    var previous: [SessionState] = []

    static let maxPrevious = 40

    mutating func archiveCurrent() {
        guard let current else { return }
        previous.insert(current, at: 0)
        if previous.count > SessionRecord.maxPrevious { previous.removeLast(previous.count - SessionRecord.maxPrevious) }
        self.current = nil
    }

    func hasSession(baseKey: Data) -> Bool {
        current?.baseKey == baseKey || previous.contains { $0.baseKey == baseKey }
    }

    init() {}

    init(data: Data) throws { self = try JSONDecoder().decode(SessionRecord.self, from: data) }

    var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }
}

/// Another device's published keys, enough to start a session with it.
public struct PreKeyBundle: Sendable {
    public var registrationID: UInt32
    public var identityKey: Data
    public var signedPreKeyID: UInt32
    public var signedPreKey: Data
    public var signedPreKeySignature: Data
    public var preKeyID: UInt32?
    public var preKey: Data?
}

/// An encrypted message and how the envelope names its kind.
public struct SignalCiphertext: Sendable {
    /// `pkmsg` (carries what the receiver needs to build the session) or `msg`.
    public var type: String
    public var data: Data
}

extension SessionState {
    /// The initiator's side, from the other device's bundle.
    static func initiate(bundle: PreKeyBundle, identity: KeyPair, registrationID: UInt32) throws -> SessionState {
        guard Curve.verify(
            publicKey: bundle.identityKey, message: Curve.typed(bundle.signedPreKey), signature: bundle.signedPreKeySignature)
        else { throw SignalError("the signed pre-key's signature does not verify") }
        let base = KeyPair()
        var secret = Data(repeating: 0xFF, count: 32)
        secret += try identity.sharedSecret(with: bundle.signedPreKey)
        secret += try base.sharedSecret(with: bundle.identityKey)
        secret += try base.sharedSecret(with: bundle.signedPreKey)
        if let preKey = bundle.preKey { secret += try base.sharedSecret(with: preKey) }
        let derived = Hash.hkdf(secret, info: Data("WhisperText".utf8), length: 64)

        let sending = KeyPair()
        let step = Signal.ratchetRoot(derived.prefix(32), try sending.sharedSecret(with: bundle.signedPreKey))
        var state = SessionState(
            localIdentity: identity.publicKey, remoteIdentity: bundle.identityKey, rootKey: step.root, senderRatchet: sending,
            senderChain: ChainKey(key: step.chain, index: 0), localRegistrationID: registrationID, baseKey: base.publicKey)
        state.receiverChains = [ReceiverChain(ratchetKey: bundle.signedPreKey, chain: ChainKey(key: Data(derived.suffix(32)), index: 0))]
        state.remoteRegistrationID = bundle.registrationID
        state.pending = PendingPreKey(preKeyID: bundle.preKeyID, signedPreKeyID: bundle.signedPreKeyID, baseKey: base.publicKey)
        return state
    }

    /// The receiver's side, from the first (pre-key) message.
    static func respond(
        identity: KeyPair, registrationID: UInt32, signedPreKey: KeyPair, oneTimePreKey: KeyPair?, theirIdentity: Data, theirBaseKey: Data
    ) throws -> SessionState {
        var secret = Data(repeating: 0xFF, count: 32)
        secret += try signedPreKey.sharedSecret(with: theirIdentity)
        secret += try identity.sharedSecret(with: theirBaseKey)
        secret += try signedPreKey.sharedSecret(with: theirBaseKey)
        if let oneTimePreKey { secret += try oneTimePreKey.sharedSecret(with: theirBaseKey) }
        let derived = Hash.hkdf(secret, info: Data("WhisperText".utf8), length: 64)
        return SessionState(
            localIdentity: identity.publicKey, remoteIdentity: theirIdentity, rootKey: derived.prefix(32), senderRatchet: signedPreKey,
            senderChain: ChainKey(key: Data(derived.suffix(32)), index: 0), localRegistrationID: registrationID, baseKey: theirBaseKey)
    }

    mutating func encrypt(_ plaintext: Data) throws -> SignalCiphertext {
        let keys = senderChain.messageKeys
        let ciphertext = try AESCBC.encrypt(plaintext, key: keys.cipherKey, iv: keys.iv)
        var message = Data([Signal.versionByte])
        message += ProtoWriter { w in
            w.bytes(1, Curve.typed(senderRatchet.publicKey))
            w.uint(2, senderChain.index)
            w.uint(3, previousCounter)
            w.bytes(4, ciphertext)
        }.data
        message += Self.mac(keys.macKey, sender: localIdentity, receiver: remoteIdentity, message)
        senderChain = senderChain.next
        guard let pending else { return SignalCiphertext(type: "msg", data: message) }
        var wrapped = Data([Signal.versionByte])
        wrapped += ProtoWriter { w in
            w.uint(1, pending.preKeyID)
            w.bytes(2, Curve.typed(pending.baseKey))
            w.bytes(3, Curve.typed(localIdentity))
            w.bytes(4, message)
            w.uint(5, localRegistrationID)
            w.uint(6, pending.signedPreKeyID)
        }.data
        return SignalCiphertext(type: "pkmsg", data: wrapped)
    }

    static func mac(_ key: Data, sender: Data, receiver: Data, _ message: Data) -> Data {
        Hash.hmacSHA256(key: key, Curve.typed(sender), Curve.typed(receiver), message).prefix(Signal.macLength)
    }

    /// Decrypts a `SignalMessage`; the state changes only if it authenticates.
    mutating func decrypt(_ message: Data) throws -> Data {
        guard message.count > 1 + Signal.macLength, let first = message.first else { throw SignalError("message too short") }
        guard first >> 4 == Signal.version else { throw SignalError("unsupported Signal message version \(first >> 4)") }
        let body = message.dropLast(Signal.macLength)
        let fields = try ProtoMessage(Data(body.dropFirst()))
        guard let ratchet = fields.bytes(1), let counter = fields.uint(2), let ciphertext = fields.bytes(4) else {
            throw SignalError("incomplete Signal message")
        }
        let theirRatchet = try Curve.untyped(ratchet)
        var working = self
        let chainIndex = try working.receiverChain(for: theirRatchet)
        let keys = try working.messageKeys(chain: chainIndex, counter: UInt32(truncatingIfNeeded: counter))
        let expected = Self.mac(keys.macKey, sender: remoteIdentity, receiver: localIdentity, Data(body))
        guard Hash.constantTimeEqual(expected, Data(message.suffix(Signal.macLength))) else { throw SignalError("bad MAC") }
        let plaintext = try AESCBC.decrypt(ciphertext, key: keys.cipherKey, iv: keys.iv)
        working.pending = nil
        self = working
        return plaintext
    }

    /// The index of the chain for their ratchet key, stepping the ratchet when the key is new.
    private mutating func receiverChain(for theirRatchet: Data) throws -> Int {
        if let index = receiverChains.firstIndex(where: { $0.ratchetKey == theirRatchet }) { return index }
        let receiving = Signal.ratchetRoot(rootKey, try senderRatchet.sharedSecret(with: theirRatchet))
        let ours = KeyPair()
        let sending = Signal.ratchetRoot(receiving.root, try ours.sharedSecret(with: theirRatchet))
        rootKey = sending.root
        receiverChains.append(ReceiverChain(ratchetKey: theirRatchet, chain: ChainKey(key: receiving.chain, index: 0)))
        if receiverChains.count > 5 { receiverChains.removeFirst(receiverChains.count - 5) }
        previousCounter = senderChain.index > 0 ? senderChain.index - 1 : 0
        senderRatchet = ours
        senderChain = ChainKey(key: sending.chain, index: 0)
        return receiverChains.count - 1
    }

    private mutating func messageKeys(chain index: Int, counter: UInt32) throws -> MessageKeys {
        var chain = receiverChains[index]
        defer { receiverChains[index] = chain }
        if chain.chain.index > counter {
            guard let position = chain.skipped.firstIndex(where: { $0.index == counter }) else {
                throw SignalError("message \(counter) was already decrypted")
            }
            return chain.skipped.remove(at: position)
        }
        guard counter - chain.chain.index <= Signal.maxSkip else { throw SignalError("message is too far ahead") }
        while chain.chain.index < counter {
            chain.skipped.append(chain.chain.messageKeys)
            chain.chain = chain.chain.next
        }
        if chain.skipped.count > Int(Signal.maxSkip) { chain.skipped.removeFirst(chain.skipped.count - Int(Signal.maxSkip)) }
        let keys = chain.chain.messageKeys
        chain.chain = chain.chain.next
        return keys
    }
}

/// A pre-key message's fields.
struct PreKeyMessage {
    var preKeyID: UInt32?
    var signedPreKeyID: UInt32
    var baseKey: Data
    var identityKey: Data
    var message: Data
    var registrationID: UInt32

    init(_ data: Data) throws {
        guard let first = data.first, first >> 4 == Signal.version else { throw SignalError("unsupported pre-key message version") }
        let fields = try ProtoMessage(Data(data.dropFirst()))
        guard let base = fields.bytes(2), let identity = fields.bytes(3), let message = fields.bytes(4), let signed = fields.uint(6) else {
            throw SignalError("incomplete pre-key message")
        }
        preKeyID = fields.uint(1).map { UInt32(truncatingIfNeeded: $0) }
        signedPreKeyID = UInt32(truncatingIfNeeded: signed)
        baseKey = try Curve.untyped(base)
        identityKey = try Curve.untyped(identity)
        self.message = message
        registrationID = UInt32(truncatingIfNeeded: fields.uint(5) ?? 0)
    }
}

/// Encrypts to and decrypts from other devices, keeping sessions in the store.
struct SessionCipher {
    let store: any WAStore
    let device: Device

    func hasSession(_ address: String) throws -> Bool {
        guard let data = try store.session(address: address) else { return false }
        return (try? SessionRecord(data: data))?.current != nil
    }

    func record(_ address: String) throws -> SessionRecord {
        guard let data = try store.session(address: address) else { return SessionRecord() }
        return (try? SessionRecord(data: data)) ?? SessionRecord()
    }

    /// Starts a new session from a bundle (replacing the current one).
    func process(bundle: PreKeyBundle, address: String) throws {
        var record = try record(address)
        let state = try SessionState.initiate(bundle: bundle, identity: device.identityKey, registrationID: device.registrationID)
        record.archiveCurrent()
        record.current = state
        try store.saveIdentity(address: address, key: bundle.identityKey)
        try store.saveSession(address: address, record: record.data)
    }

    func encrypt(_ plaintext: Data, to address: String) throws -> SignalCiphertext {
        var record = try record(address)
        guard var state = record.current else { throw SignalError("no session with \(address)") }
        let result = try state.encrypt(plaintext)
        record.current = state
        try store.saveSession(address: address, record: record.data)
        return result
    }

    func decrypt(message: Data, from address: String) throws -> Data {
        var record = try record(address)
        let plaintext = try Self.decrypt(message, with: &record)
        try store.saveSession(address: address, record: record.data)
        return plaintext
    }

    /// Tries the current session, then the ones it replaced (the one that works becomes current).
    private static func decrypt(_ message: Data, with record: inout SessionRecord) throws -> Data {
        var firstError: Error?
        if var state = record.current {
            do {
                let plaintext = try state.decrypt(message)
                record.current = state
                return plaintext
            } catch { firstError = error }
        }
        for index in record.previous.indices {
            var state = record.previous[index]
            if let plaintext = try? state.decrypt(message) {
                record.previous.remove(at: index)
                record.archiveCurrent()
                record.current = state
                return plaintext
            }
        }
        throw firstError ?? SignalError("no session")
    }

    func decrypt(preKeyMessage data: Data, from address: String) throws -> Data {
        let message = try PreKeyMessage(data)
        var record = try record(address)
        if !record.hasSession(baseKey: message.baseKey) {
            guard message.signedPreKeyID == device.signedPreKey.id else {
                throw SignalError("pre-key message for an unknown signed pre-key \(message.signedPreKeyID)")
            }
            var oneTime: KeyPair?
            if let id = message.preKeyID {
                guard let key = try store.preKey(id: id) else { throw SignalError("pre-key \(id) is not ours (or was used already)") }
                oneTime = try KeyPair(privateKey: key)
            }
            var state = try SessionState.respond(
                identity: device.identityKey, registrationID: device.registrationID, signedPreKey: device.signedPreKey.keyPair,
                oneTimePreKey: oneTime, theirIdentity: message.identityKey, theirBaseKey: message.baseKey)
            state.remoteRegistrationID = message.registrationID
            record.archiveCurrent()
            record.current = state
        }
        let plaintext = try Self.decrypt(message.message, with: &record)
        try store.saveIdentity(address: address, key: message.identityKey)
        try store.saveSession(address: address, record: record.data)
        if let id = message.preKeyID { try store.removePreKey(id: id) }
        return plaintext
    }
}
