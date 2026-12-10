import Foundation

// App state sync: what the phone keeps besides messages (the address book, mute, pin, archive, read marks) reaches
// linked devices as encrypted "mutations" in named collections. After whatsmeow's appstate package: each mutation's
// own MACs are checked, and so is the hash of the whole collection (LTHash, snapshot and patch MACs), which shows
// a patch that went missing.

/// A name from the phone's address book.
public struct SyncedContact: Sendable, Equatable {
    /// The address the phone filed the contact under (a number, or a hidden id).
    public var jid: JID
    /// The other address of the same person, when the phone gave it.
    public var otherJID: JID?
    /// Nil when the contact was removed from the address book.
    public var fullName: String?
    public var firstName: String?

    public init(jid: JID, otherJID: JID? = nil, fullName: String? = nil, firstName: String? = nil) {
        self.jid = jid
        self.otherJID = otherJID
        self.fullName = fullName
        self.firstName = firstName
    }
}

/// Something the phone changed besides messages.
public enum SyncedChange: Sendable, Equatable {
    case contact(SyncedContact)
    /// `until` nil: not muted; `.distantFuture`: until turned back on.
    case muted(chat: JID, until: Date?)
    case pinned(chat: JID, Bool)
    case archived(chat: JID, Bool)
    /// Marked read (or unread) by hand, at `at`.
    case read(chat: JID, Bool, at: Date)
    /// The chat was deleted, with every message up to `through`.
    case deleted(chat: JID, through: Date)
    /// The chat was emptied up to `through`; it stays in the list.
    case cleared(chat: JID, through: Date, keepStarred: Bool)
    case starred(chat: JID, id: String, Bool)
    /// A message deleted on this account only.
    case messageDeleted(chat: JID, id: String)
}

/// The newest message of a chat, which the phone checks a change against: it ignores an archive or a deletion that
/// does not know about a later message.
public struct LastMessage: Sendable, Equatable {
    public var id: String
    public var isFromMe: Bool
    public var sender: JID?
    public var date: Date

    public init(id: String, isFromMe: Bool, sender: JID?, date: Date) {
        self.id = id
        self.isFromMe = isFromMe
        self.sender = sender
        self.date = date
    }
}

/// A change to a chat that this device writes, for the phone and the other devices to follow.
public enum ChatStateChange: Sendable, Equatable {
    /// `until` nil: not muted; `.distantFuture`: until turned back on.
    case mute(until: Date?)
    case pin(Bool)
    case archive(Bool, last: LastMessage?)
    case delete(last: LastMessage?)
    /// Empties the chat and keeps it in the list.
    case clear(last: LastMessage?)
    /// Read, or unread again (the dot on the chat).
    case read(Bool, last: LastMessage?)
    case star(Bool, message: LastMessage)
    /// Deletes one message on this account only.
    case deleteMessage(LastMessage)
}

/// One entry to write into a collection.
struct AppStateWrite {
    var index: [String]
    /// A number WhatsApp fixes per kind of entry.
    var version: Int
    /// The field of `SyncActionValue` the action goes in, and the action.
    var field: Int
    var action: Data

    /// What a change to a chat is written as, and in which collection.
    static func writes(for change: ChatStateChange, chat: JID) -> (collection: String, writes: [AppStateWrite]) {
        let jid = chat.nonAD.description
        func range(_ last: LastMessage?) -> ProtoWriter {
            let seconds = Int((last?.date ?? Date()).timeIntervalSince1970)
            return ProtoWriter { range in
                range.int(1, seconds)
                if let last {
                    range.message(3) {
                        $0.message(1, MessageBuilder.key(chat: chat, id: last.id, fromMe: last.isFromMe, sender: last.sender))
                        $0.int(2, seconds)
                    }
                }
            }
        }
        func pin(_ pinned: Bool) -> AppStateWrite {
            AppStateWrite(index: ["pin_v1", jid], version: 5, field: 5, action: ProtoWriter { $0.bool(1, pinned) }.data)
        }
        /// How one message is named in an index: id, whether it is the account's own, and who wrote it in a group.
        func message(_ kind: String, _ message: LastMessage) -> [String] {
            let author = chat.isGroup && !message.isFromMe ? message.sender?.nonAD.description : nil
            return [kind, jid, message.id, message.isFromMe ? "1" : "0", author ?? "0"]
        }
        switch change {
        case .clear(let last):
            // "1": starred messages go too; "0": the files on the phone stay.
            return ("regular_high", [AppStateWrite(index: ["clearChat", jid, "1", "0"], version: 6, field: 21, action: ProtoWriter { $0.message(1, range(last)) }.data)])
        case .read(let read, let last):
            let action = ProtoWriter {
                $0.bool(1, read)
                $0.message(2, range(last))
            }
            return ("regular_low", [AppStateWrite(index: ["markChatAsRead", jid], version: 3, field: 20, action: action.data)])
        case .star(let starred, let target):
            return ("regular_high", [AppStateWrite(index: message("star", target), version: 2, field: 2, action: ProtoWriter { $0.bool(1, starred) }.data)])
        case .deleteMessage(let target):
            let action = ProtoWriter {
                $0.bool(1, false)
                $0.int(2, Int(target.date.timeIntervalSince1970))
            }
            return ("regular_high", [AppStateWrite(index: message("deleteMessageForMe", target), version: 3, field: 18, action: action.data)])
        case .mute(let until):
            let end: Int? = until.map { $0 == .distantFuture ? -1 : Int($0.timeIntervalSince1970 * 1000) }
            let action = ProtoWriter {
                $0.bool(1, until != nil)
                $0.int(2, end)
            }
            return ("regular_high", [AppStateWrite(index: ["mute", jid], version: 2, field: 4, action: action.data)])
        case .pin(let pinned): return ("regular_low", [pin(pinned)])
        case .archive(let archived, let last):
            let action = ProtoWriter {
                $0.bool(1, archived)
                $0.message(2, range(last))
            }
            // An archived chat is not pinned.
            return ("regular_low", [AppStateWrite(index: ["archive", jid], version: 3, field: 17, action: action.data)] + (archived ? [pin(false)] : []))
        case .delete(let last):
            // "1": its media goes too, as when a chat is deleted on the phone.
            return ("regular_high", [AppStateWrite(index: ["deleteChat", jid, "1"], version: 6, field: 22, action: ProtoWriter { $0.message(1, range(last)) }.data)])
        }
    }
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

    /// Signs the state of a collection: its hash, version and name.
    func snapshotMAC(_ state: AppStateHash, name: String) -> Data {
        Hash.hmacSHA256(key: snapshotMAC, state.hash, AppStateHash.bytes(state.version), Data(name.utf8))
    }

    /// Signs one patch: the state it leads to, every value in it, its version and the collection's name.
    func patchMAC(_ patch: AppStatePatch, name: String) -> Data {
        var data = patch.snapshotMAC ?? Data()
        for mutation in patch.mutations { data += mutation.valueMAC }
        return Hash.hmacSHA256(key: patchMAC, data + AppStateHash.bytes(patch.version) + Data(name.utf8))
    }
}

extension AppStatePatch {
    /// A patch this device writes on top of `state`: sealed, hashed and signed as the phone would. Returns the
    /// `SyncdPatch` to send (mutations 2, snapshot MAC 4, patch MAC 5, key id 6) and the state it leads to.
    static func encode(
        _ writes: [AppStateWrite], name: String, state: AppStateHash, keyID: Data, keys: AppStateKeys, at date: Date = Date(),
        iv: () -> Data = { Random.bytes(16) }, stored: (Data) throws -> Data?
    ) throws -> (patch: Data, state: AppStateHash) {
        var records: [Data] = []
        var mutations: [AppStateMutation] = []
        for write in writes {
            let value = ProtoWriter {
                $0.int(1, Int(date.timeIntervalSince1970 * 1000))
                $0.bytes(write.field, write.action)
            }.data
            let record = try AppStateMutation.seal(
                index: write.index, action: value, operation: .set, keyID: keyID, keys: keys, iv: iv(), version: write.version).data
            guard let mutation = AppStateMutation(record: try ProtoMessage(record), operation: .set) else { throw WAError("an app state entry could not be built") }
            records.append(record)
            mutations.append(mutation)
        }
        var next = state
        _ = try next.apply(mutations, stored: stored)
        next.version = state.version + 1
        var patch = AppStatePatch(version: next.version, mutations: mutations, keyID: keyID)
        patch.snapshotMAC = keys.snapshotMAC(next, name: name)
        patch.patchMAC = keys.patchMAC(patch, name: name)
        let data = ProtoWriter { writer in
            for record in records {
                writer.message(2) {
                    $0.uint(1, UInt64(AppStateMutation.Operation.set.rawValue))
                    $0.bytes(2, record)
                }
            }
            writer.bytes(4, patch.snapshotMAC)
            writer.bytes(5, patch.patchMAC)
            writer.message(6) { $0.bytes(1, keyID) }
        }.data
        return (data, next)
    }
}

/// The running hash of a collection: adding and removing values in any order leads to the same 128 bytes.
public struct AppStateHash: Equatable, Sendable {
    public var version: UInt64 = 0
    public var hash = Data(count: 128)

    public init(version: UInt64 = 0, hash: Data = Data(count: 128)) {
        self.version = version
        self.hash = hash
    }

    static func bytes(_ value: UInt64) -> Data { Data((0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> UInt64($0 * 8)) }) }

    private mutating func combine(_ valueMAC: Data, subtract: Bool) {
        let input = [UInt8](Hash.hkdf(valueMAC, info: Data("WhatsApp Patch Integrity".utf8), length: 128))
        var bytes = [UInt8](hash)
        for i in stride(from: 0, to: 128, by: 2) {
            let x = UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8
            let y = UInt16(input[i]) | UInt16(input[i + 1]) << 8
            let result = subtract ? x &- y : x &+ y
            bytes[i] = UInt8(truncatingIfNeeded: result)
            bytes[i + 1] = UInt8(truncatingIfNeeded: result >> 8)
        }
        hash = Data(bytes)
    }

    /// Applies mutations. `stored` gives the value now filed under an index. Returns what to file afterwards:
    /// a value per index, or nil where the index is gone.
    mutating func apply(_ mutations: [AppStateMutation], stored: (Data) throws -> Data?) rethrows -> [Data: Data?] {
        var changed: [Data: Data?] = [:]
        var added: [Data] = []
        var removed: [Data] = []
        for mutation in mutations {
            if mutation.operation == .set { added.append(mutation.valueMAC) }
            let previous: Data?
            if let earlier = changed[mutation.indexMAC] { previous = earlier } else { previous = try stored(mutation.indexMAC) }
            if let previous { removed.append(previous) }
            changed[mutation.indexMAC] = .some(mutation.operation == .set ? mutation.valueMAC : nil)
        }
        for mac in removed { combine(mac, subtract: true) }
        for mac in added { combine(mac, subtract: false) }
        return changed
    }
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
    var valueMAC: Data { Data(value.suffix(32)) }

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
    static func seal(
        index: [String], action: Data, operation: Operation, keyID: Data, keys: AppStateKeys, iv: Data = Random.bytes(16), version: Int = 2
    ) throws -> ProtoWriter {
        let rawIndex = try JSONSerialization.data(withJSONObject: index)
        let plaintext = ProtoWriter { writer in
            writer.bytes(1, rawIndex)
            writer.bytes(2, action)
            writer.int(4, version)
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

/// A snapshot of a collection, or one patch to it.
struct AppStatePatch {
    var isSnapshot = false
    var version: UInt64 = 0
    var mutations: [AppStateMutation] = []
    /// The MAC of the state after this (a snapshot's only MAC).
    var snapshotMAC: Data?
    var patchMAC: Data?
    var keyID: Data?

    /// Checks this against `state` and moves `state` past it. Returns what to file per index.
    /// Without the key (`keys` gives nil) nothing can be checked and the state just moves on.
    func verify(name: String, state: inout AppStateHash, keys: (Data) throws -> AppStateKeys?, stored: (Data) throws -> Data?) throws -> [Data: Data?] {
        var next = isSnapshot ? AppStateHash() : state
        let changed = try next.apply(mutations, stored: { isSnapshot ? nil : try stored($0) })
        next.version = version
        if let keyID, let keys = try keys(keyID) {
            let matches = Hash.constantTimeEqual(keys.snapshotMAC(next, name: name), snapshotMAC ?? Data())
            if isSnapshot {
                guard matches else { throw WAError("the \(name) snapshot does not match its hash") }
            } else {
                // Like the reference: a patch that follows directly and is signed is taken even when the hash is off.
                let follows = version == state.version + 1 && (state.hash != Data(count: 128) || version == 1)
                guard matches || follows else { throw WAError("a \(name) patch does not follow what is stored (a patch is missing)") }
                guard Hash.constantTimeEqual(keys.patchMAC(self, name: name), patchMAC ?? Data()) else {
                    throw WAError("a \(name) patch does not match its signature")
                }
            }
        }
        state = next
        return changed
    }
}

/// What one answer to a collection request holds: the snapshot first when there is one, then patches, oldest first.
struct AppStatePatchList {
    var patches: [AppStatePatch] = []
    var hasMore = false

    var keyIDs: Set<Data> { Set(patches.flatMap { $0.mutations.map(\.keyID) + [$0.keyID].compactMap { $0 } }) }

    /// What the opened mutations say; entries this code does not know are passed over.
    static func changes(in mutations: [AppStateMutation], keys: (Data) throws -> AppStateKeys?) -> (changes: [SyncedChange], unreadable: Int) {
        var changes: [SyncedChange] = []
        var unreadable = 0
        for mutation in mutations {
            guard let key = try? keys(mutation.keyID), let opened = try? mutation.open(with: key) else {
                unreadable += 1
                continue
            }
            guard opened.index.count >= 2, let jid = JID(opened.index[1])?.nonAD else { continue }
            let isSet = mutation.operation == .set
            let action = opened.action
            switch opened.index[0] {
            case "contact", "lid_contact":
                var contact = SyncedContact(jid: jid)
                if isSet {
                    // ContactAction is field 3 (full name 1, first name 2, hidden id 3, number 5); LidContactAction is 61.
                    if let contactAction = action.message(3) {
                        contact.fullName = contactAction.string(1)
                        contact.firstName = contactAction.string(2)
                        contact.otherJID = (contactAction.string(jid.isLID ? 5 : 3)).flatMap { JID($0) }?.nonAD
                    } else if let contactAction = action.message(61) {
                        contact.fullName = contactAction.string(1)
                        contact.firstName = contactAction.string(2)
                    } else {
                        // Something else filed under a contact: only a removal may take a name away.
                        continue
                    }
                }
                changes.append(.contact(contact))
            case "mute":
                // MuteAction (4): muted 1, end 2 in milliseconds (negative: until turned back on).
                guard isSet else {
                    changes.append(.muted(chat: jid, until: nil))
                    continue
                }
                guard let mute = action.message(4) else { continue }
                let end = mute.int(2) ?? 0
                let until: Date? = mute.bool(1) == true ? (end <= 0 ? .distantFuture : Date(timeIntervalSince1970: TimeInterval(end) / 1000)) : nil
                changes.append(.muted(chat: jid, until: until))
            case "pin_v1":
                guard !isSet || action.has(5) else { continue }
                changes.append(.pinned(chat: jid, isSet && action.message(5)?.bool(1) == true))
            case "archive":
                guard !isSet || action.has(17) else { continue }
                changes.append(.archived(chat: jid, isSet && action.message(17)?.bool(1) == true))
            case "deleteChat":
                // DeleteChatAction (22): the range's last message time (1, seconds) says how far the deletion goes.
                guard isSet else { continue }
                let seconds = action.message(22)?.message(1)?.int(1) ?? (action.int(1) ?? 0) / 1000
                guard seconds > 0 else { continue }
                changes.append(.deleted(chat: jid, through: Date(timeIntervalSince1970: TimeInterval(seconds))))
            case "clearChat":
                guard isSet else { continue }
                let seconds = action.message(21)?.message(1)?.int(1) ?? (action.int(1) ?? 0) / 1000
                guard seconds > 0 else { continue }
                let keep = opened.index.count > 2 && opened.index[2] == "0"
                changes.append(.cleared(chat: jid, through: Date(timeIntervalSince1970: TimeInterval(seconds)), keepStarred: keep))
            case "star":
                guard opened.index.count >= 3 else { continue }
                changes.append(.starred(chat: jid, id: opened.index[2], isSet && action.message(2)?.bool(1) == true))
            case "deleteMessageForMe":
                guard isSet, opened.index.count >= 3 else { continue }
                changes.append(.messageDeleted(chat: jid, id: opened.index[2]))
            case "markChatAsRead":
                // The value's own timestamp (1, milliseconds) says when: an old mark must not hide newer messages.
                guard isSet, let mark = action.message(20), let at = action.int(1) else { continue }
                changes.append(.read(chat: jid, mark.bool(1) == true, at: Date(timeIntervalSince1970: TimeInterval(at) / 1000)))
            default: continue
            }
        }
        return (changes, unreadable)
    }
}

extension WAClient {
    /// The collections read: the address book; pin, archive and read marks; mute.
    static let contactsCollection = "critical_unblock_low"
    static let syncedCollections = [contactsCollection, "regular_low", "regular_high"]

    /// Brings what the phone keeps besides messages up to date: everything the first time, then only what changed.
    /// Safe to call often.
    public func syncAppState(_ names: [String]? = nil) async {
        for name in names ?? Self.syncedCollections where Self.syncedCollections.contains(name) {
            guard isLoggedIn else { return }
            if appStateSyncing.contains(name) {
                // A change that lands while a pass is running may be past what it fetched: go again afterwards.
                appStateAgain.insert(name)
                continue
            }
            appStateSyncing.insert(name)
            repeat {
                appStateAgain.remove(name)
                await syncOnce(name)
            } while appStateAgain.contains(name) && isLoggedIn
            appStateSyncing.remove(name)
        }
    }

    /// Forgets how far the collections were read, so the next pass starts from the snapshots (what was read could not be kept).
    /// It is read again right away, unless that was already tried in the last ten minutes (storing may keep failing).
    public func forgetAppState(_ collection: String? = nil, now: Date = Date()) {
        var again: [String] = []
        for name in Self.syncedCollections where collection == nil || collection == name {
            appStateGenerations[name, default: 0] += 1
            try? store.resetAppState(collection: name)
            if appStateForgotten[name].map({ now.timeIntervalSince($0) > 600 }) ?? true { again.append(name) }
            appStateForgotten[name] = now
        }
        if !again.isEmpty { Task { await self.syncAppState(again) } }
    }

    private func syncOnce(_ name: String) async {
        do {
            let generation = appStateGenerations[name, default: 0]
            var state = try store.appState(collection: name) ?? AppStateHash()
            var wantsSnapshot = state.version == 0
            var startedOver = false
            var total = 0
            var rounds = 0
            var hasMore = true
            var cache: [Data: AppStateKeys] = [:]
            let keys: (Data) throws -> AppStateKeys? = { id in
                if let known = cache[id] { return known }
                guard let data = try self.store.appStateKey(id: id) else { return nil }
                let keys = AppStateKeys(keyData: data)
                cache[id] = keys
                return keys
            }
            rounds: while hasMore, rounds < 50 {
                rounds += 1
                let list = try await fetchAppState(name, from: state.version, snapshot: wantsSnapshot)
                let missing = list.keyIDs.filter { (try? store.appStateKey(id: $0)) ?? nil == nil }
                if !missing.isEmpty, await !askedLongAgo(for: Array(missing)) {
                    // The phone shares its keys at pairing; one made since has to be asked for. The answer starts this again.
                    log("\(name): waiting for \(missing.count) key\(missing.count == 1 ? "" : "s") from the phone")
                    return
                }
                for patch in list.patches {
                    let filed: [Data: Data?]
                    do {
                        filed = try patch.verify(name: name, state: &state, keys: keys) { try self.store.appStateValueMAC(collection: name, index: $0) }
                    } catch let error as WAError where patch.isSnapshot {
                        // Each entry is still checked on its own below: take them, and say the whole did not add up.
                        log("\(name): \(error)")
                        var unchecked = AppStateHash()
                        filed = unchecked.apply(patch.mutations) { _ in nil }
                        unchecked.version = patch.version
                        state = unchecked
                    } catch where !startedOver {
                        log("\(name): \(error); reading it from the start")
                        startedOver = true
                        try store.resetAppState(collection: name)
                        state = AppStateHash()
                        wantsSnapshot = true
                        continue rounds
                    }
                    // The key the phone signs with now is the one this device writes with.
                    if !patch.isSnapshot, let used = patch.keyID { try? store.markAppStateKeyUsed(id: used, at: Date()) }
                    let read = AppStatePatchList.changes(in: patch.mutations, keys: keys)
                    guard generation == appStateGenerations[name, default: 0] else {
                        // What an earlier patch said could not be kept: this pass is void, the next reads from the start.
                        appStateAgain.insert(name)
                        return
                    }
                    if !read.changes.isEmpty { emit(.synced(read.changes, collection: name)) }
                    total += read.changes.count
                    if read.unreadable > 0 { log("\(name): \(read.unreadable) entries could not be read") }
                    try store.saveAppState(collection: name, state: state, filed: filed, replacing: patch.isSnapshot)
                }
                if list.patches.isEmpty { break }
                wantsSnapshot = false
                hasMore = list.hasMore
            }
            if total > 0 { log("\(name) synced: \(total) changes, version \(state.version)") }
        } catch {
            log("\(name) sync failed: \(error)")
        }
    }

    // MARK: Writing

    /// Writes a change to a chat (mute, pin, archive, delete) so the phone and the other devices follow. What it changes
    /// here comes back through the usual sync, as a `.synced` event.
    public func setChatState(_ chat: JID, _ change: ChatStateChange) async throws {
        // The phone files a person's chat under the address it last used with them.
        var target = chat.nonAD
        if !target.isGroup {
            let phone = canonical(target)
            target = chatAddress[phone] ?? (try? store.lid(forPhone: phone)) ?? target
        }
        let (name, writes) = AppStateWrite.writes(for: change, chat: target)
        try await writeAppState(name, writes)
    }

    func writeAppState(_ name: String, _ writes: [AppStateWrite], retry: Bool = true) async throws {
        guard isLoggedIn else { throw WAError("not connected to WhatsApp") }
        // One at a time per collection: a pass that is reading it moves the state this is built on.
        var waited = 0
        while appStateSyncing.contains(name) {
            guard waited < 150 else { throw WAError("the \(name) collection is still being read; try again in a moment") }
            waited += 1
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        appStateSyncing.insert(name)
        let conflict: Bool
        do {
            conflict = try await sendPatch(name, writes)
        } catch {
            appStateSyncing.remove(name)
            throw error
        }
        appStateSyncing.remove(name)
        // Read what the server now holds: this device's own patch, or the ones that got in before it.
        await syncAppState([name])
        if conflict {
            guard retry else { throw WAError("WhatsApp keeps refusing the change: the phone is changing the same thing. Try again.") }
            try await writeAppState(name, writes, retry: false)
        }
    }

    /// Sends one patch. True when the server refused it because another device wrote first (409).
    private func sendPatch(_ name: String, _ writes: [AppStateWrite]) async throws -> Bool {
        guard let state = try store.appState(collection: name), state.version > 0 else {
            throw WAError("the phone's state (\(name)) has not been read yet; try again in a moment")
        }
        guard let keyID = try store.latestAppStateKeyID(), let keyData = try store.appStateKey(id: keyID) else {
            throw WAError("the phone has not shared the keys this needs yet")
        }
        let encoded = try AppStatePatch.encode(writes, name: name, state: state, keyID: keyID, keys: AppStateKeys(keyData: keyData)) {
            try self.store.appStateValueMAC(collection: name, index: $0)
        }
        let attrs: [String: Node.Attr] = ["name": .string(name), "version": .string(String(state.version)), "return_snapshot": "false"]
        let reply = try await sendIQ(
            namespace: "w:sync:app:state", type: "set", content: [Node("sync", [:], [Node("collection", attrs, [Node("patch", [:], encoded.patch)])])])
        guard let collection = reply.child("sync")?.child("collection") else { throw WAError("WhatsApp did not answer the change") }
        guard collection.string("type") == "error" else { return false }
        let code = collection.child("error")?.int("code")
        if code == 409 { return true }
        throw WAError("WhatsApp refused the change (\(code.map(String.init) ?? "no code"))")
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
            // SyncdSnapshot: version 1, records 2, mac 3, key id 4.
            let snapshot = try ProtoMessage(try await download(try ProtoMessage(raw)))
            list.patches.append(
                AppStatePatch(
                    isSnapshot: true, version: snapshot.message(1)?.uint(1) ?? 0,
                    mutations: snapshot.messages(2).compactMap { AppStateMutation(record: $0, operation: .set) }, snapshotMAC: snapshot.bytes(3),
                    keyID: snapshot.message(4)?.bytes(1)))
        }
        for node in collection.child("patches")?.children(tagged: "patch") ?? [] {
            guard let raw = node.bytes else { continue }
            // SyncdPatch: version 1, mutations 2, external mutations 3, snapshot MAC 4, patch MAC 5, key id 6.
            let patch = try ProtoMessage(raw)
            var mutations = patch.messages(2)
            if let external = patch.message(3) { mutations = try ProtoMessage(try await download(external)).messages(1) }
            var parsed = AppStatePatch(
                version: patch.message(1)?.uint(1) ?? 0, snapshotMAC: patch.bytes(4), patchMAC: patch.bytes(5), keyID: patch.message(6)?.bytes(1))
            for mutation in mutations {
                guard let record = mutation.message(2) else { continue }
                let operation = AppStateMutation.Operation(rawValue: UInt8(truncatingIfNeeded: mutation.uint(1) ?? 0)) ?? .set
                if let one = AppStateMutation(record: record, operation: operation) { parsed.mutations.append(one) }
            }
            list.patches.append(parsed)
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

    /// Asks the phone for the keys not asked for in the last day. True when every one of them was first asked
    /// for more than a day ago: the phone does not have them, and waiting longer would block everything else.
    /// The first ask is the one kept: asking again must not start the day over.
    func askedLongAgo(for ids: [Data], now: Date = Date()) async -> Bool {
        let first = ids.map { (id: $0, at: (try? store.appStateKeyAsked(id: $0)) ?? nil) }
        let overdue = first.allSatisfy { $0.at.map { now.timeIntervalSince($0) > 86_400 } ?? false }
        for entry in first where entry.at == nil { try? store.saveAppStateKeyAsked(id: entry.id, at: now) }
        let wanted = first.filter { entry in
            guard let last = appStateKeyRequests[entry.id] ?? entry.at else { return true }
            return now.timeIntervalSince(last) > 86_400
        }.map(\.id)
        if !wanted.isEmpty {
            for id in wanted { appStateKeyRequests[id] = now }
            if appStateKeyRequests.count > 500 { appStateKeyRequests = Dictionary(uniqueKeysWithValues: wanted.map { ($0, now) }) }
            await requestAppStateKeys(wanted)
        }
        return overdue
    }

    /// Asks the phone for app state keys this device does not hold.
    func requestAppStateKeys(_ wanted: [Data]) async {
        guard !wanted.isEmpty, let phone = device.id?.nonAD else { return }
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
            log("asking the phone for app state keys failed: \(error)")
        }
    }
}
