# Changelog

## Unreleased

- New tool `update_chat`: mute, pin or archive a chat. The phone and the other devices follow.
- New tool `delete_chat`: delete a chat with its history, on the phone too, after the user's OK (29 tools in all).
- A chat deleted on the phone is deleted here as well.

## 0.1.2 (2026-12-09)

- `update_group_members` also makes members admins and plain members again (`promote`, `demote`).
- New tool `group_invite_link`: the link to join a group, for people who only accept invitations; `reset` replaces it
  (27 tools in all).
- After someone leaves a group or is removed from it, the group's next message is encrypted with a new key.
- When phone state cannot be stored, only that collection is read again, not all three.
- An approval that times out says the wait can be made longer in the app's settings.

## 0.1.1 (2026-12-09)

- Contact names come from the phone's address book (app state sync), and follow when a contact is added, renamed or
  removed there. People are found by the name you saved them under, not only the name they chose.
- Chats muted, archived, pinned or marked as read on the phone show that way here too.
- Four group tools: `create_group`, `update_group_members`, `rename_group`, `leave_group` (26 tools in all). Each waits
  for approval like a message, and takes at most 10 people at a time.
- The sync of what the phone keeps is checked as a whole (collection hash and signatures), so a missed change is
  noticed and read again.
- Fixed: reactions were accepted by WhatsApp but reached nobody. So were edits and deletions in some cases.
- Fixed: a group this number left or was removed from no longer shows it as a member.
- Fixed: a key the phone never sends held chat state back for more than the one day intended.
- Fixed: adding and removing group members in one call no longer hides the additions when the removal fails.
- The approval prompt says what it does: "Delete this message?", "Leave this group?", with buttons to match.
- `build-app.sh --install` restarts the daemon of every linked number, not only the first.

## 0.1.0 (2026-12-09)

First version.

- Links this Mac to a WhatsApp account as a linked device (QR code in the menu bar app or `whatsapp-mcp link`), with
  the protocol written in Swift: Noise handshake, Signal sessions and group sender keys, history sync, media.
- A daemon holds the connection and keeps a local copy of the chats (SQLite with full-text search).
- 22 MCP tools: read and search chats, contacts and groups; unread overview, who waits for whom, statistics; send
  text, files and locations; react, edit, delete, mark as read; save attachments and export chats.
- Sends wait for approval in the menu bar app by default.
- Thirteen Claude skills, remote access for claude.ai, the updater, and the Claude extension (`.mcpb`).
- Several numbers: one account per number, each with its own chats and daemon; every tool takes `account`.
