---
name: whatsapp-voice-notes
description: List the voice notes received on WhatsApp and save them. Use when the user asks which voice messages they have, who sent them voice notes, to find a voice note from someone, or to save voice notes to a folder to listen to or transcribe elsewhere.
---

# Voice notes

## Steps

1. Find them: `search_messages` with `kind`: `voice`, narrowed by `chat`, `from` or a period (`after`,
   `before`). Use `in`: `direct` to leave groups out.
2. List them by sender, newest first: who, when, which chat, and the length when it is known. Say how many
   there are in all.
3. Give each one its context with `get_message` (`context`: 2): the text before or after a voice note often
   says what it is about, or shows that it was already answered.
4. To keep them: `save_attachment` (`chat`, `id`, `destination`: a folder such as ~/Downloads). The file is
   fetched from WhatsApp when it is not on this Mac yet.

## Rules

- This skill cannot listen to or transcribe a voice note. Say so plainly, and never describe what one says.
- WhatsApp removes media from its servers after a while: an old voice note that was never downloaded may be
  gone. Report which ones failed instead of retrying.
- Save only where the user said, and only the ones they picked when there are many.

<!-- Installed by WhatsApp MCP (https://github.com/mp-consulting/whatsapp-mcp). -->
