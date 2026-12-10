import Foundation

extension ChatStore {
    static let contactName = "COALESCE(NULLIF(%.saved_name, ''), NULLIF(%.push_name, ''), NULLIF(%.business_name, ''))"

    static func nameSQL(_ alias: String) -> String { contactName.replacingOccurrences(of: "%", with: alias) }

    static let chatNameSQL = "COALESCE(NULLIF(g.subject, ''), \(nameSQL("cc")), NULLIF(ch.name, ''))"

    static let messageSelect = """
        SELECT m.rowid, m.chat, m.id, m.sender, m.from_me, m.ts, m.kind, m.text, m.quoted_id, m.status, m.edited, m.deleted,
            m.forwarded, m.starred, m.lat, m.lon, m.media_kind, m.mime, m.file_name, m.file_size, m.seconds, m.voice, m.local_path,
            \(nameSQL("sc")), \(chatNameSQL)
        FROM messages m
        LEFT JOIN contacts sc ON sc.jid = m.sender
        LEFT JOIN chats ch ON ch.jid = m.chat
        LEFT JOIN groups g ON g.jid = m.chat
        LEFT JOIN contacts cc ON cc.jid = m.chat
        """

    static func message(_ row: SQLiteConnection.Row) -> Message {
        var attachment: Attachment?
        if let kind = row.optionalString(16) {
            attachment = Attachment(
                kind: kind, mimetype: row.optionalString(17), fileName: row.optionalString(18), size: row.optionalInt(19).map { Int($0) },
                seconds: row.optionalInt(20).map { Int($0) }, isVoiceNote: row.int(21) != 0, localPath: row.optionalString(22))
        }
        let chat = row.string(1)
        let sender = row.string(3)
        return Message(
            rowID: row.int(0), chat: chat, chatName: row.optionalString(24) ?? fallbackName(chat), id: row.string(2), sender: sender,
            senderName: row.optionalString(23) ?? fallbackName(sender), isFromMe: row.int(4) != 0,
            date: Date(timeIntervalSince1970: TimeInterval(row.int(5))), kind: row.string(6), text: row.optionalString(7), attachment: attachment,
            quotedID: row.optionalString(8), status: row.optionalInt(9).flatMap { Message.Status(rawValue: Int($0)) }, isEdited: row.int(10) != 0,
            isDeleted: row.int(11) != 0, isForwarded: row.int(12) != 0, isStarred: row.int(13) != 0,
            latitude: row.isNull(14) ? nil : row.double(14), longitude: row.isNull(15) ? nil : row.double(15), reactions: [])
    }

    private func withReactions(_ messages: [Message]) throws -> [Message] {
        var out = messages
        for index in out.indices {
            out[index].reactions = try db.all(
                """
                SELECT r.sender, \(ChatStore.nameSQL("c")), r.emoji FROM reactions r LEFT JOIN contacts c ON c.jid = r.sender
                WHERE r.chat = ? AND r.message_id = ? ORDER BY r.ts
                """, [.text(out[index].chat), .text(out[index].id)]
            ) { Reaction(sender: $0.string(0), senderName: $0.optionalString(1) ?? ChatStore.fallbackName($0.string(0)), emoji: $0.string(2)) }
            // A store written by an older daemon has no such table yet: the flags are then simply not set.
            let values: [SQLValue] = [.text(out[index].chat), .text(out[index].id)]
            try? db.query("SELECT view_once, expires_at FROM message_flags WHERE chat = ? AND id = ?", values) { row in
                out[index].isViewOnce = row.int(0) != 0
                out[index].expiresAt = ChatStore.date(row, 1)
            }
            try? db.query("SELECT kind FROM media_texts WHERE chat = ? AND id = ?", values) { out[index].textSource = $0.string(0) }
        }
        return out
    }

    /// An FTS5 expression for what a person typed: every word must be there, the last one as a prefix.
    static func ftsExpression(_ text: String) -> String? {
        var phrases: [String] = []
        var rest = Substring(text)
        // "quoted phrases" stay together.
        while let open = rest.firstIndex(of: "\"") {
            let before = rest[..<open]
            phrases += before.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            let after = rest[rest.index(after: open)...]
            guard let close = after.firstIndex(of: "\"") else {
                rest = after
                break
            }
            let phrase = after[..<close].split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
            if !phrase.isEmpty { phrases.append(phrase) }
            rest = after[after.index(after: close)...]
        }
        phrases += rest.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !phrases.isEmpty else { return nil }
        let endsOpen = text.last.map { $0.isLetter || $0.isNumber } ?? false
        return phrases.enumerated().map { index, phrase in
            "\"\(phrase)\"" + (index == phrases.count - 1 && endsOpen && !phrase.contains(" ") ? "*" : "")
        }.joined(separator: " ")
    }

    /// Messages matching a query, newest first unless asked otherwise.
    public func messages(_ query: MessageQuery) throws -> [Message] {
        var conditions: [String] = []
        var bindings: [SQLValue] = []
        if let text = query.text, let expression = ChatStore.ftsExpression(text) {
            conditions.append("m.rowid IN (SELECT rowid FROM messages_fts WHERE messages_fts MATCH ?)")
            bindings.append(.text(expression))
        }
        if let chat = query.chat {
            conditions.append("m.chat = ?")
            bindings.append(.text(chat))
        } else {
            // Status updates are only read when asked for.
            conditions.append("m.chat != 'status@broadcast'")
        }
        if let sender = query.sender {
            conditions.append("m.sender = ? AND m.from_me = 0")
            bindings.append(.text(sender))
        }
        if let fromMe = query.fromMe { conditions.append("m.from_me = \(fromMe ? 1 : 0)") }
        if let after = query.after {
            conditions.append("m.ts >= ?")
            bindings.append(ChatStore.seconds(after))
        }
        if let before = query.before {
            conditions.append("m.ts < ?")
            bindings.append(ChatStore.seconds(before))
        }
        if !query.kinds.isEmpty {
            var parts: [String] = []
            for kind in query.kinds {
                if kind == "media" {
                    parts.append("m.media_kind IS NOT NULL")
                } else if kind == "link" {
                    parts.append("(m.text LIKE '%http://%' OR m.text LIKE '%https://%')")
                } else if kind == "voice" {
                    parts.append("m.voice = 1")
                } else {
                    parts.append("m.kind = ?")
                    bindings.append(.text(kind))
                }
            }
            conditions.append("(" + parts.joined(separator: " OR ") + ")")
        }
        if query.starred { conditions.append("m.starred = 1") }
        if let groupsOnly = query.groupsOnly { conditions.append("m.chat \(groupsOnly ? "" : "NOT ")LIKE '%@g.us'") }
        conditions.append("m.kind != 'system'")
        let sql =
            ChatStore.messageSelect + " WHERE " + conditions.joined(separator: " AND ")
            + " ORDER BY m.ts \(query.oldestFirst ? "ASC" : "DESC"), m.rowid \(query.oldestFirst ? "ASC" : "DESC") LIMIT ? OFFSET ?"
        bindings += [.int(Int64(max(1, query.limit))), .int(Int64(max(0, query.offset)))]
        return try locked { try withReactions(try db.all(sql, bindings, ChatStore.message)) }
    }

    public func message(chat: String, id: String) throws -> Message? {
        try locked {
            try withReactions(try db.all(ChatStore.messageSelect + " WHERE m.chat = ? AND m.id = ?", [.text(chat), .text(id)], ChatStore.message)).first
        }
    }

    /// Messages by id alone (ids are unique enough across chats to find one).
    public func messages(id: String) throws -> [Message] {
        try locked { try withReactions(try db.all(ChatStore.messageSelect + " WHERE m.id = ?", [.text(id)], ChatStore.message)) }
    }

    /// The messages around one, oldest first: `before` earlier ones, the message, `after` later ones.
    public func context(chat: String, id: String, before: Int, after: Int) throws -> [Message] {
        guard let anchor = try message(chat: chat, id: id) else { return [] }
        let stamp = ChatStore.seconds(anchor.date)
        return try locked {
            let earlier = try db.all(
                ChatStore.messageSelect + " WHERE m.chat = ?1 AND (m.ts < ?2 OR (m.ts = ?2 AND m.rowid < ?3)) ORDER BY m.ts DESC, m.rowid DESC LIMIT ?4",
                [.text(chat), stamp, .int(anchor.rowID), .int(Int64(before))], ChatStore.message)
            let later = try db.all(
                ChatStore.messageSelect + " WHERE m.chat = ?1 AND (m.ts > ?2 OR (m.ts = ?2 AND m.rowid > ?3)) ORDER BY m.ts ASC, m.rowid ASC LIMIT ?4",
                [.text(chat), stamp, .int(anchor.rowID), .int(Int64(after))], ChatStore.message)
            return try withReactions(earlier.reversed() + [anchor] + later)
        }
    }

    /// What this Mac heard or read in a message's file, when it was asked to.
    public func mediaText(chat: String, id: String) throws -> (kind: String, language: String?, text: String)? {
        try locked {
            try db.first("SELECT kind, language, text FROM media_texts WHERE chat = ? AND id = ?", [.text(chat), .text(id)]) {
                (kind: $0.string(0), language: $0.optionalString(1), text: $0.string(2))
            }
        }
    }

    /// The calls that rang, newest first.
    public func calls(limit: Int = 50) throws -> [CallRecord] {
        let found: [CallRecord] = try locked {
            guard (try? db.first("SELECT 1 FROM sqlite_master WHERE name = 'calls'", [], { _ in true })) == true else { return [] }
            return try db.all("SELECT id, chat, ts, video, group_jid FROM calls ORDER BY ts DESC LIMIT ?", [.int(Int64(limit))]) {
                CallRecord(
                    id: $0.string(0), chat: $0.string(1), name: "", date: ChatStore.date($0, 2) ?? Date(timeIntervalSince1970: 0), isVideo: $0.int(3) != 0,
                    group: $0.optionalString(4))
            }
        }
        return found.map { call in
            var call = call
            call.name = contactName(call.chat)
            return call
        }
    }

    /// The chat's timer for disappearing messages, in seconds (0: off).
    public func ephemeral(_ jid: String) -> Int {
        locked { ((try? db.first("SELECT ephemeral FROM chat_settings WHERE jid = ?", [.text(jid)]) { Int($0.int(0)) }) ?? nil) ?? 0 }
    }

    public func poll(chat: String, id: String) throws -> Poll? {
        guard let message = try message(chat: chat, id: id), message.kind == "poll" else { return nil }
        var names: [String] = []
        var selectable = 0
        var readable = false
        var voters: [String: [String]] = [:]
        // A store written by an older daemon has no such tables yet: the poll is then read from its text alone.
        locked {
            try? db.query("SELECT options, selectable, secret IS NOT NULL FROM polls WHERE chat = ? AND id = ?", [.text(chat), .text(id)]) { row in
                names = (try? JSONDecoder().decode([String].self, from: Data(row.string(0).utf8))) ?? []
                selectable = Int(row.int(1))
                readable = row.int(2) != 0
            }
            try? db.query("SELECT voter, options FROM poll_votes WHERE chat = ? AND poll_id = ? ORDER BY ts", [.text(chat), .text(id)]) { row in
                for option in (try? JSONDecoder().decode([String].self, from: Data(row.string(1).utf8))) ?? [] { voters[option, default: []].append(row.string(0)) }
            }
        }
        let lines = (message.text ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // A poll from before its options were kept apart: they are the lines of its text.
        if names.isEmpty { names = lines.dropFirst().map { $0.hasPrefix("• ") ? String($0.dropFirst(2)) : $0 } }
        return Poll(
            chat: chat, id: id, question: lines.first ?? "", selectable: selectable, options: names.map { Poll.Option(name: $0, voters: voters[$0] ?? []) },
            date: message.date, canReadVotes: readable)
    }

    /// What the daemon needs to fetch a message's file.
    public func mediaReference(chat: String, id: String) throws -> Data? {
        try locked { try db.first("SELECT media_ref FROM messages WHERE chat = ? AND id = ?", [.text(chat), .text(id)]) { $0.data(0) } ?? nil }
    }

    // MARK: Chats

    static let chatSelect = """
        SELECT ch.jid, ch.kind, \(chatNameSQL), ch.last_message_at, ch.unread, ch.archived, ch.pinned, ch.muted_until
        FROM chats ch LEFT JOIN groups g ON g.jid = ch.jid LEFT JOIN contacts cc ON cc.jid = ch.jid
        """

    static func chat(_ row: SQLiteConnection.Row) -> Chat {
        let jid = row.string(0)
        return Chat(
            jid: jid, kind: Chat.Kind(rawValue: Int(row.int(1))) ?? .direct, name: row.optionalString(2) ?? fallbackName(jid),
            lastMessageAt: date(row, 3), unread: Int(row.int(4)), isArchived: row.int(5) != 0, isPinned: row.int(6) != 0, mutedUntil: date(row, 7),
            lastMessage: nil)
    }

    /// Chats, most recent first. `matching` looks in names (case and accents ignored).
    public func chats(
        matching: String? = nil, kind: Chat.Kind? = nil, unreadOnly: Bool = false, includeArchived: Bool = true, withLastMessage: Bool = false,
        limit: Int = 50, offset: Int = 0
    ) throws -> [Chat] {
        var conditions = ["ch.jid != 'status@broadcast'"]
        if let kind { conditions.append("ch.kind = \(kind.rawValue)") }
        if unreadOnly { conditions.append("ch.unread > 0") }
        if !includeArchived { conditions.append("ch.archived = 0") }
        let sql = ChatStore.chatSelect + " WHERE " + conditions.joined(separator: " AND ") + " ORDER BY ch.last_message_at DESC NULLS LAST, ch.jid"
        return try locked {
            var all = try db.all(sql, [], ChatStore.chat)
            if let matching, !matching.isEmpty {
                let pattern = TextFold.Pattern(matching)
                let digits = matching.filter(\.isNumber)
                all = all.filter { pattern.matches($0.name) || (digits.count >= 4 && ChatStore.phone($0.jid).contains(digits)) }
            }
            var page = Array(all.dropFirst(max(0, offset)).prefix(max(1, limit)))
            if withLastMessage {
                for index in page.indices {
                    page[index].lastMessage = try db.first(
                        ChatStore.messageSelect + " WHERE m.chat = ? AND m.kind != 'system' ORDER BY m.ts DESC, m.rowid DESC LIMIT 1",
                        [.text(page[index].jid)], ChatStore.message)
                }
            }
            return page
        }
    }

    public func chat(_ jid: String) throws -> Chat? {
        try locked { try db.first(ChatStore.chatSelect + " WHERE ch.jid = ?", [.text(jid)], ChatStore.chat) }
    }

    // MARK: People and groups

    /// People, by name or number; with nothing to match, those written with most recently.
    public func contacts(matching: String? = nil, limit: Int = 50) throws -> [Contact] {
        try locked {
            var all = try db.all(
                """
                SELECT c.jid, c.saved_name, c.push_name, c.business_name, ch.last_message_at,
                    (SELECT COUNT(*) FROM messages m WHERE m.chat = c.jid)
                FROM contacts c LEFT JOIN chats ch ON ch.jid = c.jid
                WHERE c.jid LIKE '%@s.whatsapp.net'
                ORDER BY ch.last_message_at DESC NULLS LAST, c.jid
                """, []
            ) { row -> Contact in
                let jid = row.string(0)
                let saved = row.optionalString(1).flatMap { $0.isEmpty ? nil : $0 }
                let push = row.optionalString(2).flatMap { $0.isEmpty ? nil : $0 }
                return Contact(
                    jid: jid, phone: ChatStore.phone(jid), name: saved ?? push ?? row.optionalString(3) ?? ChatStore.fallbackName(jid),
                    savedName: saved, pushName: push, lastMessageAt: ChatStore.date(row, 4), messageCount: Int(row.int(5)))
            }
            if let matching, !matching.isEmpty {
                let pattern = TextFold.Pattern(matching)
                let digits = matching.filter(\.isNumber)
                let numeric = digits.count >= 4 && matching.allSatisfy { $0.isNumber || "+ ()-.".contains($0) }
                all = all.filter { contact in
                    if numeric { return contact.phone.contains(digits) || contact.phone.hasSuffix(String(digits.drop { $0 == "0" })) }
                    return pattern.matches(contact.name) || (contact.pushName.map(pattern.matches) ?? false)
                        || (contact.savedName.map(pattern.matches) ?? false)
                }
            }
            return Array(all.prefix(max(1, limit)))
        }
    }

    public func contactName(_ jid: String) -> String {
        let name = locked {
            (try? db.first("SELECT \(ChatStore.nameSQL("c")) FROM contacts c WHERE c.jid = ?", [.text(jid)]) { $0.optionalString(0) }) ?? nil
        }
        return name ?? ChatStore.fallbackName(jid)
    }

    public func group(_ jid: String) throws -> Group? {
        try locked {
            guard
                var group = try db.first(
                    "SELECT jid, subject, topic, owner, created, announce FROM groups WHERE jid = ?", [.text(jid)],
                    { row in
                        Group(
                            jid: row.string(0), subject: row.optionalString(1) ?? "", topic: row.optionalString(2), owner: row.optionalString(3),
                            created: ChatStore.date(row, 4), isAnnouncement: row.int(5) != 0, members: [])
                    })
            else { return nil }
            group.members = try db.all(
                """
                SELECT gm.member_jid, \(ChatStore.nameSQL("c")), gm.admin FROM group_members gm LEFT JOIN contacts c ON c.jid = gm.member_jid
                WHERE gm.group_jid = ? ORDER BY gm.admin DESC, 2
                """, [.text(jid)]
            ) { GroupMember(jid: $0.string(0), name: $0.optionalString(1) ?? ChatStore.fallbackName($0.string(0)), isAdmin: $0.int(2) != 0) }
            try? db.query("SELECT community, is_community, announcements FROM group_links WHERE jid = ?", [.text(jid)]) { row in
                group.community = row.optionalString(0)
                group.isCommunity = row.int(1) != 0
                group.isCommunityAnnouncements = row.int(2) != 0
            }
            if group.isCommunity {
                try? db.query("SELECT jid FROM group_links WHERE community = ? ORDER BY announcements DESC, jid", [.text(jid)]) { group.communityGroups.append($0.string(0)) }
            }
            return group
        }
    }

    /// The groups a person shares with the account.
    public func groups(with member: String) throws -> [String] {
        try locked { try db.all("SELECT group_jid FROM group_members WHERE member_jid = ?", [.text(member)]) { $0.string(0) } }
    }

    public func counts() throws -> StoreCounts {
        try locked {
            func count(_ table: String) throws -> Int { Int(try db.scalarInt("SELECT COUNT(*) FROM \(table)") ?? 0) }
            let range = try db.first("SELECT MIN(ts), MAX(ts) FROM messages", []) { (ChatStore.date($0, 0), ChatStore.date($0, 1)) }
            return StoreCounts(
                chats: try count("chats"), messages: try count("messages"), contacts: try count("contacts"), groups: try count("groups"),
                oldest: range?.0, newest: range?.1)
        }
    }

    /// Messages per chat in a period, busiest first.
    public func activity(after: Date?, before: Date?, limit: Int) throws -> [(chat: Chat, received: Int, sent: Int)] {
        var conditions = ["m.kind != 'system'", "m.chat != 'status@broadcast'"]
        var bindings: [SQLValue] = []
        if let after {
            conditions.append("m.ts >= ?")
            bindings.append(ChatStore.seconds(after))
        }
        if let before {
            conditions.append("m.ts < ?")
            bindings.append(ChatStore.seconds(before))
        }
        bindings.append(.int(Int64(max(1, limit))))
        return try locked {
            let rows = try db.all(
                """
                SELECT m.chat, SUM(m.from_me = 0), SUM(m.from_me = 1) FROM messages m WHERE \(conditions.joined(separator: " AND "))
                GROUP BY m.chat ORDER BY COUNT(*) DESC LIMIT ?
                """, bindings
            ) { ($0.string(0), Int($0.int(1)), Int($0.int(2))) }
            return try rows.compactMap { row in
                guard let chat = try db.first(ChatStore.chatSelect + " WHERE ch.jid = ?", [.text(row.0)], ChatStore.chat) else { return nil }
                return (chat, row.1, row.2)
            }
        }
    }
}
