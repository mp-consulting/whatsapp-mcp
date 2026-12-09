import Foundation
import WAProtocol
import WhatsAppStore

/// The linked device's keys and Signal sessions, in a SQLite file only this user can read.
public final class SessionStore: WAStore, @unchecked Sendable {
    private let db: SQLiteConnection
    private let lock = NSLock()

    public init(path: String) throws {
        let folder = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        db = try SQLiteConnection(path: path, readOnly: false, create: true)
        try db.execute(
            """
            PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;
            CREATE TABLE IF NOT EXISTS device(id INTEGER PRIMARY KEY CHECK (id = 1), json BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS identities(address TEXT PRIMARY KEY, key BLOB NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS sessions(address TEXT PRIMARY KEY, record BLOB NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS pre_keys(id INTEGER PRIMARY KEY, key BLOB NOT NULL, uploaded INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS sender_keys(group_id TEXT NOT NULL, sender TEXT NOT NULL, record BLOB NOT NULL,
                PRIMARY KEY(group_id, sender)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS lid_map(lid TEXT PRIMARY KEY, phone TEXT NOT NULL) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS lid_map_phone ON lid_map(phone);
            CREATE TABLE IF NOT EXISTS app_state_keys(id BLOB PRIMARY KEY, key BLOB NOT NULL) WITHOUT ROWID;
            DROP TABLE IF EXISTS app_state_versions;
            CREATE TABLE IF NOT EXISTS app_state(name TEXT PRIMARY KEY, version INTEGER NOT NULL, hash BLOB NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS app_state_macs(
                name TEXT NOT NULL, index_mac BLOB NOT NULL, value_mac BLOB NOT NULL, PRIMARY KEY(name, index_mac)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS app_state_key_requests(id BLOB PRIMARY KEY, ts INTEGER NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS privacy_tokens(user TEXT PRIMARY KEY, token BLOB NOT NULL, ts INTEGER NOT NULL) WITHOUT ROWID;
            """)
        // Added later: when a key was made or last seen in use (0: not known).
        try? db.execute("ALTER TABLE app_state_keys ADD COLUMN ts INTEGER NOT NULL DEFAULT 0")
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path + suffix) }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    public func loadDevice() throws -> Device? {
        try locked {
            guard let data = try db.first("SELECT json FROM device WHERE id = 1", [], { $0.data(0) }) ?? nil else { return nil }
            return try JSONDecoder().decode(Device.self, from: data)
        }
    }

    public func saveDevice(_ device: Device) throws {
        let data = try JSONEncoder().encode(device)
        try locked { try db.run("INSERT OR REPLACE INTO device(id, json) VALUES (1, ?)", [.blob(data)]) }
    }

    public func reset() throws {
        try locked {
            try db.execute(
                """
                DELETE FROM device; DELETE FROM identities; DELETE FROM sessions; DELETE FROM pre_keys; DELETE FROM sender_keys;
                DELETE FROM lid_map; DELETE FROM app_state_keys; DELETE FROM app_state; DELETE FROM app_state_macs;
                DELETE FROM app_state_key_requests; DELETE FROM privacy_tokens;
                """)
        }
    }

    public func saveIdentity(address: String, key: Data) throws {
        try locked { try db.run("INSERT OR REPLACE INTO identities(address, key) VALUES (?, ?)", [.text(address), .blob(key)]) }
    }

    public func identity(address: String) throws -> Data? {
        try locked { try db.first("SELECT key FROM identities WHERE address = ?", [.text(address)], { $0.data(0) }) ?? nil }
    }

    public func session(address: String) throws -> Data? {
        try locked { try db.first("SELECT record FROM sessions WHERE address = ?", [.text(address)], { $0.data(0) }) ?? nil }
    }

    public func saveSession(address: String, record: Data) throws {
        try locked { try db.run("INSERT OR REPLACE INTO sessions(address, record) VALUES (?, ?)", [.text(address), .blob(record)]) }
    }

    public func deleteSession(address: String) throws {
        try locked { try db.run("DELETE FROM sessions WHERE address = ?", [.text(address)]) }
    }

    public func savePreKeys(_ keys: [(id: UInt32, privateKey: Data)]) throws {
        try locked {
            try db.transaction {
                for key in keys {
                    try db.run("INSERT OR REPLACE INTO pre_keys(id, key, uploaded) VALUES (?, ?, 0)", [.int(Int64(key.id)), .blob(key.privateKey)])
                }
            }
        }
    }

    public func preKey(id: UInt32) throws -> Data? {
        try locked { try db.first("SELECT key FROM pre_keys WHERE id = ?", [.int(Int64(id))], { $0.data(0) }) ?? nil }
    }

    public func removePreKey(id: UInt32) throws {
        try locked { try db.run("DELETE FROM pre_keys WHERE id = ?", [.int(Int64(id))]) }
    }

    public func markPreKeysUploaded(upTo id: UInt32) throws {
        try locked { try db.run("UPDATE pre_keys SET uploaded = 1 WHERE id <= ?", [.int(Int64(id))]) }
    }

    public func unuploadedPreKeys() throws -> [(id: UInt32, privateKey: Data)] {
        try locked {
            try db.all("SELECT id, key FROM pre_keys WHERE uploaded = 0 ORDER BY id", []) { (id: UInt32($0.int(0)), privateKey: $0.data(1) ?? Data()) }
        }
    }

    public func uploadedPreKeyCount() throws -> Int {
        try locked { Int(try db.scalarInt("SELECT COUNT(*) FROM pre_keys WHERE uploaded = 1") ?? 0) }
    }

    public func removeSenderKey(group: String, sender: String) throws {
        try locked { try db.run("DELETE FROM sender_keys WHERE group_id = ? AND sender = ?", [.text(group), .text(sender)]) }
    }

    public func senderKey(group: String, sender: String) throws -> Data? {
        try locked {
            try db.first("SELECT record FROM sender_keys WHERE group_id = ? AND sender = ?", [.text(group), .text(sender)], { $0.data(0) }) ?? nil
        }
    }

    public func saveSenderKey(group: String, sender: String, record: Data) throws {
        try locked {
            try db.run("INSERT OR REPLACE INTO sender_keys(group_id, sender, record) VALUES (?, ?, ?)", [.text(group), .text(sender), .blob(record)])
        }
    }

    /// Called when a hidden id is matched to a phone number for the first time.
    public var onNewMapping: (@Sendable (_ lid: JID, _ phone: JID) -> Void)?

    public func saveLIDMapping(lid: JID, phone: JID) throws {
        let isNew = try locked { () -> Bool in
            let known = try db.first("SELECT phone FROM lid_map WHERE lid = ?", [.text(lid.description)], { $0.string(0) })
            guard known != phone.description else { return false }
            try db.run("INSERT OR REPLACE INTO lid_map(lid, phone) VALUES (?, ?)", [.text(lid.description), .text(phone.description)])
            return true
        }
        if isNew { onNewMapping?(lid, phone) }
    }

    public func phone(forLID lid: JID) throws -> JID? {
        try locked { try db.first("SELECT phone FROM lid_map WHERE lid = ?", [.text(lid.description)], { JID($0.string(0)) }) ?? nil }
    }

    public func lid(forPhone phone: JID) throws -> JID? {
        try locked { try db.first("SELECT lid FROM lid_map WHERE phone = ?", [.text(phone.description)], { JID($0.string(0)) }) ?? nil }
    }

    public func saveAppStateKey(id: Data, key: Data, date: Date?) throws {
        try locked {
            try db.run(
                "INSERT INTO app_state_keys(id, key, ts) VALUES (?1, ?2, ?3) ON CONFLICT(id) DO UPDATE SET key = ?2, ts = MAX(ts, ?3)",
                [.blob(id), .blob(key), .int(Int64(date?.timeIntervalSince1970 ?? 0))])
        }
    }

    public func markAppStateKeyUsed(id: Data, at date: Date) throws {
        try locked { try db.run("UPDATE app_state_keys SET ts = MAX(ts, ?) WHERE id = ?", [.int(Int64(date.timeIntervalSince1970)), .blob(id)]) }
    }

    /// The newest key: by date, then by the counter a key id ends with.
    public func latestAppStateKeyID() throws -> Data? {
        try locked { try db.first("SELECT id FROM app_state_keys ORDER BY ts DESC, substr(id, -4) DESC LIMIT 1", [], { $0.data(0) }) ?? nil }
    }

    public func appStateKey(id: Data) throws -> Data? {
        try locked { try db.first("SELECT key FROM app_state_keys WHERE id = ?", [.blob(id)], { $0.data(0) }) ?? nil }
    }

    public func appStateKeyAsked(id: Data) throws -> Date? {
        try locked {
            try db.first("SELECT ts FROM app_state_key_requests WHERE id = ?", [.blob(id)], { Date(timeIntervalSince1970: TimeInterval($0.int(0))) })
        }
    }

    public func saveAppStateKeyAsked(id: Data, at: Date) throws {
        try locked {
            try db.run("INSERT OR REPLACE INTO app_state_key_requests(id, ts) VALUES (?, ?)", [.blob(id), .int(Int64(at.timeIntervalSince1970))])
        }
    }

    public func appState(collection: String) throws -> AppStateHash? {
        try locked {
            try db.first("SELECT version, hash FROM app_state WHERE name = ?", [.text(collection)]) {
                AppStateHash(version: UInt64(max(0, $0.int(0))), hash: $0.data(1) ?? Data(count: 128))
            }
        }
    }

    public func appStateValueMAC(collection: String, index: Data) throws -> Data? {
        try locked {
            try db.first("SELECT value_mac FROM app_state_macs WHERE name = ? AND index_mac = ?", [.text(collection), .blob(index)], { $0.data(0) }) ?? nil
        }
    }

    public func saveAppState(collection: String, state: AppStateHash, filed: [Data: Data?], replacing: Bool) throws {
        try locked {
            try db.transaction {
                if replacing { try db.run("DELETE FROM app_state_macs WHERE name = ?", [.text(collection)]) }
                for (index, value) in filed {
                    if let value {
                        try db.run(
                            "INSERT OR REPLACE INTO app_state_macs(name, index_mac, value_mac) VALUES (?, ?, ?)",
                            [.text(collection), .blob(index), .blob(value)])
                    } else {
                        try db.run("DELETE FROM app_state_macs WHERE name = ? AND index_mac = ?", [.text(collection), .blob(index)])
                    }
                }
                try db.run(
                    "INSERT OR REPLACE INTO app_state(name, version, hash) VALUES (?, ?, ?)",
                    [.text(collection), .int(Int64(state.version)), .blob(state.hash)])
            }
        }
    }

    public func resetAppState(collection: String) throws {
        try locked {
            try db.run("DELETE FROM app_state WHERE name = ?", [.text(collection)])
            try db.run("DELETE FROM app_state_macs WHERE name = ?", [.text(collection)])
        }
    }

    public func savePrivacyToken(user: JID, token: Data, date: Date) throws {
        try locked {
            try db.run(
                "INSERT OR REPLACE INTO privacy_tokens(user, token, ts) VALUES (?, ?, ?)",
                [.text(user.description), .blob(token), .int(Int64(date.timeIntervalSince1970))])
        }
    }

    public func privacyToken(user: JID) throws -> (token: Data, date: Date)? {
        try locked {
            try db.first("SELECT token, ts FROM privacy_tokens WHERE user = ?", [.text(user.description)]) {
                (token: $0.data(0) ?? Data(), date: Date(timeIntervalSince1970: TimeInterval($0.int(1))))
            }
        }
    }
}
