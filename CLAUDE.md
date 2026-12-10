# WhatsApp MCP

An MCP server for WhatsApp in Swift, plus a menu bar app. A daemon is linked to the user's account as a linked
device (the multi-device protocol, as WhatsApp Web) and keeps a local copy of the chats; reads come from that copy,
sends go through the daemon. Unofficial: WhatsApp can restrict accounts that use third-party clients.

## Layout

| Target | What it is |
|---|---|
| `WAProtocol` | The protocol (macOS only: CryptoKit, CommonCrypto, zlib): binary XML nodes and the token dictionary, Noise XX handshake, pairing, Signal sessions and sender keys, protobuf reader/writer, `Client` (connect, messages, receipts, send, media, history sync, users and groups). Persists through the `WAStore` protocol |
| `WhatsAppStore` | Portable read side: `ChatStore` (SQLite, FTS5; schema in `ChatStore.swift`, queries in `ChatStore+Read.swift`), `StorePaths`, `DaemonClient` (the IPC client), `KeychainSecret` |
| `WhatsAppLink` | The daemon (macOS only): `SessionStore` (`WAStore` on SQLite), `Ingest` (protocol events → chat rows), `LinkDaemon` (state and IPC methods), `IPCServer`, `QRCode` |
| `WhatsAppMCPKit` | MCP tools (`Tools+Read.swift`, `Tools+Send.swift`), `WhatsAppToolbox` (chat resolution, send policy, `Messenger`), settings, approvals, activity log, path guard, skills, client installer, updates; `Remote/`: the HTTP server for claude.ai; docs/remote.md |
| `whatsapp-mcp` | The server and CLI (`serve`, `daemon`, `link`, `unlink`, `status`, `accounts`, `ipc`, `remote`, `doctor`, `call`, `install`, `skills`, `demo`) |
| `WhatsAppMCPBar` | The menu bar app (SwiftUI): link status and QR code, approvals, Claude setup, skills, settings, updater; `RemoteHost` runs `whatsapp-mcp remote` while remote access is on |
| `WhatsAppFixtures` | `DemoData`: a made-up account for tests, screenshots and the Linux image |
| `Skills/` | The Claude skills, one `SKILL.md` each; embedded into the binary |

## Commands

```sh
swift build --scratch-path ~/Library/Caches/whatsapp-mcp-build
swift test  --scratch-path ~/Library/Caches/whatsapp-mcp-build

Scripts/build-app.sh             # signed "WhatsApp MCP.app" in ~/Library/Caches/WhatsAppMCP/dist (ARCHS=arm64 is faster)
Scripts/build-app.sh --install   # also copies it to ~/Applications and relaunches it
Scripts/embed-skills.sh          # after editing Skills/*/SKILL.md (a test fails if you forget)
swift Scripts/make-icon.swift Resources

WHATSAPP_MCP_SUPPORT_DIR=<empty dir> whatsapp-mcp demo    # demo chats; then `call <tool>` against them
"WhatsApp MCP.app/Contents/MacOS/WhatsApp MCP" --snapshot <dir>   # the panel, settings tabs and approvals as PNG
# README pictures (docs/images): `demo` into an empty dir, then --snapshot <dir> --demo with that WHATSAPP_MCP_SUPPORT_DIR
```

## Runtime

- Data folder: `~/Library/Application Support/whatsapp-mcp` (`WHATSAPP_MCP_SUPPORT_DIR` overrides it): `chats.sqlite`
  (WAL), `session.sqlite` (identity, Signal sessions, sender keys), `media/`, `daemon.sock`, `daemon.lock`,
  `daemon.log`, `settings.json`, approvals and activity. Files are 0600.
- **Several numbers**: `Accounts` (`accounts.json`) lists them. The first (`default`) lives in the data folder itself,
  the others in `accounts/<id>/`, each with its own chats, keys, media, socket, log and daemon (`daemon --account <id>`,
  which sets `WHATSAPP_MCP_ACCOUNT`; `StorePaths` follows it). Settings, approvals and the activity log are shared.
  Every tool takes `account` (label, id or number): `WhatsAppToolbox.call` resolves it into the task-local
  `callAccount`, which `store` and `daemon()` read. Reads default to the first account; sends and changes refuse to
  guess when several exist.
- One daemon per account folder (`flock` on `daemon.lock`). It serves one JSON request per connection on `daemon.sock`:
  `{"method","params"}` → `{"ok":true,"result":{}}` or `{"ok":false,"error":""}`. Methods: `status`, `link`, `unlink`,
  `reconnect`, `send_text`, `send_file`, `send_location`, `react`, `edit`, `revoke`, `mark_read`, `download`,
  `check_numbers`, `refresh_groups`, `create_group`, `group_members`, `rename_group`, `leave_group`, `group_invite`,
  `group_from_link`, `join_group`, `group_settings`, `community_groups`, `chat_state`, `delete_chat`, `clear_chat`,
  `message_state`, `send_poll`, `send_contact`, `media_text`, `profile`, `channels`, `channel_messages`, `stop` (the daemon outlives the app; `build-app.sh --install` stops the old one).
- States: `unlinked` (idle, no connection), `pairing` (QR codes rotate: 60 s, then 20 s each, then the client stops),
  `connecting`, `connected`, `refused` (logged out from the phone, or banned).
- MCP servers open `chats.sqlite` read-only and start the daemon when it is not running (`DaemonClient.ensureRunning`;
  `WHATSAPP_MCP_NO_DAEMON` turns that off).

## Rules

- The server also builds on Linux with demo data: the `Dockerfile` is what Glama runs to read the tools. `WAProtocol`,
  `WhatsAppLink` and the menu bar app are macOS only; fence Apple-only code in the other targets with
  `#if os(macOS)` / `canImport`. CI's `linux` job builds the image and lists the tools.
- **Never touch a real account in tests.** Tests run on `WhatsAppFixtures` and in-memory stores; live checks are
  opt-in (`WHATSAPP_MCP_LIVE=1`). Logs (`daemon.log`) and benchmarks print counts and states, never message content,
  names or numbers.
- **Reads never talk to WhatsApp.** Only the daemon holds a connection (`check_numbers` asks WhatsApp, so it is a change tool). Reading a chat must not send a read receipt:
  only `mark_read` does.
- **Nothing is sent without the send policy** (`WhatsAppToolbox.authorizeSend`): confirm (default), allow, never.
- Do not add bulk or scheduled sending, contact scraping, or anything that makes the account look automated.
- Tool output is compact JSON (`JSON.obj`, keys in a deliberate order, false/empty fields omitted).
- The server must start before a phone is linked: the store opens lazily and errors say what to do.
- Skills may only mention tools and parameters that exist (`SkillTests.skillsOnlyReferenceRealTools`).
- **Conventional Commits.** Commit subjects and pull request titles are `type(scope): summary` in the imperative,
  lower case, no full stop, at most 72 characters. Types: `feat`, `fix`, `docs`, `refactor`, `perf`, `test`, `build`,
  `ci`, `chore`. The scope is optional and names the area (`protocol`, `store`, `daemon`, `tools`, `app`, `skills`,
  `remote`, `release`). A breaking change gets `!` after the type or scope and a `BREAKING CHANGE:` footer.
- **No Claude attribution in git.** Commit messages and pull request descriptions carry no `Co-Authored-By: Claude`
  trailer and no "Generated with Claude Code" line.
- The token dictionary (`Binary/Token.swift`) is WhatsApp's own and must stay byte-exact; one entry looks like a
  Google API key (secret scanning flags it: false positive).
- **Keychain secrets** (`KeychainSecret`: approval signing key) live in the data protection Keychain under the access
  group `4HWBUF2R8D.com.mpconsulting.WhatsAppMCP` when `Resources/WhatsAppMCP.provisionprofile` exists (not made yet:
  it needs an App ID and a Developer ID profile); without it the login Keychain is used.

## Protocol facts this code depends on

- Wire format and flows follow whatsmeow (MPL-2.0); when WhatsApp changes something, compare with its current source.
- The client version sent at login (`DeviceIdentity.version` in `Client/Device.swift`) goes stale: WhatsApp refuses old ones (405).
- Users have two addresses, phone (`@s.whatsapp.net`) and LID (`@lid`). Sessions are keyed by LID when a mapping is
  known (`signalAddress`); `ChatStore.Writer.mergeAddress` folds a LID chat into its phone chat.
- A message to a person is encrypted once per device of the recipient and of our own account (the copy for our
  devices is a `deviceSentMessage`); to a group, once with the sender key, which is first distributed to each
  device (`senderKeyRecipients`).
- Undecryptable messages get a retry receipt (up to 5); peers that ask us to resend get the message from `recentSent`.
- Media is AES-CBC + HMAC with keys derived (HKDF) from a per-file media key; the servers drop files after a while.
- App state sync (`Client/AppState.swift`) reads three collections: `critical_unblock_low` (the phone's address
  book), `regular_low` (pin, archive, read marks) and `regular_high` (mute). A snapshot the first time, then patches,
  at each login and on a `server_sync` notification. Each mutation's value and index MACs are checked, and so is the
  collection hash (LTHash, snapshot and patch MACs; state in `app_state` and `app_state_macs`): a patch that does not
  fit makes the collection be read again from its snapshot. Missing keys are asked of the phone (a peer message),
  once a day each; after a day without them, what is readable is stored.
- Writing app state (`setChatState`, `AppStatePatch.encode`; tools in `Tools+Chats.swift`): mute (`regular_high`),
  pin and archive (`regular_low`), delete a chat (`regular_high`, index `deleteChat`). One patch on top of the
  stored version, signed with the phone's newest key (`latestAppStateKeyID`; this device makes no keys), then the
  collection is read again, which is how the new state is filed. A 409 (another device wrote first) is retried once.
  A group's chat is only deleted after leaving it. `delete_chat` goes through the send policy; `update_chat` does not.
- Group management (`Client/Groups.swift`, `Tools+Groups.swift`): create, add and remove members, make and
  unmake admins, rename, leave, each through the send policy, at most 10 people per call. The invitation link is read
  without an OK (it asks WhatsApp, so it is a change tool) and replaced only with one. When someone leaves or is
  removed (by anyone), the group's sender key is dropped, so the next message goes out under a new one.
- Also written to app state: mark unread (`markChatAsRead`, `regular_low`), clear a chat (`clearChat`), star (`star`)
  and delete a message for me (`deleteMessageForMe`), all three in `regular_high`.
- Polls (`Tools+Polls.swift`): the poll's secret is kept (`polls`); a vote is decrypted with a key derived from it,
  the poll id and both addresses (`PollVote`), trying number and hidden id for each side. No tool casts a vote.
- Disappearing messages: the chat's timer (`chat_settings`) is put on what the daemon sends
  (`MessageBuilder.disappearing`); `message_flags.expires_at` is purged at most once a minute. View-once media keeps
  no media reference. Status updates use the same expiry (24 h), live in chat `status@broadcast`, and are left out
  of the chat list and of searches across chats.
- Side tables (`chat_settings`, `message_flags`, `media_texts`, `group_links`, `calls`, `polls`) are read with `try?`:
  a read-only store the daemon has not migrated yet still reads.
- `extract_text` (`WhatsAppLink/MediaText.swift`): `SpeechTranscriber` (macOS 26) for audio, Vision for pictures,
  PDFKit then Vision for PDFs, all on the Mac. The result goes into `media_texts` and is appended to the message's
  text, which is what makes it searchable.
- Tools that ask WhatsApp without changing anything are change tools with no approval: `check_numbers`,
  `get_profile`, `group_invite_link`, `join_group` with `preview`, `list_community_groups`, `list_channels`,
  `read_channel` (GraphQL query `w:mex` for the list, `newsletter` IQ for the posts; nothing is stored).
- Calls: only the `<offer>` of an incoming `<call>` is recorded (`calls`); whether it was answered is not known.
- Not implemented: casting a poll vote, votes from history sync, issuing privacy tokens, a group's picture, creating
  or linking community groups, answering or placing calls, posting a status, following or posting in channels.
- A poll's stanza carries `<meta polltype="creation">` (`vote` for a vote): without it the server closes the connection.
- **Also checked live** (2026-12-10): poll and contact card to a person, mark unread, star, delete for me, clear a
  chat, group description and the four admin-only settings, the link preview, joining by link, transcription, text
  in a photo, about text and picture. **Not yet**: sticker, GIF, an invitation to one person, a disappearing chat,
  a poll's votes, communities, channels (the list came back empty), calls, status updates.
- A reaction, an edit, a deletion or a poll vote needs `decrypt-fail="hide"` on every `<enc>` of its stanza (the key
  distribution parts too): without it WhatsApp acknowledges the message and delivers it to nobody.
- **Checked on live accounts** (two numbers of the same person, 2026-12-09): pairing, history sync, app state sync,
  text, image, document, voice note and location to a person, download, reactions, edit and delete, group create,
  group messages and reactions both ways, renaming, adding to an existing group, removing a member (and the new
  sender key after it), making and unmaking an admin, the invitation link, leaving. **Not yet**: replacing the
  invitation link, a missing app state key, a contact renamed on the phone while connected.

## Releases

Publishing a GitHub release `vX.Y.Z` runs `.github/workflows/release.yml`: tests, builds (universal), signs with the
Developer ID certificate, makes and notarizes `WhatsAppMCP-X.Y.Z.dmg` and `WhatsAppMCP-X.Y.Z.mcpb`, attaches both, and
publishes `server.json` to the MCP registry. Bump `WhatsAppMCPVersion.current` and `CHANGELOG.md` first. Secrets:
`DEVELOPER_ID_CERTIFICATE`, `DEVELOPER_ID_CERTIFICATE_PASSWORD`, `APPLE_API_KEY`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER`
(none are set on this repository yet).
