# Changelog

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
