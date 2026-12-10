import Foundation

/// A group's name and members.
public struct GroupInfo: Sendable {
    public struct Participant: Sendable {
        public var jid: JID
        public var phone: JID?
        public var lid: JID?
        public var isAdmin: Bool
    }

    public var jid: JID
    public var name: String
    public var topic: String?
    /// The id of the current description, which a new one must name.
    public var topicID: String?
    /// Only admins change the name, picture and description.
    public var isLocked = false
    /// New members wait for an admin's approval.
    public var needsApproval = false
    public var memberCount: Int?
    public var created: Date?
    public var owner: JID?
    /// `lid` when members are addressed by their hidden ids.
    public var addressingMode: String?
    public var isAnnounce = false
    public var isCommunity = false
    /// The community this group belongs to.
    public var community: JID?
    /// The community's own announcement group.
    public var isCommunityAnnouncements = false
    public var participants: [Participant]
}

public struct UserInfo: Sendable {
    public var jid: JID
    public var lid: JID?
    public var status: String?
    public var devices: [JID]
    public var businessName: String?
}

extension WAClient {
    func usync(_ jids: [JID], mode: String, context: String, query: [Node]) async throws -> Node {
        let users = jids.map { jid -> Node in
            let plain = jid.nonAD
            if plain.server == JID.legacyUserServer {
                return Node("user", [:], [Node("contact", [:], Data(plain.description.utf8))])
            }
            return Node("user", ["jid": .jid(plain)])
        }
        let reply = try await sendIQ(
            namespace: "usync", type: "get",
            content: [
                Node("usync", ["sid": .string(nextID()), "mode": .string(mode), "last": "true", "index": "0", "context": .string(context)], [
                    Node("query", [:], query), Node("list", [:], users),
                ])
            ])
        guard let list = reply.child("usync", "list") else { throw WAError("WhatsApp's answer to a user query has no list") }
        return list
    }

    static func devices(of user: JID, in node: Node?) -> [JID] {
        (node?.child("device-list")?.children(tagged: "device") ?? []).compactMap { device in
            guard let id = device.int("id") else { return nil }
            var jid = user.nonAD
            jid.device = UInt16(truncatingIfNeeded: id)
            if device.string("is_hosted") == "true" { jid.server = user.isLID ? JID.hostedLIDServer : JID.hostedServer }
            return jid
        }
    }

    /// Every device of the given users (cached until a send shows the list changed).
    func devices(of users: [JID]) async throws -> [JID] {
        var devices: [JID] = []
        var unknown: [JID] = []
        for user in users.map(\.nonAD) {
            if let cached = deviceCache[user], !cached.isEmpty { devices += cached } else { unknown.append(user) }
        }
        guard !unknown.isEmpty else { return devices }
        let list = try await usync(unknown, mode: "query", context: "message", query: [Node("devices", ["version": "2"])])
        for user in list.children(tagged: "user") {
            guard let jid = user.jid("jid") else { continue }
            let found = Self.devices(of: jid, in: user.child("devices"))
            deviceCache[jid.nonAD] = found
            devices += found
        }
        return devices
    }

    public func userInfo(_ jids: [JID]) async throws -> [JID: UserInfo] {
        let list = try await usync(
            jids, mode: "full", context: "background",
            query: [
                Node("business", [:], [Node("verified_name")]), Node("status"), Node("picture"), Node("devices", ["version": "2"]), Node("lid"),
            ])
        var out: [JID: UserInfo] = [:]
        for user in list.children(tagged: "user") {
            guard let jid = user.jid("jid") else { continue }
            let lid = user.child("lid")?.jid("val")
            if let lid, !lid.isEmpty, jid.server == JID.userServer { try? store.saveLIDMapping(lid: lid.nonAD, phone: jid.nonAD) }
            out[jid.nonAD] = UserInfo(
                jid: jid.nonAD, lid: lid.flatMap { $0.isEmpty ? nil : $0.nonAD },
                status: user.child("status")?.bytes.map { String(decoding: $0, as: UTF8.self) },
                devices: Self.devices(of: jid, in: user.child("devices")), businessName: nil)
        }
        return out
    }

    /// Where a person's or a group's profile picture can be fetched. Nil when there is none, or it is not shown to this account.
    public func profilePictureURL(_ jid: JID, preview: Bool = false) async throws -> URL? {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        var content: [Node] = []
        let user = jid.nonAD
        if user.isUser {
            let holder = user.isLID ? user : ((try? store.lid(forPhone: user)) ?? nil) ?? user
            if let token = try? store.privacyToken(user: holder) { content = [Node("tctoken", [:], token.token)] }
        }
        let picture = Node("picture", ["query": "url", "type": preview ? "preview" : "image"], content)
        do {
            let reply = try await sendIQ(namespace: "w:profile:picture", type: "get", target: user, content: [picture])
            return Self.pictureURL(in: reply)
        } catch let error as IQError where error.code == 404 || error.code == 401 {
            return nil
        }
    }

    /// Only an address on WhatsApp's own servers is followed.
    static func pictureURL(in reply: Node) -> URL? {
        guard let node = reply.child("picture"), node.int("status") != 204, let text = node.string("url"), let url = URL(string: text),
            url.scheme == "https", let host = url.host?.lowercased(), host == "whatsapp.net" || host.hasSuffix(".whatsapp.net")
        else { return nil }
        return url
    }

    /// Which of these phone numbers (digits, with country code) have WhatsApp, and under which address.
    public func isOnWhatsApp(_ phones: [String]) async throws -> [String: JID] {
        let jids = phones.map { JID(user: $0.hasPrefix("+") ? $0 : "+" + $0, server: JID.legacyUserServer) }
        let list = try await usync(
            jids, mode: "query", context: "interactive",
            query: [Node("contact", ["addressing_mode": "lid"]), Node("business", [:], [Node("verified_name")])])
        var out: [String: JID] = [:]
        for user in list.children(tagged: "user") {
            guard let contact = user.child("contact"), contact.string("type") == "in" else { continue }
            let jid = user.jid("jid")
            let phone = user.jid("pn_jid") ?? (jid?.server == JID.userServer ? jid : nil)
            if let jid, jid.isLID, let phone { try? store.saveLIDMapping(lid: jid.nonAD, phone: phone.nonAD) }
            let query = contact.bytes.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let digits = query.filter(\.isNumber)
            if let address = phone ?? jid { out[digits] = address.nonAD }
        }
        return out
    }

    /// The hidden id of a phone-number address, asking the server when it is not known yet.
    func lid(for phone: JID) async throws -> JID? {
        if let known = try store.lid(forPhone: phone.nonAD) { return known }
        return try await userInfo([phone])[phone.nonAD]?.lid
    }

    // MARK: Groups

    static func group(from node: Node) -> GroupInfo? {
        guard let id = node.string("id") else { return nil }
        var info = GroupInfo(
            jid: JID(user: id, server: JID.groupServer), name: node.string("subject") ?? "", created: node.date("creation"),
            owner: node.jid("creator"), addressingMode: node.string("addressing_mode"), participants: [])
        for child in node.children {
            switch child.tag {
            case "participant":
                guard let jid = child.jid("jid") else { continue }
                info.participants.append(
                    GroupInfo.Participant(
                        jid: jid, phone: child.jid("phone_number") ?? (jid.server == JID.userServer ? jid : nil),
                        lid: child.jid("lid") ?? (jid.isLID ? jid : nil), isAdmin: child.string("type") != nil))
            case "description":
                info.topic = child.child("body")?.bytes.map { String(decoding: $0, as: UTF8.self) }
                info.topicID = child.string("id")
            case "announcement": info.isAnnounce = true
            case "locked": info.isLocked = true
            case "membership_approval_mode": info.needsApproval = child.child("group_join")?.string("state") == "on"
            case "parent": info.isCommunity = true
            case "linked_parent": info.community = child.jid("jid")?.nonAD
            case "default_sub_group": info.isCommunityAnnouncements = true
            default: break
            }
        }
        info.memberCount = node.int("size")
        return info
    }

    private func remember(_ group: GroupInfo) {
        groupCache[group.jid] = group
        for participant in group.participants {
            if let lid = participant.lid, let phone = participant.phone { try? store.saveLIDMapping(lid: lid.nonAD, phone: phone.nonAD) }
        }
    }

    public func groupInfo(_ jid: JID, cached: Bool = true) async throws -> GroupInfo {
        if cached, let known = groupCache[jid] { return known }
        let reply = try await sendIQ(namespace: "w:g2", type: "get", to: jid, content: [Node("query", ["request": "interactive"])])
        guard let node = reply.child("group"), let info = Self.group(from: node) else { throw WAError("no such group, or not a member") }
        remember(info)
        return info
    }

    public func joinedGroups() async throws -> [GroupInfo] {
        let reply = try await sendIQ(
            namespace: "w:g2", type: "get", to: .groupServerJID,
            content: [Node("participating", [:], [Node("participants"), Node("description")])])
        let nodes = reply.child("groups")?.children(tagged: "group") ?? []
        let groups = nodes.compactMap(Self.group(from:))
        unreadableJoinedGroups = nodes.count - groups.count
        for group in groups { remember(group) }
        return groups
    }
}
