import Foundation

// Creating and changing groups, after whatsmeow's group.go.

/// What WhatsApp answered for one person in a membership change.
public struct GroupMemberResult: Sendable, Equatable {
    public var jid: JID
    /// Nil when it worked. 403: the person only accepts invitations; 409: already in the group; 404: not in it.
    public var error: Int?
    /// For someone who only accepts invitations (403): what an invitation to them needs.
    public var inviteCode: String?
    public var inviteExpiration: Int?
}

/// A setting of a group that its admins change.
public enum GroupSetting: Sendable, Equatable {
    /// Only admins send messages.
    case announce(Bool)
    /// Only admins change the name, picture and description.
    case locked(Bool)
    /// New members wait for an admin's approval.
    case approval(Bool)
    /// Only admins add members.
    case adminsAdd(Bool)
}

extension WAClient {
    public enum GroupMemberChange: String, Sendable {
        case add, remove, promote, demote
    }

    private func groupIQ(to: JID, _ content: Node) async throws -> Node {
        try await sendIQ(namespace: "w:g2", type: "set", to: to, content: [content])
    }

    /// A `<participant>` for someone to add: with their number when they go by a hidden id, and the privacy token when one is held.
    private func participantNode(_ jid: JID, adding: Bool) -> Node {
        let user = jid.nonAD
        var attrs: [String: Node.Attr] = ["jid": .jid(user)]
        guard adding else { return Node("participant", attrs) }
        if user.isLID, let phone = try? store.phone(forLID: user) { attrs["phone_number"] = .jid(phone) }
        let holder = user.isLID ? user : ((try? store.lid(forPhone: user)) ?? nil) ?? user
        if let token = try? store.privacyToken(user: holder) { return Node("participant", attrs, [Node("privacy", [:], token.token)]) }
        return Node("participant", attrs)
    }

    /// Creates a group with this account as its admin. People who only accept invitations are left out by WhatsApp.
    public func createGroup(name: String, participants: [JID]) async throws -> GroupInfo {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        var content = participants.map { participantNode($0, adding: true) }
        content.append(Node("member_add_mode", [:], Data("all_member_add".utf8)))
        content.append(Node("member_share_group_history_mode", [:], Data("all_member_share".utf8)))
        content.append(Node("ephemeral", ["expiration": "0"]))
        content.append(Node("membership_approval_mode", [:], [Node("group_join", ["state": "off"])]))
        let reply = try await groupIQ(to: .groupServerJID, Node("create", ["subject": .string(name)], content))
        guard let node = reply.child("group"), let group = Self.group(from: node) else { throw WAError("WhatsApp did not say which group it made") }
        groupCache[group.jid] = group
        return group
    }

    /// Adds, removes, promotes or demotes members. The result says, per person, whether WhatsApp did it.
    public func changeGroupMembers(_ group: JID, _ jids: [JID], _ change: GroupMemberChange) async throws -> [GroupMemberResult] {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        let reply = try await groupIQ(to: group.nonAD, Node(change.rawValue, [:], jids.map { participantNode($0, adding: change == .add) }))
        groupCache[group.nonAD] = nil
        senderKeyRecipients[group.nonAD] = nil
        // Someone who left the group holds the key its messages were sent with: the next message gets a new one.
        if change == .remove { forgetOwnSenderKey(group.nonAD) }
        return Self.memberResults(in: reply, change: change)
    }

    func forgetOwnSenderKey(_ group: JID) {
        for own in [device.id, device.lid].compactMap({ $0 }) { try? store.removeSenderKey(group: group.description, sender: own.signalAddress) }
    }

    /// The link people can join the group with (admins only). `reset` makes a new one: the old link stops working.
    public func groupInviteLink(_ group: JID, reset: Bool = false) async throws -> String {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        let reply = try await sendIQ(namespace: "w:g2", type: reset ? "set" : "get", to: group.nonAD, content: [Node("invite")])
        guard let code = reply.child("invite")?.string("code"), !code.isEmpty else { throw WAError("WhatsApp gave no invitation link") }
        return "https://chat.whatsapp.com/" + code
    }

    static func memberResults(in reply: Node, change: GroupMemberChange) -> [GroupMemberResult] {
        (reply.child(change.rawValue)?.children(tagged: "participant") ?? []).compactMap { node in
            guard let jid = node.jid("jid") else { return nil }
            let code = node.int("error")
            let request = node.child("add_request")
            return GroupMemberResult(
                jid: node.jid("phone_number") ?? jid, error: code == 200 ? nil : code, inviteCode: request?.string("code"),
                inviteExpiration: request?.int("expiration"))
        }
    }

    public func setGroupName(_ group: JID, _ name: String) async throws {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        _ = try await groupIQ(to: group.nonAD, Node("subject", [:], Data(name.utf8)))
        groupCache[group.nonAD] = nil
    }

    /// The code of an invitation link, whichever way it was written.
    public static func inviteCode(_ link: String) -> String? {
        var code = link.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://chat.whatsapp.com/", "http://chat.whatsapp.com/", "chat.whatsapp.com/"] where code.lowercased().hasPrefix(prefix) {
            code = String(code.dropFirst(prefix.count))
        }
        code = String(code.prefix { $0 != "?" && $0 != "/" && $0 != "#" })
        let allowed = code.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        return allowed && (16...32).contains(code.count) ? code : nil
    }

    /// What an invitation link leads to, without joining.
    public func group(fromInvite code: String) async throws -> GroupInfo {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        let reply = try await sendIQ(namespace: "w:g2", type: "get", to: .groupServerJID, content: [Node("invite", ["code": .string(code)])])
        guard let node = reply.child("group"), let group = Self.group(from: node) else { throw WAError("WhatsApp did not say which group that link is for") }
        return group
    }

    /// Joins the group of an invitation link. `pending`: an admin has to approve first.
    public func joinGroup(invite code: String) async throws -> (group: JID, pending: Bool) {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        let reply = try await groupIQ(to: .groupServerJID, Node("invite", ["code": .string(code)]))
        if let jid = reply.child("membership_approval_request")?.jid("jid") { return (jid.nonAD, true) }
        guard let jid = reply.child("group")?.jid("jid") else { throw WAError("WhatsApp did not say which group was joined") }
        return (jid.nonAD, false)
    }

    /// Replaces the group's description; an empty text removes it.
    public func setGroupDescription(_ group: JID, _ text: String) async throws {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        let previous = try await groupInfo(group.nonAD, cached: false).topicID
        var attrs: [String: Node.Attr] = ["id": .string(newMessageID())]
        if let previous, !previous.isEmpty { attrs["prev"] = .string(previous) }
        let node: Node
        if text.isEmpty {
            attrs["delete"] = "true"
            node = Node("description", attrs)
        } else {
            node = Node("description", attrs, [Node("body", [:], Data(text.utf8))])
        }
        _ = try await groupIQ(to: group.nonAD, node)
        groupCache[group.nonAD] = nil
    }

    public func setGroupSetting(_ group: JID, _ setting: GroupSetting) async throws {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        let node: Node
        switch setting {
        case .announce(let on): node = Node(on ? "announcement" : "not_announcement")
        case .locked(let on): node = Node(on ? "locked" : "unlocked")
        case .approval(let on): node = Node("membership_approval_mode", [:], [Node("group_join", ["state": on ? "on" : "off"])])
        case .adminsAdd(let on): node = Node("member_add_mode", [:], Data((on ? "admin_add" : "all_member_add").utf8))
        }
        _ = try await groupIQ(to: group.nonAD, node)
        groupCache[group.nonAD] = nil
    }

    /// The groups of a community, those this account has not joined included.
    public func communityGroups(_ community: JID) async throws -> [(jid: JID, name: String, isAnnouncements: Bool)] {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        let reply = try await sendIQ(namespace: "w:g2", type: "get", to: community.nonAD, content: [Node("sub_groups")])
        return Self.communityGroups(in: reply)
    }

    static func communityGroups(in reply: Node) -> [(jid: JID, name: String, isAnnouncements: Bool)] {
        (reply.child("sub_groups")?.children(tagged: "group") ?? []).compactMap { node in
            guard let id = node.string("id") else { return nil }
            let jid = id.contains("@") ? JID(id) : JID(user: id, server: JID.groupServer)
            guard let jid, jid.isGroup else { return nil }
            return (jid, node.string("subject") ?? "", node.child("default_sub_group") != nil)
        }
    }

    public func leaveGroup(_ group: JID) async throws {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        _ = try await groupIQ(to: .groupServerJID, Node("leave", [:], [Node("group", ["id": .jid(group.nonAD)])]))
        groupCache[group.nonAD] = nil
        senderKeyRecipients[group.nonAD] = nil
        forgetOwnSenderKey(group.nonAD)
    }
}
