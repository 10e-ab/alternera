---
title: Conversation and files
section: Tenant administration
order: 40
summary: Keep what was said and handed over about a request, a system or a person on its own page, with where each piece came from.
verified: "0.9.0"
---

A request, a system and a person each have a **Conversation** tab and a
**Files** tab. They keep what was said about it and what was handed over,
so the next person to pick it up reads the history on the page instead of
in someone's mailbox. Every message and file says who it came from and
when.

What is on a request also shows on the systems it names: a mail on a
request to move orders into the ERP is on the ERP's page too, marked
**On:** with the request's title, which opens it. A person's
**Conversation** shows the messages on their own page and what they said
anywhere else.

## Conversation

Each message shows who said it, what kind it is, and when:

- **Where it started**: the text a request was started from, kept as the
  first message when you **Draft the request** on
  [**New request**](app:/requests/new).
- **Note, in Alternera**: written on the page.
- **Question**: a question for the requester, on a request.
- **Mail**: a mail someone pasted in, with who sent it and its subject.
  A sender whose name is in [**People**](app:/people) is linked to that
  person, so the message also shows on their page.
- **In Alternera**, dashed: written by the assistant.

The box under the messages adds one: write the text, pick **Note**,
**Question** (on a request) or **A mail** (which asks for the sender and the
subject), and **Add**. You can delete a message you added; a tenant admin
can delete any.

### Suggestions from the assistant

On a request, **What does this change?** under a message asks the
assistant to read it and say which answers it changes. Each suggestion
shows under the message: **Suggested by the assistant: set "…" to "…"**,
with why. **Apply** sets the answer and keeps the message as where the
answer came from; **Dismiss** leaves the request as it is. Nothing changes
until a person applies it.

An answer taken from a message says so on the request: **From Sam Cole's
mail, 10 Dec**, under the answer, and the message says which answers it
gave. When you later change that answer yourself, the line goes, because
the answer no longer comes from the message.

### Mail forwarded to Alternera

When the installation receives mail, a request's and a system's
**Conversation** tab show the address mail about it can be forwarded to,
with a button that copies it. A mail sent or forwarded there lands in the
conversation as a **Mail**, with its sender, subject and the time it was
sent, and its attachments go to **Files**, each saying which mail it came
with.

- The sender is matched to a person in [People](people.md) by mail
  address.
- When you forward a mail you received, it shows as the original
  sender's, **forwarded by** you.
- Every address on the mail that nobody in People has shows on the People
  page under [Seen in mail](people.md#seen-in-mail), to add or ignore.

Whoever runs the installation sets the domain the addresses are under and
connects the mail server ([Receiving mail](installing.md#receiving-mail)).
A mail whose recipients name no system or request here is refused.

## Files

**Files** lists the documents of the request, system or person: the name
with its kind, **Where it came from**, when it was added, and where else it
shows.

- **Add a file**, or drop files on the box under the list, uploads them as
  they are, up to 10 MB each and five at a time. The name opens a download.
- **Write a page** adds a page and opens it: a decision, a note for whoever
  comes next, an example. Its name and its text are edited in place and
  saved as you leave them. A page the assistant wrote is marked **Drafted by
  the assistant** until someone changes it.
- **Add the brief**, on a request, adds the request's brief as a document.
  It is drawn from the request each time it is opened, so it follows the
  request as its answers change.

The file's author or a tenant admin can delete it, from the list or from
its page.

## The assistant and the conversation

The assistant reads and writes the same messages and files through its
tools (see [MCP](mcp.md)): `list_messages`, `add_message`,
`suggest_answers`, `list_files`, `read_file` and `write_page`. What it writes
is marked as the assistant's, and its suggestions wait for a person to
apply them.

## Moving them between installations

An export of a tenant includes its messages and files with the requests,
systems and people they are on; see [Import and export](import-export.md).
