// Generated from Skills/*/SKILL.md by Scripts/embed-skills.sh. Do not edit by hand.

extension SkillCatalog {
    static let embedded: [(folder: String, content: String)] = [
        ("whatsapp-catch-up", #"""
---
name: whatsapp-catch-up
description: Catch up on WhatsApp. Use when the user asks what they missed, what's new on WhatsApp, to go through their unread chats, or for a morning message review. Summarizes unread chats by importance and offers to reply or mark them read.
---

# Catch-up

## Steps

1. Call `unread_overview` (muted and archived chats are left out; pass `include_muted: true` only if the user
   asks about everything). It returns each unread chat with its latest unread messages.
2. If a chat has more unread messages than were returned and it looks important, read the rest with
   `get_messages` (`chat`, `after` set to the oldest unread message's time).
3. Sort what you found into three groups:
   - **Needs you**: a direct question, a request, something with a date, a person waiting.
   - **Worth knowing**: news from people the user talks to, decisions made in groups.
   - **Noise**: greetings, forwarded jokes, long group chatter that asks nothing of the user.
4. Present it compactly: one line per chat for the first two groups (who, what they want, when it arrived), and
   one line in total for the noise ("12 more messages in 3 groups, nothing addressed to you").
   Voice notes, photos and documents have no text: say that one arrived, do not guess its content.
5. Offer the next step: draft replies (`send_message`), react with a quick acknowledgement
   (`react_to_message`), or mark chats as read (`mark_read`).

## Rules

- Reading never marks anything as read. Call `mark_read` only when the user asks: the other person then sees
  blue ticks.
- Never send without showing the text first, unless the user dictated it word for word.
- Quote names and times as the tools return them; if `whatsapp_status` says the link is down, tell the user the
  list may be out of date.

<!-- Installed by WhatsApp MCP (https://github.com/mp-consulting/whatsapp-mcp). -->

"""#),
        ("whatsapp-files", #"""
---
name: whatsapp-files
description: Find and save photos, documents, videos and voice notes received on WhatsApp. Use when the user asks where a file someone sent on WhatsApp is, to save or collect attachments from a chat, or to export a conversation to a file.
---

# Files

## Steps

1. Find the messages: `search_messages` with `kind` (`document`, `image`, `video`, `audio`, `voice`, or `media`
   for all of them), plus `chat`, `from`, a period, or words from the caption or file name in `query`.
2. List what you found: file name or type, size, who sent it, when. Ask which ones to save if there are many.
3. Save each one with `save_attachment` (`chat`, `id`, `destination`: a folder such as ~/Downloads, or a full
   file path). The file is downloaded from WhatsApp when it is not on this Mac yet.
4. To keep a whole conversation, use `export_chat` (`chat`, `path`, `format`: txt, md, csv or json; optionally
   `after` and `before`).

## Rules

- WhatsApp deletes media from its servers after a while: an old file that was never downloaded may be gone.
  Report which ones failed instead of retrying in a loop.
- Save only where the user said. Never overwrite a file: pick the folder and let the tool name it.
- To pass a file on to someone else, `send_file` needs the user's go-ahead like any other message.

<!-- Installed by WhatsApp MCP (https://github.com/mp-consulting/whatsapp-mcp). -->

"""#),
        ("whatsapp-follow-up", #"""
---
name: whatsapp-follow-up
description: Find WhatsApp messages the user sent that never got an answer and draft short nudges. Use when the user asks who hasn't replied on WhatsApp, what they are waiting on, or to chase or nudge someone.
---

# Follow-ups

## Steps

1. Call `awaiting_reply` (`days: 14`, `min_days: 2`; adjust if the user names a period). Each result is a
   chat where the user wrote last and nobody answered since.
2. Drop what needs no answer: a thank-you, an "ok", a closing message. If unsure, read the end of the
   conversation with `get_messages`.
3. Present the list: who, what was asked, how many days ago, and whether the message was read (a read message
   with no reply is a different situation from one that was never delivered).
4. Ask which ones to chase. For each, draft one short, friendly line that refers to the original ask, in the
   language of that chat, and send it with `send_message` (`reply_to` the original message's `id`) once the user
   agrees.

## Rules

- One nudge per conversation. If the user already nudged recently, say so instead of drafting another.
- No guilt, no invented deadlines.
- Never send without the user's go-ahead on the exact text.

<!-- Installed by WhatsApp MCP (https://github.com/mp-consulting/whatsapp-mcp). -->

"""#),
        ("whatsapp-group-digest", #"""
---
name: whatsapp-group-digest
description: Summarize a busy WhatsApp group. Use when the user asks what happened in a group, for a recap or digest of a group chat, what was decided, or whether anything in a group concerns them.
---

# Group digest

## Steps

1. Find the group with `list_chats` (`kind: "group"`, `query`). `get_group` gives its members, so first names in
   the messages can be told apart.
2. Read the period asked for with `get_messages` (`chat`, `after`, `limit: 200`); page with `before` if the group
   wrote more than that. Without a period, read the unread messages, or the last two days.
3. Write the digest in this order:
   - **For you**: questions addressed to the user, messages quoting theirs, tasks given to them.
   - **Decisions and dates**: what was agreed, with who said it and when.
   - **Open questions**: asked and not answered.
   - **The rest** in one or two lines, with the number of messages it covers.
4. Offer to answer what is addressed to the user (`send_message` with `reply_to`), or to mark the group as read
   (`mark_read`).

## Rules

- Attribute decisions to people by name. Do not merge two people's positions.
- Polls, photos and voice notes: say they exist; do not guess their content or result.
- A group marked `only_admins_can_write` is an announcement channel: the user may not be able to answer there.

<!-- Installed by WhatsApp MCP (https://github.com/mp-consulting/whatsapp-mcp). -->

"""#),
        ("whatsapp-reply-writer", #"""
---
name: whatsapp-reply-writer
description: Draft WhatsApp replies in the user's own voice. Use when the user asks to reply to, answer or write back to someone on WhatsApp, or to write a WhatsApp message to a person or group. Reads the conversation first and shows the text before sending.
---

# Reply writer

## Steps

1. Find the chat: `list_chats` with `query` (a name, a group subject or a phone number). If several match, ask.
2. Read the conversation with `get_messages` (`chat`, `limit: 40`). Note what the last messages ask, and how the
   user writes to this person: language, length, formality, emoji, whether they use punctuation.
3. Write the reply the way the user writes in this chat. WhatsApp messages are short: one to three sentences,
   no greeting line or signature unless the user's own messages have them. Answer every question asked.
4. Show the text and who it goes to. When the reply answers one message among several, say you will quote it
   (`reply_to` with that message's `id`).
5. Once the user agrees, send with `send_message` (`to`, `text`, optionally `reply_to`). The server may still
   ask the user to confirm in the menu bar app.
6. A typo in a message just sent can be fixed with `edit_message` (within about 15 minutes); a message sent
   to the wrong chat can be removed for everyone with `delete_message`.

## Rules

- Send only what the user approved, to the chat they named. Never send to a group when they meant one person.
- Do not invent facts, dates or promises. If the answer needs something only the user knows, ask.
- A new number that is not in any chat: check it first with `check_numbers`.

<!-- Installed by WhatsApp MCP (https://github.com/mp-consulting/whatsapp-mcp). -->

"""#),
        ("whatsapp-research", #"""
---
name: whatsapp-research
description: Find information in WhatsApp chats and answer questions from it. Use when the user asks what someone said on WhatsApp, to find a message, an address, a date, a price, a link or a file someone sent, or to summarize what was discussed with a person or in a group.
---

# Research

## Steps

1. Turn the question into searches. `search_messages` takes words (`query`), a person (`from`), a chat (`chat`),
   a period (`after`, `before`) and a `kind` (for instance `link`, `document`, `location`). Start narrow; widen if
   nothing comes back. Search matches whole words and word beginnings, without accents: try the other
   languages the user writes in, and synonyms.
2. A hit is one message. Read around it with `get_message` (`context: 5`) or `get_messages` (`around`) before
   concluding: the answer is often in the next message.
3. Answer the question first, then show the evidence: who said it, in which chat, when, quoted briefly.
4. If several messages disagree (a time that changed, a price that was renegotiated), give the latest and say
   that it replaced an earlier one.

## Rules

- Only what the messages say. If the history does not cover the period (see `whatsapp_status` for the range
  stored on this Mac), say so rather than answering "nothing found".
- Photos, voice notes and documents are not searchable by content, only by caption and file name.
- Quote sparingly and exactly; do not paraphrase a quote.

<!-- Installed by WhatsApp MCP (https://github.com/mp-consulting/whatsapp-mcp). -->

"""#),
        ("whatsapp-weekly-report", #"""
---
name: whatsapp-weekly-report
description: Weekly or monthly WhatsApp report. Use when the user asks for a summary, recap or statistics of their WhatsApp activity, who they talk to most, or how their week on WhatsApp went.
---

# Weekly report

## Steps

1. `chat_statistics` for the period (`after`, `before`; default the last 7 days): messages received and sent,
   busiest chats, busiest hours.
2. `needs_response` (`days: 7`): people still waiting for the user.
3. `awaiting_reply` (`days: 7`): people the user is waiting for.
4. Write the report:
   - **In short**: two sentences on volume and on what stands out compared with a normal week.
   - **Open on your side** and **open on theirs**: names, what about, since when.
   - **Where the messages came from**: the top chats, with groups and people apart.
   - **Noise**: groups with many messages and none from the user; suggest muting them in WhatsApp.
5. Offer the follow-ups: answer the people waiting, nudge the silent ones.

## Rules

- Counts come from the tools; never estimate.
- Keep message content out of the report unless it is needed to say what is open.
- This server cannot mute, archive or leave chats: say where to do it in WhatsApp.

<!-- Installed by WhatsApp MCP (https://github.com/mp-consulting/whatsapp-mcp). -->

"""#),
    ]
}
