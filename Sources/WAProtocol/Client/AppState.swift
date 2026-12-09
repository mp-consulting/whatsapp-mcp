import Foundation

// App state sync: what the phone keeps besides messages (the address book, mute, pin, archive) reaches linked
// devices as encrypted "mutations" in named collections. This reads the contacts collection. After whatsmeow's
// appstate package; unlike it, the collection hashes (LTHash, snapshot and patch MACs) are not checked: each
// mutation's own MACs are, with keys only this account's devices hold.

/// A name from the phone's address book.
public struct SyncedContact: Sendable, Equatable {
    /// The address the phone filed the contact under (a number, or a hidden id).
    public var jid: JID
    /// The other address of the same person, when the phone gave it.
    public var otherJID: JID?
    /// Nil when the contact was removed from the address book.
    public var fullName: String?
    public var firstName: String?
}

/// The five keys one app state sync key expands to.
struct AppStateKeys {
    var index: Data
    var valueEncryption: Data
    var valueMAC: Data
    var snapshotMAC: Data
    var patchMAC: Data

    init(keyData: Data) {
        let expanded = Hash.hkdf(keyData, info: Data("WhatsApp Mutation Keys".utf8), length: 160)
        index = expanded.subdata(in: 0..<32)
        valueEncryption = expanded.subdata(in: 32..<64)
        valueMAC = expanded.subdata(in: 64..<96)
        snapshotMAC = expanded.subdata(in: 96..<128)
        patchMAC = expanded.subdata(in: 128..<160)
    }

    /// The MAC that closes a mutation's value: over the operation, the key id, the IV and ciphertext, and a length.
    func contentMAC(operation: AppStateMutation.Operation, content: Data, keyID: Data) -> Data {
        let length = Data.bigEndian(UInt32(0)) + Data.bigEndian(UInt32(keyID.count + 1))
        return Hash.hmacSHA512(key: valueMAC, Data([operation.rawValue + 1]), keyID, content, length).prefix(32)
    }

    func indexMAC(_ index: Data) -> Data { Hash.hmacSHA256(key: self.index, index) }
}

/// One change in a collection, still encrypted.
struct AppStateMutation {
    enum Operation: UInt8 {
        case set = 0
        case remove = 1
    }

    var operation: Operation
    var indexMAC: Data
    var value: Data
    var keyID: Data

    /// From a `SyncdRecord` (index 1, value 2, key id 3; each a message with the bytes in field 1).
    init?(record: ProtoMessage, operation: Operation) {
        guard let value = record.message(2)?.bytes(1), let keyID = record.message(3)?.bytes(1) else { return nil }
        self.operation = operation
        indexMAC = record.message(1)?.bytes(1) ?? Data()
        self.value = value
        self.keyID = keyID
    }

    /// What it says, once its MACs hold: the index (a JSON array such as `["contact", "<jid>"]`) and the action.
    func open(with keys: AppStateKeys) throws -> (index: [String], action: ProtoMessage) {
        guard value.count > 48 else { throw WAError("an app state mutation is too short") }
        let content = Data(value.dropLast(32))
        guard Hash.constantTimeEqual(keys.contentMAC(operation: operation, content: content, keyID: keyID), Data(value.suffix(32))) else {
            throw WAError("an app state mutation does not match its key")
        }
        let plaintext = try AESCBC.decrypt(Data(content.dropFirst(16)), key: keys.valueEncryption, iv: Data(content.prefix(16)))
        let data = try ProtoMessage(plaintext)  // SyncActionData: index 1, value 2
        guard let rawIndex = data.bytes(1), Hash.constantTimeEqual(keys.indexMAC(rawIndex), indexMAC) else {
            throw WAError("an app state mutation is filed under another index")
        }
        guard let index = try JSONSerialization.jsonObject(with: rawIndex) as? [String] else { throw WAError("an app state index is not a list") }
        return (index, try data.message(2) ?? ProtoMessage(Data()))
    }

    /// Seals an action the way the phone does (tests, and the in-memory other end).
    static func seal(index: [String], action: Data, operation: Operation, keyID: Data, keys: AppStateKeys, iv: Data = Random.bytes(16)) throws -> ProtoWriter {
        let rawIndex = try JSONSerialization.data(withJSONObject: index)
        let plaintext = ProtoWriter { writer in
            writer.bytes(1, rawIndex)
            writer.bytes(2, action)
            writer.int(4, 2)
        }.data
        let content = iv + (try AESCBC.encrypt(plaintext, key: keys.valueEncryption, iv: iv))
        let value = content + keys.contentMAC(operation: operation, content: content, keyID: keyID)
        return ProtoWriter { record in
            record.message(1) { $0.bytes(1, keys.indexMAC(rawIndex)) }
            record.message(2) { $0.bytes(1, value) }
            record.message(3) { $0.bytes(1, keyID) }
        }
    }
}

/// What one answer to a collection request holds.
struct AppStatePatchList {
    var version: UInt64?
    var mutations: [AppStateMutation] = []
    var hasMore = false

    /// The contacts in a list of opened mutations; anything else (mute, pin, settings) is passed over.
    static func contacts(in mutations: [AppStateMutation], keys: (Data) throws -> AppStateKeys?) -> (contacts: [SyncedContact], unreadable: Int) {
        var contacts: [SyncedContact] = []
        var unreadable = 0
        for mutation in mutations {
            guard let key = try? keys(mutation.keyID), let opened = try? mutation.open(with: key) else {
                unreadable += 1
                continue
            }
            guard opened.index.count >= 2, opened.index[0] == "contact" || opened.index[0] == "lid_contact", let jid = JID(opened.index[1]) else {
                continue
            }
            var contact = SyncedContact(jid: jid.nonAD)
            if mutation.operation == .set {
                // ContactAction is field 3 (full name 1, first name 2, hidden id 3, number 5); LidContactAction is 61.
                if let action = opened.action.message(3) {
                    contact.fullName = action.string(1)
                    contact.firstName = action.string(2)
                    contact.otherJID = (action.string(jid.isLID ? 5 : 3)).flatMap { JID($0) }?.nonAD
                } else if let action = opened.action.message(61) {
                    contact.fullName = action.string(1)
                    contact.firstName = action.string(2)
                } else {
                    // Something else filed under a contact: only a removal may take a name away.
                    continue
                }
            }
            contacts.append(contact)
        }
        return (contacts, unreadable)
    }
}

extension WAClient {
    /// The collection that holds the address book.
    static let contactsCollection = "critical_unblock_low"

    /// Brings the address book up to date: everything the first time, then only what changed. Safe to call often.
    public func syncContacts() async {
        let name = Self.contactsCollection
        guard isLoggedIn else { return }
        if appStateSyncing.contains(name) {
            // A change that lands while a pass is running may be past what it fetched: go again afterwards.
            appStateAgain.insert(name)
            return
        }
        appStateSyncing.insert(name)
        defer { appStateSyncing.remove(name) }
        repeat {
            appStateAgain.remove(name)
            await syncContactsOnce()
        } while appStateAgain.contains(name) && isLoggedIn
    }

    /// Forgets how far the address book was read, so the next pass starts from the snapshot (what was read could not be kept).
    public func forgetContactsVersion() {
        try? store.saveAppStateVersion(collection: Self.contactsCollection, version: 0)
    }

    private func syncContactsOnce() async {
        let name = Self.contactsCollection
        do {
            var version = try store.appStateVersion(collection: name) ?? 0
            var wantsSnapshot = version == 0
            var total = 0
            var rounds = 0
            var hasMore = true
            while hasMore, rounds < 50 {
                rounds += 1
                let list = try await fetchAppState(name, from: version, snapshot: wantsSnapshot)
                let missing = Set(list.mutations.map(\.keyID)).filter { (try? store.appStateKey(id: $0)) ?? nil == nil }
                if !missing.isEmpty {
                    // The phone shares its keys at pairing; one made since has to be asked for. The answer starts this again.
                    await requestAppStateKeys(Array(missing))
                    log("contacts: waiting for \(missing.count) key\(missing.count == 1 ? "" : "s") from the phone")
                    return
                }
                var cache: [Data: AppStateKeys] = [:]
                let read = AppStatePatchList.contacts(in: list.mutations) { id in
                    if let known = cache[id] { return known }
                    guard let data = try self.store.appStateKey(id: id) else { return nil }
                    let keys = AppStateKeys(keyData: data)
                    cache[id] = keys
                    return keys
                }
                if !read.contacts.isEmpty { emit(.contacts(read.contacts)) }
                total += read.contacts.count
                if read.unreadable > 0 { log("contacts: \(read.unreadable) entries could not be read") }
                if let newer = list.version, newer > version {
                    version = newer
                    try store.saveAppStateVersion(collection: name, version: version)
                } else if list.mutations.isEmpty {
                    break
                }
                wantsSnapshot = false
                hasMore = list.hasMore
            }
            if total > 0 { log("contacts synced: \(total) changes, version \(version)") }
        } catch {
            log("contacts sync failed: \(error)")
        }
    }

    /// Asks for a collection: its snapshot, or the patches after `version`.
    func fetchAppState(_ name: String, from version: UInt64, snapshot: Bool) async throws -> AppStatePatchList {
        var attrs: [String: Node.Attr] = ["name": .string(name), "return_snapshot": .string(snapshot ? "true" : "false")]
        if !snapshot { attrs["version"] = .string(String(version)) }
        let reply = try await sendIQ(
            namespace: "w:sync:app:state", type: "set", content: [Node("sync", [:], [Node("collection", attrs)])])
        guard let collection = reply.child("sync")?.child("collection") else { throw WAError("WhatsApp sent no app state collection") }
        if collection.string("type") == "error" {
            throw WAError("WhatsApp refused the \(name) collection (\(collection.child("error")?.string("code") ?? "no code"))")
        }
        return try await Self.patchList(from: collection) { reference in try await self.downloadAppStateBlob(reference) }
    }

    /// Reads a `<collection>`: an optional snapshot (kept on the media servers) and patches, oldest first.
    static func patchList(from collection: Node, download: @Sendable (ProtoMessage) async throws -> Data) async throws -> AppStatePatchList {
        var list = AppStatePatchList()
        list.hasMore = collection.string("has_more_patches") == "true"
        if let raw = collection.child("snapshot")?.bytes {
            // SyncdSnapshot: version 1, records 2.
            let snapshot = try ProtoMessage(try await download(try ProtoMessage(raw)))
            list.version = snapshot.message(1)?.uint(1)
            list.mutations += snapshot.messages(2).compactMap { AppStateMutation(record: $0, operation: .set) }
        }
        for node in collection.child("patches")?.children(tagged: "patch") ?? [] {
            guard let raw = node.bytes else { continue }
            // SyncdPatch: version 1, mutations 2, external mutations 3.
            let patch = try ProtoMessage(raw)
            var mutations = patch.messages(2)
            if let external = patch.message(3) { mutations = try ProtoMessage(try await download(external)).messages(1) }
            for mutation in mutations {
                guard let record = mutation.message(2) else { continue }
                let operation = AppStateMutation.Operation(rawValue: UInt8(truncatingIfNeeded: mutation.uint(1) ?? 0)) ?? .set
                if let parsed = AppStateMutation(record: record, operation: operation) { list.mutations.append(parsed) }
            }
            if let version = patch.message(1)?.uint(1) { list.version = max(list.version ?? 0, version) }
        }
        return list
    }

    /// An `ExternalBlobReference` (media key 1, path 2, hashes 5 and 6), fetched and decrypted like a media file.
    func downloadAppStateBlob(_ reference: ProtoMessage) async throws -> Data {
        guard let key = reference.bytes(1), let path = reference.string(2) else { throw WAError("an app state file has no address") }
        let file = try await fetchEncrypted(directPath: path, encSHA256: reference.bytes(6), type: "md-app-state")
        let data = try MediaKeys(mediaKey: key, info: "WhatsApp App State Keys").open(file)
        if let expected = reference.bytes(5), Hash.sha256(data) != expected { throw WAError("an app state file does not match its hash") }
        return data
    }

    /// Asks the phone for app state keys this device does not hold. Each key is asked for at most once a day.
    func requestAppStateKeys(_ ids: [Data]) async {
        let now = Date()
        let wanted = ids.filter { now.timeIntervalSince(appStateKeyRequests[$0] ?? .distantPast) > 86_400 }
        guard !wanted.isEmpty, let phone = device.id?.nonAD else { return }
        for id in wanted { appStateKeyRequests[id] = now }
        // A protocol message (12) of type 7 with the request (8): key ids (1), each with its bytes (1).
        let message = ProtoWriter { writer in
            writer.message(12) { control in
                control.uint(2, UInt64(7))
                control.message(8) { request in
                    for id in wanted { request.message(1) { $0.bytes(1, id) } }
                }
            }
        }.data
        do {
            let (nodes, usedPreKey) = try await encrypt(for: [phone]) { _ in message }
            guard let enc = nodes.first?.child("enc") else { throw WAError("no session with the phone") }
            let id = newMessageID()
            var content = [Node("meta", ["appdata": "default"]), enc]
            if usedPreKey, let account = device.account { content.append(Node("device-identity", [:], account)) }
            _ = try await request(
                Node("message", ["id": .string(id), "type": "text", "category": "peer", "to": .jid(phone), "push_priority": "high"], content), id: id)
        } catch {
            log("asking the phone for contact keys failed: \(error)")
        }
    }
}
