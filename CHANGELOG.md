# Changelog

## Unreleased

- The app always shares one menu bar icon with the other MP Consulting apps while two or more are running. The
  switch for it is gone.
- **macOS 15 or later is required** (it was macOS 14): the MCP Swift SDK 1.0 needs it. 0.3.1 is the last version for
  macOS 14.

## 0.3.1 (2026-12-27)

- Updating from the app no longer installs a version that needs a newer macOS than this Mac has. The next version will
  need macOS 15: on macOS 14, install this one first.

## 0.3.0 (2026-12-17)

- The menu bar app shares one icon with the other MP Consulting menu bar apps while two or more are running
  ([menubar-kit](https://github.com/mp-consulting/menubar-kit)). Choosing WhatsApp MCP there opens the usual panel.
  Settings > "Share one icon with other MP Consulting apps" turns it off.

## 0.2.1 (2026-12-10)

- The app in the disk image carries its own notarization ticket, so its first launch works without a connection
  to Apple.
- The readme shows the app (pictures made from the demo account).

## 0.2.0 (2026-12-10)

- New tool `update_chat`: mute, pin or archive a chat. The phone and the other devices follow.
- New tool `delete_chat`: delete a chat with its history, on the phone too, after the user's OK.
- A chat deleted on the phone is deleted here as well.
- `update_chat` marks a chat unread; new tools `clear_chat` and `star_message`; `delete_message` can delete for you
  only (`for`: `me`). Stars, cleared chats and messages deleted on the phone are followed here.
- Polls: `send_poll` creates one, `get_poll` reads the votes (those received while connected).
- `send_contact` sends a contact card; `send_file` sends stickers (`sticker`) and GIFs (`gif`).
- Disappearing messages: a message sent to a chat with a timer carries it, and messages are removed here when their
  time is up. View-once media is not kept. Optional “typing…” before a message goes out (off by default).
- Groups: `join_group` (by invitation link, with a preview first), `update_group` (description, who can write, who
  can edit the group, who can add, approval of new members), and `update_group_members` can send an invitation to
  people who cannot be added directly (`invite`).
- `extract_text`: transcribes a voice note (macOS 26) and reads the text in photos and PDFs, on the Mac. The text
  is kept with the message, so search finds it.
- `get_profile`: a person's about text and profile picture, or a group's picture.
- `list_status` (contacts' status updates of the last 24 hours), `list_calls` (calls that rang while connected),
  `list_channels` and `read_channel` (the channels you follow, read only).
- Communities: `get_group` says which community a group belongs to, `list_community_groups` lists a community's
  groups (43 tools in all).
- The app: More settings is split into tabs (App, Numbers, Claude, Sending, Remote), and each approval asks its own
  question (a poll, a contact card, joining a group, a group's settings, deleting for you, emptying a chat).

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
