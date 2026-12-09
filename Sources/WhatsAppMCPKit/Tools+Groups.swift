import Foundation
import MCP
import WhatsAppStore

// Group management: create, add and remove members, admins, rename, leave, the invitation link. Each one is seen by other people, so each goes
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
                    "update_group_members", "Add, remove or promote group members",
                    "Adds people to a group, removes them from it, or makes members admins (or plain members again); the user must be an admin of the group. The whole group sees it. The result says, per person, whether WhatsApp did it. May wait for the user's OK.",
                    Schema.object(
                        [
                            "group": Self.groupArgument, "add": Schema.strings(Self.peopleDescription),
                            "remove": Schema.strings("Members to remove, given the same way."),
                            "promote": Schema.strings("Members to make admins, given the same way."),
                            "demote": Schema.strings("Admins to make plain members again, given the same way."),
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
            ToolDefinition(
                tool: Self.tool(
                    "group_invite_link", "Get a group's invitation link",
                    "Asks WhatsApp for the link people can join a group with; the user must be an admin of the group. Anyone who has the link can join, so share it only where the user says. For someone who only accepts invitations (`not_added`, or \"only accepts invitations\"), send them this link. `reset` replaces the link: the old one stops working, which may wait for the user's OK.",
                    Schema.object(
                        ["group": Self.groupArgument, "reset": Schema.boolean("Make a new link and cancel the old one.")], required: ["group"]),
                    kind: .change, openWorld: true),
                kind: .change, run: { [self] in try await groupInviteLink($0) }),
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
    func authorizeGroupChange(tool: String, title: String, to: [String], text: String, what: String, also: String = "changes to groups") async throws {
        try requireChanges()
        switch settings.current.sendPolicy {
        case .allow: return
        case .never: throw ToolError("Sending is turned off (send policy \"never\"), and so are \(also).")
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
        // In this order: someone added can be made admin in the same call, and nobody is promoted just to be removed.
        let steps: [(change: String, done: String, label: String, people: [String])] = [
            ("add", "added", "Add", try resolvePeople(arguments, "add")), ("promote", "promoted", "Make admin", try resolvePeople(arguments, "promote")),
            ("demote", "demoted", "No longer admin", try resolvePeople(arguments, "demote")), ("remove", "removed", "Remove", try resolvePeople(arguments, "remove")),
        ].filter { !$0.people.isEmpty }
        guard !steps.isEmpty else { throw ToolError("Give people to add, to remove, to promote or to demote.") }
        func clash(_ first: String, _ second: String) throws {
            let one = steps.first { $0.change == first }?.people ?? []
            let other = steps.first { $0.change == second }?.people ?? []
            if let both = one.first(where: other.contains) { throw ToolError("\(person(both)) is in both \(first) and \(second).") }
        }
        try clash("add", "remove")
        try clash("promote", "demote")
        try clash("promote", "remove")
        let total = Set(steps.flatMap(\.people)).count
        guard total <= Self.groupMemberLimit else { throw ToolError("At most \(Self.groupMemberLimit) people at a time (given: \(total)).") }
        let lines = steps.map { "\($0.label): " + $0.people.map(person).joined(separator: ", ") }
        let adminsOnly = steps.allSatisfy { $0.change == "promote" || $0.change == "demote" }
        try await authorizeGroupChange(tool: "update_group_members", title: adminsOnly ? "Change the admins of \(chatName(group))" : "Change who is in \(chatName(group))", to: [chatName(group)], text: lines.joined(separator: "\n"),
            what: "Changing a group's members")
        var pairs: [(String, JSON?)] = [("group", .string(group))]
        var failed: [JSON] = []
        var count = 0
        for (index, step) in steps.enumerated() {
            do {
                let outcome = memberResults(try await daemon("group_members", ["group": group, "change": step.change, "members": step.people]))
                pairs.append((step.done, outcome.done.isEmpty ? nil : .array(outcome.done.map { .string($0) })))
                failed += outcome.failed
                count += outcome.done.count
            } catch where index > 0 {
                // What came before is done and seen by the group: say so, with what went wrong after it.
                let why = "not \(step.done): \(String(describing: error))"
                failed += step.people.map { .obj([("who", .string(person($0))), ("why", .string(why))]) }
            }
        }
        pairs.append(("failed", failed.isEmpty ? nil : .array(failed)))
        return ToolReply(json: .obj(pairs), summary: "changed \(count) member\(count == 1 ? "" : "s") of \(chatName(group))")
    }

    private func groupInviteLink(_ arguments: Arguments) async throws -> ToolReply {
        let group = try resolveGroup(arguments)
        let reset = try arguments.bool("reset") ?? false
        if reset {
            try await authorizeGroupChange(tool: "group_invite_link", title: "Replace the invitation link of \(chatName(group))", to: [chatName(group)],
                text: "The link shared so far stops working. People who have it can no longer join with it.", what: "Replacing a group's invitation link")
        } else {
            // Asking WhatsApp is not a read; nobody else sees it, so it does not wait for an OK.
            try requireChanges()
        }
        let result = try await daemon("group_invite", ["group": group, "reset": reset])
        guard let link = result["link"] as? String else { throw ToolError("WhatsApp gave no invitation link.") }
        return ToolReply(
            json: .obj([("group", .string(group)), ("name", .string(chatName(group))), ("link", .string(link)), ("reset", reset ? .bool(true) : nil)]),
            summary: reset ? "replaced the invitation link of \(chatName(group))" : "read the invitation link of \(chatName(group))")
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
