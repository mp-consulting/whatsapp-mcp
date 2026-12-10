import Foundation
import MCP
import WhatsAppStore

// Things to read beside the chats: contacts' status updates, who called, and the channels the user follows.

extension WhatsAppToolbox {
    static let statusChat = "status@broadcast"

    var extraTools: [ToolDefinition] {
        [
            ToolDefinition(
                tool: Self.tool(
                    "list_status", "Read contacts' status updates",
                    "The status updates (stories) the user's contacts posted in the last 24 hours, newest first, read from the local copy: only those received while this Mac was connected. Reading them here does not tell their authors. A photo or a video is fetched with save_attachment (pass chat `status@broadcast`).",
                    Schema.object(
                        ["from": Schema.string("Only this contact's updates: a name, a number or an address."), "limit": Schema.integer("Updates to return (default 30).", minimum: 1, maximum: 100)]),
                    kind: .read),
                kind: .read, run: { [self] in try listStatus($0) }),
            ToolDefinition(
                tool: Self.tool(
                    "list_calls", "List the calls that rang",
                    "The WhatsApp calls that came in while this Mac was connected, newest first: who and when, voice or video. It does not know whether a call was answered, and calls the user made are not listed.",
                    Schema.object(["limit": Schema.integer("Calls to return (default 30).", minimum: 1, maximum: 200)]), kind: .read),
                kind: .read, run: { [self] in try listCalls($0) }),
            ToolDefinition(
                tool: Self.tool(
                    "list_channels", "List the channels the user follows",
                    "Asks WhatsApp for the channels (newsletters) this number follows: name, description, followers.",
                    Schema.object([:]), kind: .change, idempotent: true, openWorld: true),
                // Not a read: it asks WhatsApp, which reads never do.
                kind: .change, run: { [self] in try await listChannels($0) }),
            ToolDefinition(
                tool: Self.tool(
                    "read_channel", "Read a channel's latest posts",
                    "Asks WhatsApp for the latest posts of a channel the user follows, oldest first. Text and captions only: files are not fetched. Nothing is posted or reacted to, and the posts are not kept on this Mac.",
                    Schema.object(
                        [
                            "channel": Schema.string("The channel: its name, or its address from list_channels."),
                            "limit": Schema.integer("Posts to return (default 20).", minimum: 1, maximum: 100),
                        ], required: ["channel"]), kind: .change, idempotent: true, openWorld: true),
                kind: .change, run: { [self] in try await readChannel($0) }),
        ]
    }

    private func listStatus(_ arguments: Arguments) throws -> ToolReply {
        let store = try self.store
        var query = MessageQuery()
        query.chat = Self.statusChat
        query.limit = try arguments.int("limit", default: 30, in: 1...100)
        if let from = try arguments.string("from") { query.sender = try resolveChat(from) }
        let now = Date()
        let updates = try store.messages(query).filter { ($0.expiresAt ?? .distantFuture) > now }
        return ToolReply(
            json: .obj([("updates", .array(updates.map { Render.message($0, inChat: true, limit: 2000) }))]),
            summary: "\(updates.count) status update\(updates.count == 1 ? "" : "s")")
    }

    private func listCalls(_ arguments: Arguments) throws -> ToolReply {
        let calls = try store.calls(limit: try arguments.int("limit", default: 30, in: 1...200))
        let store = try self.store
        let out: [JSON] = calls.map { call in
            .obj([
                ("from", .string(call.name)), ("chat", .string(call.chat)), ("at", Render.date(call.date)), ("video", call.isVideo ? .bool(true) : nil),
                ("group", call.group.map { .string(store.contactName($0)) }),
            ])
        }
        return ToolReply(json: .obj([("calls", .array(out))]), summary: "\(calls.count) call\(calls.count == 1 ? "" : "s")")
    }

    private func channels() async throws -> [[String: Any]] {
        try requireChanges()
        return (try await daemon("channels"))["channels"] as? [[String: Any]] ?? []
    }

    private func listChannels(_ arguments: Arguments) async throws -> ToolReply {
        let found = try await channels()
        let out: [JSON] = found.map { channel in
            .obj([
                ("channel", .string(channel["channel"] as? String ?? "")), ("name", .string(channel["name"] as? String ?? "")),
                ("about", (channel["about"] as? String).map { .string($0) }), ("followers", (channel["followers"] as? Int).map { .int(Int64($0)) }),
                ("muted", channel["muted"] as? Bool == true ? .bool(true) : nil),
            ])
        }
        return ToolReply(json: .obj([("channels", .array(out))]), summary: "\(found.count) channel\(found.count == 1 ? "" : "s")")
    }

    private func readChannel(_ arguments: Arguments) async throws -> ToolReply {
        let wanted = try arguments.requiredString("channel").trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = try arguments.int("limit", default: 20, in: 1...100)
        let known = try await channels()
        var address = wanted
        var name = wanted
        if wanted.hasSuffix("@newsletter") {
            name = known.first { $0["channel"] as? String == wanted }?["name"] as? String ?? wanted
        } else {
            let folded = wanted.lowercased()
            let exact = known.filter { ($0["name"] as? String)?.lowercased() == folded }
            let matches = exact.isEmpty ? known.filter { ($0["name"] as? String)?.lowercased().contains(folded) == true } : exact
            guard let match = matches.first else { throw ToolError("No followed channel is called “\(wanted)”: see list_channels.") }
            guard matches.count == 1 else {
                throw ToolError("Several channels match “\(wanted)”: " + matches.compactMap { $0["name"] as? String }.joined(separator: ", ") + ".")
            }
            address = match["channel"] as? String ?? ""
            name = match["name"] as? String ?? wanted
        }
        let posts = (try await daemon("channel_messages", ["channel": address, "limit": limit]))["messages"] as? [[String: Any]] ?? []
        let out: [JSON] = posts.map { post in
            let kind = post["kind"] as? String ?? "text"
            return .obj([
                ("id", .string(post["id"] as? String ?? "")), ("at", Render.date(Date(timeIntervalSince1970: post["at"] as? Double ?? 0))),
                ("kind", kind == "text" ? nil : .string(kind)), ("text", (post["text"] as? String).map { .string($0) }),
                ("views", (post["views"] as? Int).map { .int(Int64($0)) }),
            ])
        }
        return ToolReply(json: .obj([("channel", .string(address)), ("name", .string(name)), ("posts", .array(out))]), summary: "read \(posts.count) posts of \(name)")
    }
}
