import Foundation

/// Where a ``WAClient`` keeps what must outlive the process: the device's keys, Signal sessions, and what it has
/// learned about other people's devices. Called from the client's actor, one call at a time.
public protocol WAStore: Sendable {
    func loadDevice() throws -> Device?
    func saveDevice(_ device: Device) throws
    /// Forgets everything tied to the current pairing.
    func reset() throws

    func saveIdentity(address: String, key: Data) throws
    func identity(address: String) throws -> Data?

    func session(address: String) throws -> Data?
    func saveSession(address: String, record: Data) throws
    func deleteSession(address: String) throws

    func savePreKeys(_ keys: [(id: UInt32, privateKey: Data)]) throws
    func preKey(id: UInt32) throws -> Data?
    func removePreKey(id: UInt32) throws
    func markPreKeysUploaded(upTo id: UInt32) throws
    func unuploadedPreKeys() throws -> [(id: UInt32, privateKey: Data)]
    func uploadedPreKeyCount() throws -> Int

    func senderKey(group: String, sender: String) throws -> Data?
    func saveSenderKey(group: String, sender: String, record: Data) throws

    func saveLIDMapping(lid: JID, phone: JID) throws
    func phone(forLID lid: JID) throws -> JID?
    func lid(forPhone phone: JID) throws -> JID?

    func saveAppStateKey(id: Data, key: Data) throws

    /// The token a contact issued, which WhatsApp wants on messages to them.
    func savePrivacyToken(user: JID, token: Data, date: Date) throws
    func privacyToken(user: JID) throws -> (token: Data, date: Date)?
    func appStateKey(id: Data) throws -> Data?
    /// How far an app state collection has been read (nil: never).
    func appStateVersion(collection: String) throws -> UInt64?
    func saveAppStateVersion(collection: String, version: UInt64) throws
}

/// A store that lives in memory: tests and one-off runs.
public final class MemoryWAStore: WAStore, @unchecked Sendable {
    private let lock = NSLock()
    private var device: Device?
    private var identities: [String: Data] = [:]
    private var sessions: [String: Data] = [:]
    private var preKeys: [UInt32: (key: Data, uploaded: Bool)] = [:]
    private var senderKeys: [String: Data] = [:]
    private var lidToPhone: [JID: JID] = [:]
    private var phoneToLID: [JID: JID] = [:]
    private var appStateKeys: [Data: Data] = [:]
    private var appStateVersions: [String: UInt64] = [:]
    private var privacyTokens: [JID: (token: Data, date: Date)] = [:]

    public init() {}

    public func loadDevice() throws -> Device? { lock.withLock { device } }
    public func saveDevice(_ device: Device) throws { lock.withLock { self.device = device } }
    public func reset() throws {
        lock.withLock {
            device = nil
            identities = [:]
            sessions = [:]
            preKeys = [:]
            senderKeys = [:]
            privacyTokens = [:]
            appStateKeys = [:]
            appStateVersions = [:]
        }
    }

    public func saveIdentity(address: String, key: Data) throws { lock.withLock { identities[address] = key } }
    public func identity(address: String) throws -> Data? { lock.withLock { identities[address] } }

    public func session(address: String) throws -> Data? { lock.withLock { sessions[address] } }
    public func saveSession(address: String, record: Data) throws { lock.withLock { sessions[address] = record } }
    public func deleteSession(address: String) throws { lock.withLock { sessions[address] = nil } }

    public func savePreKeys(_ keys: [(id: UInt32, privateKey: Data)]) throws {
        lock.withLock { for key in keys { preKeys[key.id] = (key.privateKey, false) } }
    }
    public func preKey(id: UInt32) throws -> Data? { lock.withLock { preKeys[id]?.key } }
    public func removePreKey(id: UInt32) throws { lock.withLock { preKeys[id] = nil } }
    public func markPreKeysUploaded(upTo id: UInt32) throws {
        lock.withLock { for key in preKeys.keys where key <= id { preKeys[key]?.uploaded = true } }
    }
    public func unuploadedPreKeys() throws -> [(id: UInt32, privateKey: Data)] {
        lock.withLock { preKeys.filter { !$0.value.uploaded }.map { ($0.key, $0.value.key) }.sorted { $0.0 < $1.0 } }
    }
    public func uploadedPreKeyCount() throws -> Int { lock.withLock { preKeys.values.filter(\.uploaded).count } }

    public func senderKey(group: String, sender: String) throws -> Data? { lock.withLock { senderKeys[group + "\n" + sender] } }
    public func saveSenderKey(group: String, sender: String, record: Data) throws {
        lock.withLock { senderKeys[group + "\n" + sender] = record }
    }

    public func saveLIDMapping(lid: JID, phone: JID) throws {
        lock.withLock {
            lidToPhone[lid] = phone
            phoneToLID[phone] = lid
        }
    }
    public func phone(forLID lid: JID) throws -> JID? { lock.withLock { lidToPhone[lid] } }
    public func lid(forPhone phone: JID) throws -> JID? { lock.withLock { phoneToLID[phone] } }

    public func savePrivacyToken(user: JID, token: Data, date: Date) throws { lock.withLock { privacyTokens[user] = (token, date) } }
    public func privacyToken(user: JID) throws -> (token: Data, date: Date)? { lock.withLock { privacyTokens[user] } }

    public func saveAppStateKey(id: Data, key: Data) throws { lock.withLock { appStateKeys[id] = key } }
    public func appStateKey(id: Data) throws -> Data? { lock.withLock { appStateKeys[id] } }
    public func appStateVersion(collection: String) throws -> UInt64? { lock.withLock { appStateVersions[collection] } }
    public func saveAppStateVersion(collection: String, version: UInt64) throws { lock.withLock { appStateVersions[collection] = version } }
}
