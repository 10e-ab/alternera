---
title: Requests
section: Tenant administration
order: 39
summary: Ask for integration work in your own words, let the assistant draft the request, answer what is missing, and follow it from the ask to what was built.
verified: "0.9.0"
---

A **request** is an ask for integration work ("connect the web shop to the
ERP", "give the partner access to the orders API"). It says what is wanted
and why, which [systems](systems.md) take part and what part each plays,
what happens flow by flow and which data moves, and it follows the work
from the ask to what was built. Instead of facts scattered over mails and
chats, the request holds them in one page that people and agents read the
same way.

[**Work**](app:/work) in the top navigation (**G W**) lists the tenant's
requests, newest first. **Open** shows the ones not yet done or declined,
**Mine** the ones you asked for, **Everything** all of them; the box finds
a request by its words. Requests are part of every installation, the free
one included.

## Starting a request

**New request** asks **What do you need?** Write it in your own words, or
paste the mail or chat where it was asked for, and pick the type of
request. Then:

- **Draft the request** starts a draft that keeps your text and opens it
  with the [assistant](assistant.md) asked to draft it. The question is in
  the assistant's box for you to send. The assistant writes the title, a
  one-sentence description and the answers the text gives, names the
  systems from the registry with the part each plays, and lists the flows
  and the data that moves. What the text does not say it leaves
  unanswered, for you.
- **Start with an empty page** starts a draft with nothing filled in.

Where the assistant is not available to you, Draft the request still
starts the draft and keeps the text on its **Conversation** tab, to write
from.

## A request's page

The title and the sentence under it are edited where they are: click
them. The line under them says the status, who asked and when, the
builder, and the wanted date and priority when the request has them.

What the assistant wrote stays marked **drafted** until a person changes
it, so you can see what you have checked. A banner says the request was
drafted from your text until you dismiss it with **Got it**.

The tabs:

- **The request**: the long answers (why it is needed, what should
  happen, what counts as done) as paragraphs, each edited in place.
- **Systems and data**: the picture, drawn from the systems and flows on
  this tab, never by hand. **Systems in this request** are picked from the
  [systems](systems.md) you already have; the part each plays (**Sends**,
  **Receives**, **Looked up**, **Other**) is a click away and decides where
  it sits in the picture. Each system's card says where it is reached and
  who owns it. **What happens, flow by flow** has one row per thing
  Alternera is to do, and **Data that moves** one row per kind of data,
  with its sensitivity.
- **Technical details**: every other answer, each saved as you change it.
  An answer that is required and still empty says so.
- **Conversation**: the text the request was started from, notes,
  questions and mail about it, and the assistant's suggestions to apply;
  see [Conversation and files](conversation.md).
- **Files**: files, pages and the request's brief.
- **Result and history**: what was built from it, and everything that
  happened to it.
- **What the assistant reads**: the request as an agent gets it, see
  below.

A tab with a required answer still empty has a hollow orange dot; one
with nothing missing a sky dot. The **Still missing** panel on the right
counts the required answers and lists the empty ones, each with a link to
its tab. The **People** panel names the requester, the builder and the
person who [decides](people.md) about each system.

Some answers pick a record instead of taking text: a **System**,
**Environment**, **Pipeline** or **API definition** answer picks one of
the tenant's. A question can be shown only when an earlier answer has a
given value; a question not shown is not required.

**Submit** is offered while the request is a draft or needs information,
and says how many required answers are missing; it can be pressed only
when none are. A refused submit marks the answers to fix and changes
nothing.

## The status of a request

Every request goes through the same statuses:

| Status | Meaning |
|---|---|
| Draft | Being written; not yet asked for. |
| Submitted | Asked for, waiting for a builder to look at it. |
| Needs information | The builder asked a question; the requester answers it, and the answer goes with the request when it is submitted again. |
| Approved | Accepted for building. |
| In progress | Being built. |
| Done | Built. |
| Declined | Not built. A tenant admin can reopen it. |

A tenant admin moves a request from its actions menu (**Mark as …**). The
question of "Needs information" is shown at the top of **Technical
details** until the requester answers it with **Send answer**, which
submits the request again. The answers of a request can be changed only
while it is a draft or needs information, so an answer that changes after
approval always goes through "Needs information" and is in the history.
Once a request is submitted, **The request**, **Systems and data** and
**Technical details** say that the answers are locked. A tenant admin
writes what is missing in the box there and picks **Send it back to fill
in** (or **Send back for more information** in the actions menu, which
opens that box): the request needs information again, the note is the
question, and the answers can be changed until it is submitted again.

A tenant admin picks the **Builder** in the line under the title. The
builder reviews, scopes, approves and hands over a submitted request from
tabs of its own, and approval waits for the yes of whoever decides about
its systems: see [Building a request and tasks](work.md).

## Who may do what

Every member of the tenant, whatever their role, reads every request,
starts requests, and changes and submits their own, including answering
a "Needs information" question. Changing someone else's request, every
other move between statuses, assigning a builder, linking results and
changing the request types need a tenant admin. A tenant admin may delete
a request from its actions menu.

An API key acts with its own role: a key below tenant admin changes only
its holder's own requests, even when the holder is a tenant admin.

## Result and history

**What came of it** lists what was built from the request: pipelines, API
definitions, sites, clients and other requests, each linking to its own
screen, which lists the requests behind it. Deleting a linked object does
not touch the request: it keeps the name the object had and says it was
removed. In the same way, an answer that named a system or pipeline since
deleted keeps its name.

**History** lists everything that happened: when it was started, each move
with its note, answers changed after it was first submitted, assignments,
and links added or removed, each with who did it and when.

## The assistant and requests

**Open in assistant** opens the assistant with the request as its
context. A conversation started on a request's page, or first used there,
keeps a reference to it (one request per conversation: the first), and
what the assistant creates in that conversation (a pipeline, an API
definition, a site, a client) is linked to the request's result, marked
"By the assistant". The assistant drafts requests but cannot submit one,
change its status or assign it.

## What the assistant reads

**What the assistant reads** shows the request as one Markdown brief, the
same text an agent gets from the `get_intake` tool with `format: "brief"`
(see [MCP](mcp.md)) and **Download as Markdown** in the actions menu
saves. It starts with the facts (type, status, requester, builder,
dates), then the short answers as `key: value` lines, then
`## Unanswered`, the questions with no answer yet, which an agent is told
to ask about rather than guess, then the long answers as sections, the
systems with their parts, the flows, the data that moves, the result and
the history. It is built from the request as it is now: change an answer
and the brief changes.

A tenant export can include the tenant's requests as well (see
[import and export](import-export.md)).

## Request types

**Request types** on the Work page (tenant admins) lists the tenant's
types. Three come with the product, each a copy of the tenant's own to
change as it likes:

- **New integration**: the business purpose, what should happen, the
  systems, direction, trigger, frequency and volume, the data and its
  classification, format, authentication, environments, error handling,
  desired date, priority and dependencies.
- **New API consumer**: who will call which API, what for, what should
  happen, how much, and how they authenticate.
- **Change to an existing flow**: which pipeline, what should change and
  why, what should happen, and whether current consumers must change too.

Each has **What should happen**: step by step, one line each, what
happens when it works and when something fails. The builder's
[Hand over](work.md#hand-over) checks the result against each line. A
tenant that already has its copy of a type keeps it as it is; add the
question to it under **Request types** to get the same.

A type's name and the sentence under it are edited in place. Its
questions are rows: the question and a hint under it, the kind of answer,
whether it is required, the section it is listed under and, for a choice,
the choices, one a line. A long-text question is asked on **The request**
tab, the others under **Technical details**. **Add a question**, the
arrows and × add, move and remove rows; **Save as version** saves them
together, and **Discard** drops the changes.

The kinds of answer are short text, long text, number, date, yes/no,
single choice, multiple choice, URL, system, environment, pipeline and API
definition.

Every save that changes the questions makes a new **version** of the type.
New requests use the latest version. A request always keeps the version it
was started on, so changing a type never changes the questions or answers
of an earlier request. A type with no questions cannot be saved.

**Copy** makes a new type from a type's current questions. **Archive**
retires a type: no new requests start from it, and the requests of it stay
as they are. **Use again** brings it back. Types are never deleted.
