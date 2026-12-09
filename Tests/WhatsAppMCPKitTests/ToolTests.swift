import Foundation
import MCP
import Testing
import WhatsAppFixtures
import WhatsAppStore

@testable import WhatsAppMCPKit

/// Records what the tools ask the daemon for.
final class FakeMessenger: Messenger, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(method: String, params: [String: Any])] = []
    var failure: String?
    /// Fails only calls whose `change` is this (a remove after an add that worked).
    var failingChange: String?

    var calls: [(method: String, params: [String: Any])] { lock.withLock { recorded } }

    func call(_ method: String, _ params: [String: Any], account: String) throws -> [String: Any] {
        var params = params
        params["_account"] = account
        lock.withLock { recorded.append((method, params)) }
        if let failure { throw ToolError(failure) }
        if let failingChange, params["change"] as? String == failingChange { throw ToolError("WhatsApp says too many group changes were made lately.") }
        switch method {
        case "status": return ["state": "connected", "jid": DemoData.me]
        case "mark_read": return ["marked": 2]
        case "download": return ["path": params["id"].map { "/tmp/demo-\($0).bin" } ?? ""]
        case "check_numbers": return ["numbers": ["33655500101": DemoData.lea]]
        case "create_group":
            let members = params["members"] as? [String] ?? []
            return ["group": "120363020000000099@g.us", "name": params["name"] ?? "", "members": Array(members.dropLast()), "not_added": Array(members.suffix(1))]
        case "chat_state":
            var out: [String: Any] = ["chat": params["chat"] ?? ""]
            if let until = (params["mute_until"] as? NSNumber)?.doubleValue { out["muted"] = until != 0 }
            for key in ["archived", "pinned"] { if let value = params[key] as? Bool { out[key] = value } }
            return out
        case "delete_chat": return ["chat": params["chat"] ?? "", "deleted": true]
        case "group_invite": return ["group": params["group"] ?? "", "link": "https://chat.whatsapp.com/" + (params["reset"] as? Bool == true ? "NEWCODE" : "OLDCODE")]
        case "group_members":
            let members = params["members"] as? [String] ?? []
            return ["results": members.enumerated().map { $0.offset == 0 ? ["jid": $0.element] : ["jid": $0.element, "error": 403] }]
        default: return ["id": "3EB0SENT", "chat": params["chat"] ?? "", "timestamp": 1]
        }
    }
}

@Suite struct ToolTests {
    let store: ChatStore
    let messenger = FakeMessenger()
    let toolbox: WhatsAppToolbox

    init() throws {
        let folder = NSTemporaryDirectory() + "whatsapp-tools-\(UUID().uuidString)"
        let store = try DemoData.makeStore(in: folder)
        self.store = store
        var settings = Settings()
        settings.sendPolicy = .allow
        try settings.save(to: URL(fileURLWithPath: folder + "/settings.json"))
        toolbox = WhatsAppToolbox(
            storeProvider: { _ in store }, accounts: { [Account(id: "default", label: "Main")] }, messenger: messenger, settings: SettingsProvider(url: URL(fileURLWithPath: folder + "/settings.json")),
            approvals: ApprovalCenter(), activity: nil)
    }

    func call(_ name: String, _ arguments: [String: Value] = [:]) async throws -> [String: Any] {
        let result = await toolbox.call(name, arguments: arguments)
        guard case .text(let text, _, _) = result.content.first else { throw ToolError("no text") }
        if result.isError == true { throw ToolError(text) }
        return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] ?? [:]
    }

    func error(_ name: String, _ arguments: [String: Value] = [:]) async -> String {
        do {
            _ = try await call(name, arguments)
            return ""
        } catch { return String(describing: error) }
    }

    @Test func toolNamesAreUniqueAndDescribed() {
        let names = toolbox.definitions.map(\.tool.name)
        #expect(Set(names).count == names.count)
        #expect(names.count == 29)
        for definition in toolbox.definitions { #expect((definition.tool.description ?? "").count > 30) }
        let readOnly = WhatsAppToolbox(storeProvider: { [store] _ in store }, accounts: { [Account(id: "default", label: "Main")] }, messenger: messenger,
            settings: SettingsProvider(url: URL(fileURLWithPath: NSTemporaryDirectory() + "whatsapp-ro-\(UUID().uuidString).json")), activity: nil, readOnly: true)
        #expect(!readOnly.listedDefinitions.contains { $0.kind == .send || $0.kind == .change })
    }

    @Test func listChatsShowsLatestFirstWithPreview() async throws {
        let reply = try await call("list_chats", ["limit": 3])
        let chats = try #require(reply["chats"] as? [[String: Any]])
        #expect(chats.count == 3)
        #expect(chats[0]["name"] as? String == "Famille ❤️")
        #expect(chats[0]["unread"] as? Int == 2)
        #expect((chats[0]["last_message"] as? [String: Any])?["from"] as? String == "Hugo Besson")
        #expect(reply["has_more"] as? Bool == true)
        let found = try await call("list_chats", ["query": "lisbonne"])
        #expect((found["chats"] as? [[String: Any]])?.first?["chat"] as? String == DemoData.trip)
    }

    @Test func readingAChatByName() async throws {
        let reply = try await call("get_messages", ["chat": "lea"])
        #expect(reply["chat"] as? String == DemoData.lea)
        let messages = try #require(reply["messages"] as? [[String: Any]])
        #expect(messages.count == 6)
        #expect(messages[0]["text"] as? String == "Tu es libre samedi soir ? On fête les 30 ans de Paul 🎉")
        #expect(messages[1]["from"] as? String == "me")
        #expect(messages[1]["reply_to"] as? String == messages[0]["id"] as? String)
        #expect((messages[0]["reactions"] as? [[String: Any]])?.first?["emoji"] as? String == "🎉")
        #expect((messages[4]["file"] as? [String: Any])?["type"] as? String == "image")
        #expect(await error("get_messages", ["chat": "nobody at all"]).contains("No chat or contact matches"))
    }

    @Test func searchByWordsSenderAndKind() async throws {
        var reply = try await call("search_messages", ["query": "devis"])
        #expect((reply["messages"] as? [[String: Any]])?.count == 2)
        reply = try await call("search_messages", ["query": "devis", "from": "me"])
        #expect((reply["messages"] as? [[String: Any]])?.count == 1)
        reply = try await call("search_messages", ["kind": "document"])
        let files = try #require(reply["messages"] as? [[String: Any]])
        #expect(Set(files.compactMap { ($0["file"] as? [String: Any])?["name"] as? String }) == ["devis-cuisine-v2.pdf", "facture-2031.pdf"])
        reply = try await call("search_messages", ["from": "Inès", "in": "group"])
        #expect((reply["messages"] as? [[String: Any]])?.allSatisfy { ($0["chat"] as? String)?.hasSuffix("@g.us") == true } == true)
        reply = try await call("search_messages", ["kind": "link"])
        #expect((reply["messages"] as? [[String: Any]])?.count == 1)
    }

    @Test func unreadOverviewSkipsMutedChats() async throws {
        let reply = try await call("unread_overview")
        let chats = try #require(reply["chats"] as? [[String: Any]])
        #expect(Set(chats.compactMap { $0["name"] as? String }) == ["Famille ❤️", "Hugo Besson", "Tom"])
        #expect(reply["unread_messages"] as? Int == 5)
        let all = try await call("unread_overview", ["include_muted": true])
        #expect((all["chats"] as? [[String: Any]])?.count == 4)
    }

    @Test func whoWaitsForWhom() async throws {
        let needs = try await call("needs_response")
        #expect(Set((needs["chats"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }) == ["Hugo Besson", "Tom", "Léa Fontaine"])
        let awaiting = try await call("awaiting_reply")
        let chats = try #require(awaiting["chats"] as? [[String: Any]])
        #expect(chats.map { $0["name"] as? String } == ["Inès Carvalho", "Sofia Almeida"])
        #expect(chats[0]["waiting_days"] as? Int == 4)
    }

    @Test func contactsAndGroups() async throws {
        let reply = try await call("find_contact", ["query": "renard"])
        let contact = try #require((reply["contacts"] as? [[String: Any]])?.first)
        #expect(contact["phone"] as? String == "+33655500106")
        let group = try await call("get_group", ["chat": "Copro"])
        #expect(group["only_admins_can_write"] as? Bool == true)
        #expect((group["members"] as? [[String: Any]])?.count == 3)
    }

    @Test func sendingResolvesTheRecipient() async throws {
        let reply = try await call("send_message", ["to": "Hugo Besson", "text": "Le montant me va."])
        #expect(reply["sent"] as? Bool == true)
        #expect(reply["to"] as? String == "Hugo Besson")
        let sent = try #require(messenger.calls.last)
        #expect(sent.method == "send_text")
        #expect(sent.params["chat"] as? String == DemoData.hugo)
        #expect(sent.params["text"] as? String == "Le montant me va.")
        _ = try await call("send_message", ["to": "+44 7700 900999", "text": "hello"])
        #expect(messenger.calls.last?.params["chat"] as? String == "447700900999@s.whatsapp.net")
        #expect(await error("send_message", ["to": "0612", "text": "x"]).contains("No chat or contact"))
        // No country code: it could be anyone's number.
        #expect(await error("send_message", ["to": "0655500199", "text": "x"]).contains("country code"))
        // Part of a name reads a chat, but never picks who gets a message.
        #expect(await error("send_message", ["to": "Renard", "text": "x"]).contains("Did you mean"))
        #expect((try await call("get_messages", ["chat": "Renard"]))["chat"] as? String == DemoData.plumber)
    }

    @Test func groupsAreCreatedAndChanged() async throws {
        let made = try await call("create_group", ["name": " Vacances ", "members": ["Hugo Besson", .string(DemoData.lea), "+44 7700 900999"]])
        #expect(made["created"] as? Bool == true)
        #expect(made["group"] as? String == "120363020000000099@g.us")
        #expect(made["members"] as? Int == 2)
        #expect((made["not_added"] as? [String])?.count == 1)
        var sent = try #require(messenger.calls.last)
        #expect(sent.method == "create_group")
        #expect(sent.params["name"] as? String == "Vacances")
        #expect(sent.params["members"] as? [String] == [DemoData.hugo, DemoData.lea, "447700900999@s.whatsapp.net"])

        let changed = try await call("update_group_members", ["group": .string(DemoData.family), "add": ["Hugo Besson", .string(DemoData.ines)], "remove": [.string(DemoData.marc)]])
        #expect((changed["added"] as? [String])?.count == 1)
        #expect((changed["removed"] as? [String])?.count == 1)
        let failed = try #require(changed["failed"] as? [[String: Any]])
        #expect(failed.count == 1)
        #expect(failed[0]["why"] as? String == "only accepts invitations")
        let changes = messenger.calls.suffix(2)
        #expect(changes.map(\.method) == ["group_members", "group_members"])
        #expect(changes.map { $0.params["change"] as? String } == ["add", "remove"])
        #expect(changes.allSatisfy { $0.params["group"] as? String == DemoData.family })

        // A remove that fails after the add went through still says who was added.
        messenger.failingChange = "remove"
        let half = try await call("update_group_members", ["group": .string(DemoData.family), "add": ["Hugo Besson"], "remove": [.string(DemoData.marc)]])
        #expect((half["added"] as? [String])?.count == 1)
        #expect(half["removed"] == nil)
        #expect(((half["failed"] as? [[String: Any]])?.first?["why"] as? String)?.hasPrefix("not removed: WhatsApp says") == true)
        #expect(await error("update_group_members", ["group": .string(DemoData.family), "remove": [.string(DemoData.marc)]]).contains("too many"))
        messenger.failingChange = nil

        // Admins: after adding, before removing.
        let admins = try await call("update_group_members", ["group": .string(DemoData.family), "add": [.string(DemoData.ines)], "promote": [.string(DemoData.ines)], "demote": [.string(DemoData.marc)]])
        #expect((admins["promoted"] as? [String])?.count == 1)
        #expect((admins["demoted"] as? [String])?.count == 1)
        #expect(messenger.calls.suffix(3).map { $0.params["change"] as? String } == ["add", "promote", "demote"])
        #expect(await error("update_group_members", ["group": .string(DemoData.family), "promote": [.string(DemoData.marc)], "demote": [.string(DemoData.marc)]]).contains("both promote and demote"))
        #expect(await error("update_group_members", ["group": .string(DemoData.family), "promote": [.string(DemoData.marc)], "remove": [.string(DemoData.marc)]]).contains("both promote and remove"))

        // The invitation link: read without an OK, replaced only with the send policy.
        let link = try await call("group_invite_link", ["group": .string(DemoData.family)])
        #expect(link["link"] as? String == "https://chat.whatsapp.com/OLDCODE")
        #expect(link["reset"] == nil)
        #expect(messenger.calls.last?.method == "group_invite")
        let fresh = try await call("group_invite_link", ["group": .string(DemoData.family), "reset": true])
        #expect(fresh["link"] as? String == "https://chat.whatsapp.com/NEWCODE")
        #expect(fresh["reset"] as? Bool == true)
        #expect(await error("group_invite_link", ["group": .string(DemoData.lea)]).contains("not a group"))

        let renamed = try await call("rename_group", ["group": .string(DemoData.trip), "name": "Lisbonne 2027"])
        #expect(renamed["renamed"] as? Bool == true)
        sent = try #require(messenger.calls.last)
        #expect(sent.method == "rename_group")
        #expect(sent.params["name"] as? String == "Lisbonne 2027")
        let left = try await call("leave_group", ["group": .string(DemoData.building)])
        #expect(left["left"] as? Bool == true)
        #expect(messenger.calls.last?.method == "leave_group")

        // What must never reach the daemon.
        let before = messenger.calls.count
        #expect(await error("create_group", ["name": "X", "members": []]).contains("at least one"))
        #expect(await error("create_group", ["name": "  ", "members": [.string(DemoData.lea)]]).contains("name"))
        #expect(await error("create_group", ["name": "X", "members": [.string(DemoData.family)]]).contains("a group, not a person"))
        #expect(await error("create_group", ["name": "X", "members": .array((0..<11).map { .string("+3365550\(1000 + $0)") })]).contains("At most 10"))
        #expect(await error("update_group_members", ["group": .string(DemoData.lea), "add": [.string(DemoData.hugo)]]).contains("not a group"))
        #expect(await error("update_group_members", ["group": .string(DemoData.family)]).contains("add, to remove"))
        #expect(await error("update_group_members", ["group": .string(DemoData.family), "add": [.string(DemoData.hugo)], "remove": [.string(DemoData.hugo)]]).contains("both"))
        #expect(await error("rename_group", ["group": .string(DemoData.family), "name": .string(String(repeating: "x", count: 101))]).contains("100 characters"))
        #expect(messenger.calls.count == before)
    }

    @Test func chatsAreMutedPinnedArchivedAndDeleted() async throws {
        let muted = try await call("update_chat", ["chat": .string(DemoData.lea), "mute": "8h"])
        #expect(muted["muted"] as? Bool == true)
        var sent = try #require(messenger.calls.last)
        #expect(sent.method == "chat_state")
        let until = try #require((sent.params["mute_until"] as? NSNumber)?.doubleValue)
        #expect(abs(until - Date().addingTimeInterval(8 * 3600).timeIntervalSince1970) < 60)
        _ = try await call("update_chat", ["chat": .string(DemoData.lea), "mute": "always"])
        #expect((messenger.calls.last?.params["mute_until"] as? NSNumber)?.doubleValue == -1)
        let off = try await call("update_chat", ["chat": .string(DemoData.lea), "mute": "OFF"])
        #expect(off["muted"] as? Bool == false)
        #expect((messenger.calls.last?.params["mute_until"] as? NSNumber)?.doubleValue == 0)

        let both = try await call("update_chat", ["chat": .string(DemoData.family), "archived": true, "pinned": false])
        #expect(both["archived"] as? Bool == true)
        #expect(both["pinned"] as? Bool == false)
        #expect(both["muted"] == nil)
        sent = try #require(messenger.calls.last)
        #expect(sent.params["archived"] as? Bool == true)
        #expect(sent.params["mute_until"] == nil)

        let before = messenger.calls.count
        #expect(await error("update_chat", ["chat": .string(DemoData.lea)]).contains("Say what to change"))
        #expect(await error("update_chat", ["chat": .string(DemoData.lea), "mute": "forever"]).contains("8h, 1w, always, off"))
        #expect(await error("update_chat", ["chat": .string(DemoData.lea), "archived": true, "pinned": true]).contains("both archived and pinned"))
        #expect(messenger.calls.count == before)

        let deleted = try await call("delete_chat", ["chat": .string(DemoData.lea)])
        #expect(deleted["deleted"] as? Bool == true)
        sent = try #require(messenger.calls.last)
        #expect(sent.method == "delete_chat")
        #expect(sent.params["chat"] as? String == DemoData.lea)
        #expect(sent.params["check"] == nil)
        // Not on part of a name.
        #expect(await error("delete_chat", ["chat": "Léa Fontai"]).contains("exactly"))
    }

    @Test func groupChangesFollowTheSendPolicy() async throws {
        let folder = NSTemporaryDirectory() + "whatsapp-nogroups-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        var settings = Settings()
        settings.sendPolicy = .never
        try settings.save(to: URL(fileURLWithPath: folder + "/settings.json"))
        let strict = WhatsAppToolbox(
            storeProvider: { [store] _ in store }, accounts: { [Account(id: "default", label: "Main")] }, messenger: messenger,
            settings: SettingsProvider(url: URL(fileURLWithPath: folder + "/settings.json")), activity: nil)
        for (tool, arguments) in [
            ("create_group", ["name": "X", "members": [.string(DemoData.lea)]] as [String: Value]),
            ("update_group_members", ["group": .string(DemoData.family), "remove": [.string(DemoData.marc)]]),
            ("rename_group", ["group": .string(DemoData.family), "name": "Y"]), ("leave_group", ["group": .string(DemoData.family)]),
            ("update_group_members", ["group": .string(DemoData.family), "promote": [.string(DemoData.marc)]]),
            ("group_invite_link", ["group": .string(DemoData.family), "reset": true]),
            ("delete_chat", ["chat": .string(DemoData.lea)]),
        ] {
            let result = await strict.call(tool, arguments: arguments)
            #expect(result.isError == true)
        }
        #expect(messenger.calls.isEmpty)
    }

    @Test func sendPolicyNeverRefuses() async throws {
        let folder = NSTemporaryDirectory() + "whatsapp-never-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        var settings = Settings()
        settings.sendPolicy = .never
        try settings.save(to: URL(fileURLWithPath: folder + "/settings.json"))
        let strict = WhatsAppToolbox(
            storeProvider: { [store] _ in store }, accounts: { [Account(id: "default", label: "Main")] }, messenger: messenger, settings: SettingsProvider(url: URL(fileURLWithPath: folder + "/settings.json")),
            activity: nil)
        let result = await strict.call("send_message", arguments: ["to": .string(DemoData.lea), "text": "x"])
        #expect(result.isError == true)
        #expect(messenger.calls.isEmpty)
    }

    @Test func reactionsEditsAndDeletionsNameTheirMessage() async throws {
        let messages = try #require((try await call("get_messages", ["chat": .string(DemoData.lea)]))["messages"] as? [[String: Any]])
        let theirs = try #require(messages[0]["id"] as? String)
        let mine = try #require(messages[1]["id"] as? String)
        _ = try await call("react_to_message", ["id": .string(theirs), "emoji": "👍"])
        #expect(messenger.calls.last?.method == "react")
        #expect(messenger.calls.last?.params["chat"] as? String == DemoData.lea)
        #expect(await error("edit_message", ["id": .string(theirs), "text": "x"]).contains("own messages"))
        #expect(await error("delete_message", ["id": .string(theirs)]).contains("own messages"))
        _ = try await call("delete_message", ["id": .string(mine)])
        #expect(messenger.calls.last?.method == "revoke")
        _ = try await call("mark_read", ["chat": "Famille"])
        #expect(messenger.calls.last?.params["chat"] as? String == DemoData.family)
    }

    @Test func exportWritesTheChat() async throws {
        let path = NSTemporaryDirectory() + "whatsapp-export-\(UUID().uuidString)/lea.txt"
        let reply = try await call("export_chat", ["chat": .string(DemoData.lea), "path": .string(path)])
        #expect(reply["messages"] as? Int == 6)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(text.contains("Léa Fontaine: 20h chez nous."))
        #expect(text.contains("Me: Parfait, je prends un fraisier."))
        #expect(text.contains("<image>"))
    }

    @Test func daemonErrorsComeBackAsToolErrors() async throws {
        messenger.failure = "No phone is linked."
        #expect(await error("send_message", ["to": .string(DemoData.lea), "text": "x"]).contains("No phone is linked"))
        let status = try await call("whatsapp_status")
        #expect(status["state"] as? String == "daemon_not_running")
        #expect(status["messages"] as? Int ?? 0 > 30)
    }

    @Test func severalNumbers() async throws {
        let folder = NSTemporaryDirectory() + "whatsapp-two-\(UUID().uuidString)"
        let work = try ChatStore(path: folder + "/work.sqlite", readOnly: false)
        try work.setMeta("own_jid", "351915550200@s.whatsapp.net")
        try work.write { db in
            try db.upsertContact("351915550201@s.whatsapp.net", savedName: "Rui Costa")
            try db.saveMessage(
                MessageRecord(chat: "351915550201@s.whatsapp.net", id: "W1", sender: "351915550201@s.whatsapp.net", isFromMe: false, date: Date(), kind: "text", text: "Reunião às 10h"),
                live: true)
        }
        var settings = Settings()
        settings.sendPolicy = .allow
        try settings.save(to: URL(fileURLWithPath: folder + "/settings.json"))
        let both = WhatsAppToolbox(
            storeProvider: { [store] in $0 == "default" ? store : work },
            accounts: { [Account(id: "default", label: "Main"), Account(id: "a1b2c3", label: "Work")] },
            messenger: messenger, settings: SettingsProvider(url: URL(fileURLWithPath: folder + "/settings.json")), activity: nil)
        func run(_ name: String, _ arguments: [String: Value]) async -> (text: String, failed: Bool) {
            let result = await both.call(name, arguments: arguments)
            guard case .text(let text, _, _) = result.content.first else { return ("", true) }
            return (text, result.isError == true)
        }
        // Reads default to the first number, and take the other by label or number.
        #expect(await run("list_chats", [:]).text.contains("Famille"))
        #expect(await run("list_chats", ["account": "work"]).text.contains("Rui Costa"))
        #expect(await run("list_chats", ["account": "+351 915 550 200"]).text.contains("Rui Costa"))
        #expect(await run("list_chats", ["account": "nope"]).failed)
        // Sending never guesses which number.
        let unnamed = await run("send_message", ["to": "Rui Costa", "text": "ok"])
        #expect(unnamed.failed && unnamed.text.contains("Pass account"))
        #expect(messenger.calls.isEmpty)
        #expect(!(await run("send_message", ["to": "Rui Costa", "text": "ok", "account": "Work"])).failed)
        #expect(messenger.calls.last?.params["_account"] as? String == "a1b2c3")
        #expect(messenger.calls.last?.params["chat"] as? String == "351915550201@s.whatsapp.net")
        let status = await run("whatsapp_status", ["account": "Work"])
        #expect(status.text.contains("\"accounts\"") && status.text.contains("+351915550200"))
    }
}
