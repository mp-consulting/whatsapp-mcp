import Foundation

// Read-only extras: who called, and the channels the account follows.

/// A call that rang on this account. Calls themselves are not handled: only that one came in.
public struct IncomingCall: Sendable, Equatable {
    public var id: String
    public var from: JID
    public var date: Date
    public var isVideo: Bool
    public var group: JID?
}

/// A channel (newsletter) the account follows.
public struct Channel: Sendable, Equatable {
    public var jid: JID
    public var name: String
    public var about: String?
    public var followers: Int?
    public var isMuted = false
}

public struct ChannelMessage: Sendable {
    public var id: String
    public var serverID: Int
    public var date: Date
    public var content: MessageContent
    public var views: Int?
}

extension WAClient {
    /// The call an incoming `<call>` announces, when it is the start of one.
    static func call(from node: Node) -> IncomingCall? {
        guard let offer = node.child("offer"), let id = offer.string("call-id"), !id.isEmpty else { return nil }
        guard let from = offer.jid("caller_pn") ?? offer.jid("call-creator") ?? node.jid("from") else { return nil }
        return IncomingCall(
            id: id, from: from.nonAD, date: node.date("t") ?? Date(), isVideo: offer.child("video") != nil, group: offer.jid("group-jid")?.nonAD)
    }

    /// A query on WhatsApp's GraphQL side, answered as JSON.
    private func mex(_ queryID: String, variables: [String: Any]) async throws -> [String: Any] {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        let payload = try JSONSerialization.data(withJSONObject: ["variables": variables])
        let reply = try await sendIQ(namespace: "w:mex", type: "get", content: [Node("query", ["query_id": .string(queryID)], payload)])
        guard let result = reply.child("result"), let bytes = result.bytes else { throw WAError("WhatsApp's answer has no result") }
        guard result.string("format") != "argo", let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw WAError("WhatsApp answered in a format this version does not read")
        }
        if let errors = object["errors"] as? [[String: Any]], !errors.isEmpty, object["data"] as? [String: Any] == nil {
            throw WAError("WhatsApp refused that query")
        }
        return object["data"] as? [String: Any] ?? [:]
    }

    /// The channels this account follows.
    public func followedChannels() async throws -> [Channel] {
        Self.channels(in: try await mex("6388546374527196", variables: [:]))
    }

    static func channels(in data: [String: Any]) -> [Channel] {
        (data["xwa2_newsletter_subscribed"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let jid = (entry["id"] as? String).flatMap({ JID($0) }), jid.isNewsletter else { return nil }
            let thread = entry["thread_metadata"] as? [String: Any] ?? [:]
            func text(_ key: String) -> String? { (thread[key] as? [String: Any])?["text"] as? String }
            let followers = (thread["subscribers_count"] as? String).flatMap { Int($0) } ?? thread["subscribers_count"] as? Int
            let mute = ((entry["viewer_metadata"] as? [String: Any])?["mute"] as? String)?.lowercased()
            return Channel(jid: jid, name: text("name") ?? "", about: text("description").flatMap { $0.isEmpty ? nil : $0 }, followers: followers, isMuted: mute == "on")
        }
    }

    /// The latest posts of a channel, oldest first.
    public func channelMessages(_ channel: JID, count: Int, before: Int? = nil) async throws -> [ChannelMessage] {
        guard isConnected else { throw WAError("not connected to WhatsApp") }
        var attrs: [String: Node.Attr] = ["type": "jid", "jid": .jid(channel), "count": .string(String(count))]
        if let before { attrs["before"] = .string(String(before)) }
        let reply = try await sendIQ(namespace: "newsletter", type: "get", content: [Node("messages", attrs)])
        return Self.channelMessages(in: reply)
    }

    static func channelMessages(in reply: Node) -> [ChannelMessage] {
        (reply.child("messages")?.children(tagged: "message") ?? []).compactMap { node in
            guard let id = node.string("id"), let bytes = node.child("plaintext")?.bytes, let proto = try? ProtoMessage(bytes) else { return nil }
            return ChannelMessage(
                id: id, serverID: node.int("server_id") ?? 0, date: node.date("t") ?? Date(), content: MessageContent(proto),
                views: node.child("views_count")?.int("count"))
        }.sorted { $0.date < $1.date }
    }
}
