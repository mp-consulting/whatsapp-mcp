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
    func removeSenderKey(group: String, sender: String) throws

    func saveLIDMapping(lid: JID, phone: JID) throws
    func phone(forLID lid: JID) throws -> JID?
    func lid(forPhone phone: JID) throws -> JID?

    /// `date`: when the phone made the key, or last signed something with it. The newest one signs what this device writes.
    func saveAppStateKey(id: Data, key: Data, date: Date?) throws
    func markAppStateKeyUsed(id: Data, at date: Date) throws
    func latestAppStateKeyID() throws -> Data?

    /// The token a contact issued, which WhatsApp wants on messages to them.
    func savePrivacyToken(user: JID, token: Data, date: Date) throws
    func privacyToken(user: JID) throws -> (token: Data, date: Date)?
    func appStateKey(id: Data) throws -> Data?
    /// When the phone was last asked for a key this device lacks.
    func appStateKeyAsked(id: Data) throws -> Date?
    func saveAppStateKeyAsked(id: Data, at: Date) throws
    /// How far an app state collection has been read, and its hash there (nil: never).
    func appState(collection: String) throws -> AppStateHash?
    /// The value filed under an index of a collection.
    func appStateValueMAC(collection: String, index: Data) throws -> Data?
    /// Moves a collection on: `filed` has a value per changed index, or nil where it is gone. `replacing` drops what was filed before.
    func saveAppState(collection: String, state: AppStateHash, filed: [Data: Data?], replacing: Bool) throws
    func resetAppState(collection: String) throws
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
    private var appStateKeyDates: [Data: Date] = [:]
    private var appStates: [String: AppStateHash] = [:]
    private var appStateMACs: [String: [Data: Data]] = [:]
    private var appStateAsked: [Data: Date] = [:]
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
            appStateKeyDates = [:]
            appStates = [:]
            appStateMACs = [:]
            appStateAsked = [:]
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
    public func removeSenderKey(group: String, sender: String) throws { lock.withLock { senderKeys[group + "\n" + sender] = nil } }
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

    public func saveAppStateKey(id: Data, key: Data, date: Date?) throws {
        lock.withLock {
            appStateKeys[id] = key
            if let date { appStateKeyDates[id] = max(date, appStateKeyDates[id] ?? .distantPast) }
        }
    }
    public func markAppStateKeyUsed(id: Data, at date: Date) throws {
        lock.withLock { if appStateKeys[id] != nil { appStateKeyDates[id] = max(date, appStateKeyDates[id] ?? .distantPast) } }
    }
    public func latestAppStateKeyID() throws -> Data? {
        lock.withLock {
            appStateKeys.keys.max { a, b in
                let (x, y) = (appStateKeyDates[a] ?? .distantPast, appStateKeyDates[b] ?? .distantPast)
                return x != y ? x < y : a.suffix(4).lexicographicallyPrecedes(b.suffix(4))
            }
        }
    }
    public func appStateKey(id: Data) throws -> Data? { lock.withLock { appStateKeys[id] } }
    public func appStateKeyAsked(id: Data) throws -> Date? { lock.withLock { appStateAsked[id] } }
    public func saveAppStateKeyAsked(id: Data, at: Date) throws { lock.withLock { appStateAsked[id] = at } }
    public func appState(collection: String) throws -> AppStateHash? { lock.withLock { appStates[collection] } }
    public func appStateValueMAC(collection: String, index: Data) throws -> Data? { lock.withLock { appStateMACs[collection]?[index] } }
    public func saveAppState(collection: String, state: AppStateHash, filed: [Data: Data?], replacing: Bool) throws {
        lock.withLock {
            appStates[collection] = state
            var macs = replacing ? [:] : appStateMACs[collection] ?? [:]
            for (index, value) in filed { macs[index] = value }
            appStateMACs[collection] = macs
        }
    }
    public func resetAppState(collection: String) throws {
        lock.withLock {
            appStates[collection] = nil
            appStateMACs[collection] = nil
        }
    }
}
