import Foundation
import MCP
import WhatsAppStore

// A chat's own state: muted, pinned, archived, deleted. Written to the phone's state, so the phone and the user's
// other devices show the same. Nobody else sees any of it.

extension WhatsAppToolbox {
    var chatTools: [ToolDefinition] {
        [
            ToolDefinition(
                tool: Self.tool(
                    "update_chat", "Mute, pin or archive a chat",
                    "Mutes, pins or archives a chat, marks it unread, or undoes that. The user's phone and other devices follow; nobody else sees it. Archiving a chat unpins it. `unread` only puts the dot back on the chat: to send read receipts use mark_read.",
                    Schema.object(
                        [
                            "chat": Self.chatArgument, "archived": Schema.boolean("Archive the chat (true) or take it out of the archive (false)."),
                            "pinned": Schema.boolean("Pin the chat to the top (true) or unpin it (false)."),
                            "unread": Schema.boolean("Mark the chat unread (true), to come back to it later, or take the mark off (false)."),
                            "mute": Schema.string("How long to mute it: `8h`, `1w`, `always`, or `off` to unmute."),
                        ], required: ["chat"]), kind: .change, idempotent: true, openWorld: true),
                kind: .change, run: { [self] in try await updateChat($0) }),
            ToolDefinition(
                tool: Self.tool(
                    "delete_chat", "Delete a chat",
                    "Deletes a chat with its whole history, on the user's phone and other devices as well as here. It cannot be undone; the other people keep their copy. A group must be left first (`leave_group`). May wait for the user's OK.",
                    Schema.object(["chat": Self.chatArgument], required: ["chat"]), kind: .change, destructive: true, openWorld: true),
                kind: .change, run: { [self] in try await deleteChat($0) }),
            ToolDefinition(
                tool: Self.tool(
                    "clear_chat", "Empty a chat",
                    "Deletes every message of a chat, on the user's phone and other devices as well as here, and keeps the chat in the list. It cannot be undone; the other people keep their copy. May wait for the user's OK.",
                    Schema.object(["chat": Self.chatArgument], required: ["chat"]), kind: .change, destructive: true, openWorld: true),
                kind: .change, run: { [self] in try await clearChat($0) }),
            ToolDefinition(
                tool: Self.tool(
                    "star_message", "Star or unstar a message",
                    "Stars a message so it can be found again (`search_messages` with `starred`), or removes the star. The user's phone and other devices follow; nobody else sees it.",
                    Schema.object(
                        ["id": Self.messageID, "chat": Self.messageChat, "starred": Schema.boolean("False removes the star. Default true.")],
                        required: ["id"]), kind: .change, idempotent: true, openWorld: true),
                kind: .change, run: { [self] in try await starMessage($0) }),
        ]
    }

    private func updateChat(_ arguments: Arguments) async throws -> ToolReply {
        try requireChanges()
        let chat = try resolveChat(try arguments.requiredString("chat"))
        let archived = try arguments.bool("archived")
        let pinned = try arguments.bool("pinned")
        var params: [String: Any] = ["chat": chat]
        var said: [String] = []
        if let mute = try arguments.string("mute")?.lowercased() {
            switch mute {
            case "off": params["mute_until"] = 0
            case "always": params["mute_until"] = -1
            case "8h": params["mute_until"] = Date().addingTimeInterval(8 * 3600).timeIntervalSince1970.rounded()
            case "1w": params["mute_until"] = Date().addingTimeInterval(7 * 86_400).timeIntervalSince1970.rounded()
            default: throw ToolError("mute is one of 8h, 1w, always, off.")
            }
            said.append(mute == "off" ? "unmuted" : "muted")
        }
        if archived == true, pinned == true { throw ToolError("A chat cannot be both archived and pinned.") }
        if let archived {
            params["archived"] = archived
            said.append(archived ? "archived" : "unarchived")
        }
        if let unread = try arguments.bool("unread") {
            params["read"] = !unread
            said.append(unread ? "marked unread" : "marked read")
        }
        if let pinned {
            params["pinned"] = pinned
            said.append(pinned ? "pinned" : "unpinned")
        }
        guard !said.isEmpty else { throw ToolError("Say what to change: archived, pinned, unread or mute.") }
        let result = try await daemon("chat_state", params)
        return ToolReply(
            json: .obj([
                ("chat", .string(chat)), ("name", .string(chatName(chat))), ("muted", (result["muted"] as? Bool).map { .bool($0) }),
                ("archived", (result["archived"] as? Bool).map { .bool($0) }), ("pinned", (result["pinned"] as? Bool).map { .bool($0) }),
                ("unread", (result["read"] as? Bool).map { .bool(!$0) }),
            ]), summary: "\(said.joined(separator: ", ")) \(chatName(chat))")
    }

    private func clearChat(_ arguments: Arguments) async throws -> ToolReply {
        try requireChanges()
        let chat = try resolveChat(try arguments.requiredString("chat"), forSending: true)
        let name = chatName(chat)
        try await authorizeGroupChange(
            tool: "clear_chat", title: "Empty the chat with \(name)", to: [name],
            text: "Every message goes, on your phone and your other devices too. It cannot be undone.", what: "Emptying a chat", also: "deletions")
        _ = try await daemon("clear_chat", ["chat": chat])
        return ToolReply(json: .obj([("cleared", .bool(true)), ("chat", .string(chat)), ("name", .string(name))]), summary: "emptied the chat \(name)")
    }

    private func starMessage(_ arguments: Arguments) async throws -> ToolReply {
        try requireChanges()
        let message = try locate(arguments)
        let starred = try arguments.bool("starred") ?? true
        _ = try await daemon("message_state", ["chat": message.chat, "id": message.id, "starred": starred])
        return ToolReply(
            json: .obj([("id", .string(message.id)), ("chat", .string(message.chat)), ("starred", .bool(starred))]),
            summary: "\(starred ? "starred" : "unstarred") a message in \(message.chatName)")
    }

    private func deleteChat(_ arguments: Arguments) async throws -> ToolReply {
        try requireChanges()
        // By its exact name or its address: nothing is deleted on a guess.
        let chat = try resolveChat(try arguments.requiredString("chat"), forSending: true)
        let name = chatName(chat)
        // What the daemon would refuse is said before the user is asked for an OK.
        if settings.current.sendPolicy == .confirm { _ = try await daemon("delete_chat", ["chat": chat, "check": true]) }
        try await authorizeGroupChange(
            tool: "delete_chat", title: "Delete the chat with \(name)", to: [name],
            text: "The whole history goes, on your phone and your other devices too. It cannot be undone.", what: "Deleting a chat", also: "deletions")
        _ = try await daemon("delete_chat", ["chat": chat])
        return ToolReply(json: .obj([("deleted", .bool(true)), ("chat", .string(chat)), ("name", .string(name))]), summary: "deleted the chat \(name)")
    }
}
