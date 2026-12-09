import Foundation
import MCP
import WhatsAppStore

// Group management: create, add and remove members, rename, leave. Each one is seen by other people, so each goes
// through the send policy like a message.

extension WhatsAppToolbox {
    /// More people per call would look like a machine filling groups.
    static let groupMemberLimit = 10
    static let groupArgument = Schema.string("The group: its address (…@g.us) or its exact name.")
    static let peopleDescription = "People: phone numbers with country code (+33…), addresses (…@s.whatsapp.net) or exact contact names. At most 10."

    var groupTools: [ToolDefinition] {
        [
            ToolDefinition(
                tool: Self.tool(
                    "create_group", "Create a group",
                    "Creates a WhatsApp group with the user as admin. Everyone added sees it at once and learns the others' numbers. People who only accept invitations are left out (`not_added`). May wait for the user's OK.",
                    Schema.object(
                        ["name": Schema.string("The group's name (100 characters at most)."), "members": Schema.strings(Self.peopleDescription)],
                        required: ["name", "members"]), kind: .change, openWorld: true),
                kind: .change, run: { [self] in try await createGroup($0) }),
            ToolDefinition(
                tool: Self.tool(
                    "update_group_members", "Add or remove group members",
                    "Adds people to a group or removes them from it; the user must be an admin of the group. The whole group sees it. The result says, per person, whether WhatsApp did it. May wait for the user's OK.",
                    Schema.object(
                        [
                            "group": Self.groupArgument, "add": Schema.strings(Self.peopleDescription),
                            "remove": Schema.strings("Members to remove, given the same way."),
                        ], required: ["group"]), kind: .change, destructive: true, openWorld: true),
                kind: .change, run: { [self] in try await updateGroupMembers($0) }),
            ToolDefinition(
                tool: Self.tool(
                    "rename_group", "Rename a group",
                    "Changes a group's name. The whole group sees who changed it. May wait for the user's OK.",
                    Schema.object(["group": Self.groupArgument, "name": Schema.string("The new name (100 characters at most).")], required: ["group", "name"]),
                    kind: .change, idempotent: true, openWorld: true),
                kind: .change, run: { [self] in try await renameGroup($0) }),
            ToolDefinition(
                tool: Self.tool(
                    "leave_group", "Leave a group",
                    "Takes the user out of a group. The group sees it, and only an admin can add the user back. The chat's history stays here. May wait for the user's OK.",
                    Schema.object(["group": Self.groupArgument], required: ["group"]), kind: .change, destructive: true, openWorld: true),
                kind: .change, run: { [self] in try await leaveGroup($0) }),
        ]
    }

    private func resolveGroup(_ arguments: Arguments) throws -> String {
        let chat = try resolveChat(try arguments.requiredString("group"), forSending: true)
        guard chat.hasSuffix("@g.us") else { throw ToolError("\(chatName(chat)) is a person, not a group.") }
        return chat
    }

    private func resolvePeople(_ arguments: Arguments, _ key: String) throws -> [String] {
        var people: [String] = []
        for text in try arguments.strings(key) {
            let jid = try resolveChat(text, forSending: true)
            guard !jid.hasSuffix("@g.us") else { throw ToolError("\(chatName(jid)) is a group, not a person.") }
            if !people.contains(jid) { people.append(jid) }
        }
        guard people.count <= Self.groupMemberLimit else {
            throw ToolError("At most \(Self.groupMemberLimit) people at a time (given: \(people.count)).")
        }
        return people
    }

    private func groupName(_ arguments: Arguments) throws -> String {
        let name = try arguments.requiredString("name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ToolError("name is empty") }
        guard name.count <= 100 else { throw ToolError("A group name has 100 characters at most (given: \(name.count)).") }
        return name
    }

    private func person(_ jid: String) -> String {
        let name = chatName(jid)
        let phone = ChatStore.phone(jid)
        return phone.isEmpty || name.hasPrefix("+") ? name : "\(name) (+\(phone))"
    }

    /// The send policy for a change other people see; may wait for approval in the menu bar app.
    private func authorizeGroupChange(tool: String, title: String, to: [String], text: String, what: String) async throws {
        try requireChanges()
        switch settings.current.sendPolicy {
        case .allow: return
        case .never: throw ToolError("Sending is turned off (send policy \"never\"), and so are changes to groups.")
        case .confirm:
            try await askUser(
                ApprovalRequest(
                    id: UUID(), created: Date(), tool: tool, client: clientName, from: accountList().count > 1 ? accountName(account) : nil,
                    to: to, cc: [], bcc: [], subject: title, bodyPreview: text, attachments: [], status: .pending, decided: nil, kind: .change),
                what: what, declined: "The user declined. Nothing was changed.", nothing: "Nothing was changed.")
        }
    }

    private func createGroup(_ arguments: Arguments) async throws -> ToolReply {
        let name = try groupName(arguments)
        let members = try resolvePeople(arguments, "members")
        guard !members.isEmpty else { throw ToolError("A group needs at least one other person.") }
        try await authorizeGroupChange(tool: "create_group", title: "Create the group “\(name)”", to: members.map(person),
            text: "Everyone added sees the group at once and learns the others' numbers.", what: "Creating a group")
        let result = try await daemon("create_group", ["name": name, "members": members])
        let missing = result["not_added"] as? [String] ?? []
        return ToolReply(
            json: .obj([
                ("created", .bool(true)), ("group", (result["group"] as? String).map { .string($0) }), ("name", .string(result["name"] as? String ?? name)),
                ("members", .int(Int64((result["members"] as? [String])?.count ?? 0))),
                ("not_added", missing.isEmpty ? nil : .array(missing.map { .string(person($0)) })),
            ]), summary: "created the group \(name)")
    }

    private func memberResults(_ result: [String: Any]) -> (done: [String], failed: [JSON]) {
        var done: [String] = []
        var failed: [JSON] = []
        for entry in result["results"] as? [[String: Any]] ?? [] {
            guard let jid = entry["jid"] as? String else { continue }
            guard let code = entry["error"] as? Int else {
                done.append(person(jid))
                continue
            }
            let why: String
            switch code {
            case 403: why = "only accepts invitations"
            case 404: why = "not in the group"
            case 409: why = "already in the group"
            case 401: why = "has blocked the user"
            default: why = "WhatsApp refused (\(code))"
            }
            failed.append(.obj([("who", .string(person(jid))), ("why", .string(why))]))
        }
        return (done, failed)
    }

    private func updateGroupMembers(_ arguments: Arguments) async throws -> ToolReply {
        let group = try resolveGroup(arguments)
        let add = try resolvePeople(arguments, "add")
        let remove = try resolvePeople(arguments, "remove")
        guard !add.isEmpty || !remove.isEmpty else { throw ToolError("Give people to add, to remove, or both.") }
        if let both = add.first(where: remove.contains) { throw ToolError("\(person(both)) is in both add and remove.") }
        var lines: [String] = []
        if !add.isEmpty { lines.append("Add: " + add.map(person).joined(separator: ", ")) }
        if !remove.isEmpty { lines.append("Remove: " + remove.map(person).joined(separator: ", ")) }
        try await authorizeGroupChange(tool: "update_group_members", title: "Change who is in \(chatName(group))", to: [chatName(group)], text: lines.joined(separator: "\n"),
            what: "Changing a group's members")
        var pairs: [(String, JSON?)] = [("group", .string(group))]
        var failed: [JSON] = []
        var count = 0
        if !add.isEmpty {
            let outcome = memberResults(try await daemon("group_members", ["group": group, "change": "add", "members": add]))
            pairs.append(("added", outcome.done.isEmpty ? nil : .array(outcome.done.map { .string($0) })))
            failed += outcome.failed
            count += outcome.done.count
        }
        if !remove.isEmpty {
            do {
                let outcome = memberResults(try await daemon("group_members", ["group": group, "change": "remove", "members": remove]))
                pairs.append(("removed", outcome.done.isEmpty ? nil : .array(outcome.done.map { .string($0) })))
                failed += outcome.failed
                count += outcome.done.count
            } catch where !add.isEmpty {
                // The adding is done and seen by the group: say so, with what went wrong after it.
                let why = "not removed: \(String(describing: error))"
                failed += remove.map { .obj([("who", .string(person($0))), ("why", .string(why))]) }
            }
        }
        pairs.append(("failed", failed.isEmpty ? nil : .array(failed)))
        return ToolReply(json: .obj(pairs), summary: "changed \(count) member\(count == 1 ? "" : "s") of \(chatName(group))")
    }

    private func renameGroup(_ arguments: Arguments) async throws -> ToolReply {
        let group = try resolveGroup(arguments)
        let name = try groupName(arguments)
        try await authorizeGroupChange(tool: "rename_group", title: "Rename to “\(name)”", to: [chatName(group)], text: "The group sees that you changed its name.",
            what: "Renaming a group")
        _ = try await daemon("rename_group", ["group": group, "name": name])
        return ToolReply(json: .obj([("renamed", .bool(true)), ("group", .string(group)), ("name", .string(name))]), summary: "renamed a group to \(name)")
    }

    private func leaveGroup(_ arguments: Arguments) async throws -> ToolReply {
        let group = try resolveGroup(arguments)
        let name = chatName(group)
        try await authorizeGroupChange(tool: "leave_group", title: "Leave \(name)", to: [name], text: "The group sees that you left. Only an admin can add you back.",
            what: "Leaving a group")
        _ = try await daemon("leave_group", ["group": group])
        return ToolReply(json: .obj([("left", .bool(true)), ("group", .string(group)), ("name", .string(name))]), summary: "left the group \(name)")
    }
}
