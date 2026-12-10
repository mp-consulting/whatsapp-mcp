<p align="center"><img src="docs/images/icon.png" width="128" height="128" alt="WhatsApp MCP icon"></p>

<h1 align="center">WhatsApp MCP</h1>

An [MCP](https://modelcontextprotocol.io) server that lets Claude read, search and answer your WhatsApp chats from
your Mac, with a menu bar app where you link your phone and approve what gets sent. Written in Swift, no other
runtime needed.

> [!WARNING]
> This is an unofficial client. It links to your account the way WhatsApp Web does, but WhatsApp does not allow
> third-party linked devices, and it can restrict or ban accounts that use them. Use it with an account you can
> afford to lose access to, and do not use it for bulk or automated messaging. Not affiliated with WhatsApp or Meta.

<p align="center">
<picture><source media="(prefers-color-scheme: light)" srcset="docs/images/tab-whatsapp-light.png"><img src="docs/images/tab-whatsapp.png" width="300" alt="The menu bar panel: link status and what Claude asked for"></picture>
<picture><source media="(prefers-color-scheme: light)" srcset="docs/images/tab-claude-light.png"><img src="docs/images/tab-claude.png" width="300" alt="The Claude tab: connections and skills"></picture>
</p>
<p align="center">
<picture><source media="(prefers-color-scheme: light)" srcset="docs/images/approval-samples-light.png"><img src="docs/images/approval-samples.png" width="340" alt="Approvals: each request says what it will do"></picture>
<picture><source media="(prefers-color-scheme: light)" srcset="docs/images/settings-sending-light.png"><img src="docs/images/settings-sending.png" width="400" alt="Settings: what Claude may send and change"></picture>
</p>

## How it works

```
WhatsApp servers ⇄ daemon (whatsapp-mcp daemon) → chats.sqlite ← MCP servers (one per client) ← Claude
                        ↑ send, react, download …  ─────────────────┘
```

- **Link once.** The menu bar app (or `whatsapp-mcp link`) shows a QR code; scan it with WhatsApp › Settings ›
  Linked devices. The phone then shares recent history, and every message after that arrives live.
- **One daemon holds the connection** and writes what it receives to a SQLite database on this Mac, with a
  full-text index. It starts with the app, or when a client first needs it.
- **Reads are local.** Listing chats and searching years of messages takes milliseconds and works offline.
- **Sends go through the daemon**, end-to-end encrypted like any WhatsApp message, after you approve them.

## Install

With [Homebrew](https://brew.sh) (macOS 14 or later):

```sh
brew install --cask mp-consulting/tap/whatsapp-mcp
```

Or download `WhatsAppMCP-<version>.dmg` from the [latest release](https://github.com/mp-consulting/whatsapp-mcp/releases/latest)
and drag the app to Applications. Both are signed and notarized. In the Claude app you can also install the
`.mcpb` extension from the same page.

Or build from source (Xcode 26):

```sh
Scripts/build-app.sh --install     # builds, signs, copies to ~/Applications and opens the app
```

Then, in the menu bar app:

1. **Chats** tab › *Link…*, and scan the code with your phone.
2. **Claude** tab › *Connect* for Claude Code and/or the Claude app.

Or from a terminal: `whatsapp-mcp link`, then `whatsapp-mcp install`.

## What Claude can do

| | Tools |
|---|---|
| Read | `list_chats`, `get_messages`, `get_message`, `search_messages`, `find_contact`, `get_group`, `get_poll` |
| Overview | `unread_overview`, `needs_response`, `awaiting_reply`, `chat_statistics`, `wait_for_message`, `whatsapp_status` |
| Send | `send_message`, `send_file` (also stickers and GIFs), `send_location`, `send_poll`, `send_contact`, `edit_message` |
| Change | `react_to_message`, `mark_read`, `delete_message` (for everyone or for you), `star_message` |
| Chats | `update_chat` (mute, pin, archive, mark unread), `clear_chat`, `delete_chat` |
| Groups | `create_group`, `update_group_members` (add, remove, make admin, invite), `rename_group`, `update_group` (description, admin-only settings), `join_group`, `leave_group`, `group_invite_link`, `list_community_groups` |
| Files | `save_attachment`, `export_chat`, `extract_text` (voice note → text, text in photos and PDFs) |
| People | `check_numbers`, `get_profile` (about text, picture) |
| Beside the chats | `list_status`, `list_calls`, `list_channels`, `read_channel` |

Search understands words, a sender, a chat, a period and a kind (`document`, `image`, `link`, `voice`…). Photos,
videos, documents and voice notes are downloaded when you ask to save them.

Voice notes are transcribed and photos and PDFs read **on your Mac** (Apple's speech and text recognition; voice
notes need macOS 26): nothing is sent to a service, and the text is then found by search. Messages sent to a chat
with disappearing messages carry its timer, and view-once media stays on the phone.

**Several numbers.** Link as many as you have (*Link another number…* in the app, or `whatsapp-mcp accounts add Work`).
Each keeps its own chats. Every tool takes `account`; reading defaults to the first number, and sending always asks
which one when there are several.

Not there yet: status updates, calls, joining a group by its link, and muting or archiving a chat from here (what you mute,
archive, pin or mark as read on the phone does show). Contact names come from the phone's address book, then from the
names people set for themselves.

## Skills

Thirteen Claude skills ship with the server (`whatsapp-mcp skills install`, or the app's Claude tab):

| Skill | What it does |
|---|---|
| `/whatsapp-catch-up` | What you missed: unread chats summarized, most important first |
| `/whatsapp-reply-writer` | Drafts replies in your voice after reading the conversation |
| `/whatsapp-follow-up` | Finds people who never answered and drafts short nudges |
| `/whatsapp-research` | Answers questions from your chats, quoting the messages |
| `/whatsapp-group-digest` | Summarizes a busy group: decisions, questions for you, dates |
| `/whatsapp-files` | Finds and saves the photos, documents and voice notes people sent |
| `/whatsapp-weekly-report` | Who you talked to, what is still open, where the noise is |
| `/whatsapp-plans` | Lists the plans, dates and places agreed in your chats |
| `/whatsapp-meeting-prep` | Briefs you on a person before a call: last contact, what is open |
| `/whatsapp-links` | Gathers the links, places and recommendations people sent, by topic |
| `/whatsapp-money` | Works out who owes what from the amounts mentioned in a chat |
| `/whatsapp-translate` | Translates a chat and drafts replies in the other person's language |
| `/whatsapp-voice-notes` | Lists voice notes by sender, transcribes them on your Mac and saves them |

## You stay in control

- **Sending asks first.** By default every message, file, edit and location waits for your OK in the menu bar app,
  which shows the recipient and the text. You can switch to *send right away* or *never* in Settings.
- **Reading never marks as read.** Blue ticks are only sent by `mark_read`.
- **Read-only mode**: `whatsapp-mcp --read-only` offers only the reading tools.
- **Files**: saving and sending are limited to the folders you allow, and never touch keys, credentials or other
  apps' data.
- **Your data stays on the Mac.** Chats and the account's keys are in
  `~/Library/Application Support/whatsapp-mcp`, readable only by your user. Nothing is sent anywhere except to
  WhatsApp, and to the AI client you ask.
- **Unlink any time**: Settings › Linked phone, `whatsapp-mcp unlink [--erase]`, or from the phone's Linked devices.

## claude.ai and your phone

With Settings › Remote access on, the app serves MCP over HTTP with OAuth, for claude.ai through a tunnel you
run. See [docs/remote.md](docs/remote.md).

## Command line

```
whatsapp-mcp [--read-only] [--write-dir DIR]... [--attach-dir DIR]...   serve MCP over stdio
whatsapp-mcp link | unlink [--erase] | status | daemon        (each takes --account NAME)
whatsapp-mcp accounts [add LABEL | rename ID LABEL | remove ID]
whatsapp-mcp doctor
whatsapp-mcp install | uninstall [claude-code | claude-desktop | all]
whatsapp-mcp skills [list | install | uninstall | export DIR]
whatsapp-mcp call <tool> ['{"json":"arguments"}']
whatsapp-mcp remote [--port N] [--listen ADDRESS] [--address URL]
```

## Development

```sh
swift build --scratch-path ~/Library/Caches/whatsapp-mcp-build
swift test  --scratch-path ~/Library/Caches/whatsapp-mcp-build
WHATSAPP_MCP_SUPPORT_DIR=/tmp/wa-demo whatsapp-mcp demo    # made-up chats to try the tools on
```

Tests never touch a real account. See [CLAUDE.md](CLAUDE.md) for the layout and the rules.

## Credits

The protocol layer (`Sources/WAProtocol`) is a Swift port that follows
[whatsmeow](https://github.com/tulir/whatsmeow) (MPL-2.0) for the wire format, and the Signal protocol's public
specifications. The MCP side uses the [Swift MCP SDK](https://github.com/modelcontextprotocol/swift-sdk).

## License

MIT, except where a file says otherwise.
