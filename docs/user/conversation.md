---
title: Conversation and documents
section: Tenant administration
order: 40
summary: Keep what was said and handed over about a request, a system or a person on its own page, with where each piece came from.
verified: "0.9.0"
---

A request, a system and a person each have a **Conversation** tab and a
**Documents** tab. They keep what was said about it and what was handed over,
so the next person to pick it up reads the history on the page instead of
in someone's mailbox. Every message and file says who it came from and
when.

What is on a request also shows on the systems it names: a mail on a
request to move orders into the ERP is on the ERP's page too, marked
**On:** with the request's title, which opens it. A person's
**Conversation** is split in two: **Said by** them, everything they said
on any request, system or page, and **About** them, the notes and mail on
their own page. It opens on **Said by**, or on **About** when they have
said nothing yet.

## Conversation

Each message shows who said it, what kind it is, and when:

- **Where it started**: the text a request was started from, kept as the
  first message when you **Draft the request** on
  [**New request**](app:/requests/new).
- **Note, in Alternera**: written on the page.
- **Question**: a question for the requester, on a request.
- **Doesn't work**: what the requester of a built request [sent it back
  with](work.md#confirming-what-was-built).
- **On a call**, **In a meeting**, **In a chat**, **Mail**: what someone
  else said, written down by a member, or a mail. Who said it is linked to
  their person in [**People**](app:/people), so the message also shows on
  their page.
- **In Alternera**, dashed: written by the assistant.

The box under the messages adds one: write the text, pick **Note**,
**Question** (on a request) or **Someone said**, and **Add** (or press
**⌘↩**, Ctrl+Enter). While a request waits for you to confirm it there is also
**Doesn't work**, which sends it back to Build. The text is Markdown, written with the same bar of
marks as the long texts (see [Writing in
Markdown](requests.md#writing-in-markdown)), and shown as it reads, as is the text a request was started from. A mail
came from outside and is shown as it was written. You can
delete a message you added; a tenant admin can delete any.

### Writing down what someone said

Not everyone you work with logs in. **Someone said** keeps what they told
you in their name:

- **Who**: pick a person from People, or type a name. The name is matched
  to People whatever its capitals. A name that is not there yet is added
  to People when a tenant admin presses **Add**; for anyone else it is
  kept as typed. On a person's own page it starts as them.
- **How**: **On a call**, **In a meeting**, **In a chat** or **By mail**.
  A mail also takes its subject.
- **When**: the day and time it was said, not when you write it down, in
  your own time zone from [your account](your-account.md). Every message
  shows its time in your zone.
- **Mail … a copy**: sends them what you wrote, so they can correct it.
  It shows when they have a mail address in People and mail is on, and is
  ticked to start with. They answer the mail if it is wrong: with mail
  forwarded to Alternera, the answer lands in the same conversation in
  their name; without, it goes to you. A mail is never copied, since it
  is their own word already. A tenant admin or developer can send a
  copy; a log viewer can write down what was said but not mail it. The
  mail names you. One member mails at most 20 copies an hour, and one
  person is mailed at most 5 an hour from everyone together, across all
  tenants, so copies from another tenant can use up their hour. A copy kept for
  their morning summary counts too, and deleting the message gives none
  back. When two people in People have the
  same name, written differently, the name is kept as typed, linked to
  neither, and no copy goes.

The message shows their name. Under it, **Recorded by** says who wrote it
down and when, and whether they were mailed a copy. A copy that cannot be
mailed leaves the message added and says why just above the box you
wrote it in.

### What a message changes

On a request, **What does this change?** under a message asks the
assistant to read it and change the answers it changes; it says what it
changed, and each change is on the request's
[Changes](requests.md#when-a-request-changes) tab, marked as the
assistant's.

Another MCP client can suggest the changes instead (`suggest_answers`).
Each suggestion shows under the message as a **Suggested change**: the
answer, its old value struck and the new one, why, and whether it needs
the decider's yes again. **Apply** makes the change with the message as
its source (**Apply on <day>** when the message says the change starts
on a later day: a coming change). **Dismiss** leaves the request as it
is. Nothing changes until a person applies it.

An answer taken from a message says so on the request: **From Sam Cole's
mail, 10 Dec**, under the answer, and the message says which answers it
gave. When you later change that answer yourself, the line goes, because
the answer no longer comes from the message.

### Mail forwarded to Alternera

When the installation receives mail, a request's and a system's
**Conversation** tab show the address mail about it can be forwarded to,
with a button that copies it. A mail sent or forwarded there lands in the
conversation as a **Mail**, with its sender, subject and the time it was
sent, and its attachments go to **Documents**, each saying which mail it came
with.

- The sender is matched to a person in [People](people.md) by mail
  address. Anyone can put any name on a mail, so a person in People and a
  member show under the name they have here, and anyone else with their
  address after the name.
- When you forward a mail you received, it shows as the original
  sender's, **forwarded by** you.
- Every address on the mail that nobody in People has shows on the People
  page under [Seen in mail](people.md#seen-in-mail), to add or ignore.

Whoever runs the installation sets the domain the addresses are under and
connects the mail server ([Receiving mail](installing.md#receiving-mail)).
A mail is refused when it was not sent to a system's or a request's
address here, when its sender cannot be verified (DMARC), and when it is an
automatic reply such as an out-of-office message. Another automatic mail,
such as a notice from a `noreply@` address, is added but mailed on to
nobody. One address can send 60 mails an hour to a tenant, and one
conversation takes 200 an hour from addresses that are neither a member's
nor in People; a mail past that is held by the mail server and tried again. A mail that only names an
address here in its **To** or **Cc** line, without being sent to it, is not
added there.

## Documents

**Documents** lists the files and pages of the request, system or person:
the name with its kind, **Where it came from**, when it was added, and where
else it shows.

- **Add a file**, or drop files on the box under the list, uploads them as
  they are, up to 10 MB each and five at a time; one request, system or
  person takes 200 files, and the tenant has a
  [storage limit](storage-and-retention.md#storage-limits). The name opens a download.
- **Write a page** adds a page and opens it: a decision, a note for whoever
  comes next, an example. Its name and its text are edited in place and
  saved as you leave them; the text is Markdown (see [Writing in
  Markdown](requests.md#writing-in-markdown)). A page the assistant wrote is marked **Drafted by
  the assistant** until someone changes it.
- **Add the brief**, on a request, adds the request's brief as a document.
  It is drawn from the request each time it is opened, so it follows the
  request as its answers change.

The file's author or a tenant admin can delete it, from the list or from
its page.

## The assistant and the conversation

The assistant reads and writes the same messages and documents through
its tools (see [MCP](mcp.md)): `list_messages`, `add_message`,
`list_documents`, `read_document` and `write_page`, and changes a request
with `update_request`. What it writes is marked as the assistant's. Another MCP client writes down what someone said with
`add_message` (`kind` call, meeting, chat or mail, `author` as a name, a
person's id or their address, `said_at`, and `copy` to mail them a copy),
and reads a person's two lists with `list_messages`' `which` (`said` or
`about`). As in the composer, a name nobody in People has is added to
People when the key belongs to a tenant admin, so check the spelling.
An id that matches no one in People is refused, not kept as a name.

## Moving them between installations

An export of a tenant includes its messages and files with the requests,
systems and people they are on; see [Import and export](import-export.md).
