import Foundation

// Creating and changing groups, after whatsmeow's group.go.

/// What WhatsApp answered for one person in a membership change.
public struct GroupMemberResult: Sendable, Equatable {
    public var jid: JID
    /// Nil when it worked. 403: the person only accepts invitations; 409: already in the group; 404: not in it.
    public var error: Int?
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
            return GroupMemberResult(jid: node.jid("phone_number") ?? jid, error: code == 200 ? nil : code)
        }
    }

    public func setGroupName(_ group: JID, _ name: String) async throws {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        _ = try await groupIQ(to: group.nonAD, Node("subject", [:], Data(name.utf8)))
        groupCache[group.nonAD] = nil
    }

    public func leaveGroup(_ group: JID) async throws {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        _ = try await groupIQ(to: .groupServerJID, Node("leave", [:], [Node("group", ["id": .jid(group.nonAD)])]))
        groupCache[group.nonAD] = nil
        senderKeyRecipients[group.nonAD] = nil
        forgetOwnSenderKey(group.nonAD)
    }
}
