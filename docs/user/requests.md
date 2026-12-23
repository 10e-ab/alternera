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
requests on its **Requests** tab, beside **Tasks** (see
[Building a request and tasks](work.md)). The filter above the list
narrows it: **Search** finds a request by the words of its title and
answers, **Whose** keeps **Mine**, **Everyone's** or what is **Waiting
for me**, and **State**, **Type**, **System** and **Wanted by** (overdue,
in the next 7 or 30 days, or no date) pick the rest. The filter stays in
the page's address, so a filtered list can be bookmarked or shared.
**New request** sits with the filter's buttons. Requests are part of
every installation, the free one included.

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

What the assistant wrote is not marked as its own: the text is the
request's, whoever wrote it.

The page's sections are listed down the left side, in groups (on a
phone, a list above the page). A request opens on **Systems and data**,
whoever you are and whatever its state. **The request** holds what was asked:

- **What is asked**: the answers whose section is **The request**, such
  as why it is needed and what should happen.
- **Systems and data**: the picture, drawn from the systems and flows on
  this tab, never by hand. **Systems in this request** are picked from the
  [systems](systems.md) you already have; the part each plays (**Sends**,
  **Receives**, **Sends and receives**, **Looked up**, **In between**,
  **Takes part**) is set in the system's form and decides where it sits
  in the picture: senders on the left, the rest on the right, and a system that
  sends and receives on both sides (marked Sends on the left and
  Receives on the right), and the systems in between (a message queue the data
  waits in on its way, say) in a column of their own beside Alternera:
  left of it for what comes in through them, right of it for what goes
  out through them. Each system's card
  says where it is reached and who owns it. **What happens, flow by flow**
  has one row per thing Alternera is to do, and **Data that moves** one
  row per kind of data, with its sensitivity. The answers whose section
  is **Systems and data** follow them. **Add a system**, **Add a flow**
  and **Add a row** each open a form with a line under every field on
  what to put there; it closes on ×, **Cancel** or Escape, and once what
  it adds is saved. A system that is not on [**Systems**](app:/systems)
  yet is added there first. The same forms change what is there: the
  pencil on a system's card, a flow's row or a data row opens the form
  with what is there in it, saved in its place with **Save**, and the ×
  beside it removes it.

  Each flow's row reads its path (where it starts, what it comes in
  through, Alternera, what it goes out through and where it ends) and the
  pipeline that runs it. A click on its name opens its details under the
  row: each part of the path with the systems it names, linked to their
  pages, and the pipeline, linked to it. In the flow's form the path's parts are picked
  from the request's systems, and the pipeline is found by typing part of
  its name. Left at **Every sender** and **Every
  system it reaches**, the flow joins all of them in the picture; picked,
  it is drawn only to those. **Alternera itself** at either end is a flow that
  starts or ends in Alternera, such as a report a scheduled pipeline
  sends. **No known caller** is for an operation the API offers that no
  system is known to call: its path starts "No known caller", and the
  picture draws no line into it. A flow that passes a system in between is drawn through that
  system's box on its side of Alternera, on the way in, on the way out or
  both; the others go straight, above or below the box. **Pipeline** links the flow to the pipeline that runs it: until
  then it is **New** and drawn as a still, dashed line, after it **Built**
  and drawn as a line that moves slowly the way the call goes (solid and
  still if your system is set to reduce motion), and the picture's key
  says which of the two it shows. A
  flow that names a system taken out of the request, or one that plays
  another part (a system in between as where it starts or ends, or one
  not in between as what it passes), says **Not drawn** with the
  reason under its path, and that line is left out of the picture until
  it is put right.

  A click on a box or a flow in the picture selects it, as on the
  map on [**Systems**](app:/systems): what it connects to stays lit
  and the rest is dimmed, and a panel at the top of the right-hand column says what it is.
  For a system that is its part and the request's flows it takes part
  in, under **Sends**, **Receives** and **Passes through it**, with
  **Open** to go to the system; for a flow, when it starts, its
  path and its pipeline. Click it again, press Escape or close the panel
  to let go. The picture on **Scope** works the same way.
  The picture opens fitted, all of it in view. Zoom with **+** and **−**
  in its corner, by holding Ctrl (Cmd on a Mac) and turning the wheel or
  pinching on a trackpad, or with **+** and **−** while the picture is
  focused, from 20% to 250% of its own size. The percentage between the
  buttons goes to its own size (100%, or **0**), **Fit** shows all of it
  again (or **F**), and a zoomed picture is moved by dragging it.
  **Fullscreen** shows the picture alone, as on a pipeline's flow; Esc
  leaves.
- **Technical details**: the answers whose section is **Technical
  details**.

On each of the three, a long answer is a text edited in place, written in
Markdown (see [Writing in Markdown](#writing-in-markdown)), and any other
answer a row saved as you change it. An answer that is
required and still empty says so, and the dot beside the tab's name turns
orange.

**Context** holds what was said and handed over, and what the assistant
reads:

- **Conversation**: the text the request was started from, notes,
  questions and mail about it, and the assistant's suggestions to apply;
  see [Conversation and documents](conversation.md).
- **Documents**: files, pages and the request's brief.
- **What the assistant reads**: the request as an agent gets it, see
  below.

**History** holds what happened to it:

- **Changes**: every saved version and every coming change, once the
  request is submitted; see [When a request changes](#when-a-request-changes).
- **Result and history**: what was built from it, against which version,
  and everything that happened to it.

A tab with a required answer still empty has a hollow orange dot; one
with nothing missing a sky dot. The **Still missing** panel on the right
counts the required answers and lists the empty ones, each with a link to
its tab. The **People** panel names the requester, the builder and the
person who [decides](people.md) about each system.

Some answers pick a record instead of taking text: a **System**,
**Environment**, **Pipeline** or **API definition** answer picks one of
the tenant's. A question can be shown only when an earlier answer has a
given value; a question not shown is not required.

**Submit** is offered while the request is a draft, and says how many
required answers are missing; it can be pressed only when none are. A
refused submit marks the answers to fix and changes nothing.

## Writing in Markdown

The long texts of the work module (a request's long answers and its
decisions, the three texts on a [system's](systems.md#a-systems-page) and
a [person's](people.md#a-persons-page) page, a **Solved before** entry,
a page under **Documents**, a task's **More about it**) are written in
Markdown and shown as they read: paragraphs, headings, lists, code, quotes,
tables and links. Click the
text to write in it (a click on a link in it follows the link); an empty
one shows a dashed box with **Write it**. The text is saved when you click
away from it, and the page shows **Saved**; **Esc** puts back what was
there.

While you write, the marks stay in the text but dimmed, and headings,
bold and code already look like themselves. The bar above the text puts
the marks in for you:

| To get | Type | Or press |
|---|---|---|
| **bold** | `**bold**` | ⌘B (Ctrl+B) |
| *italic* | `*italic*` | ⌘I (Ctrl+I) |
| a heading | `## Heading` on a line of its own | |
| a bulleted list | `- ` at the start of each line | |
| a numbered list | `1. ` at the start of each line | |
| a quote | `> ` at the start of the line | |
| a link | `[text](https://example.com)` | ⌘K (Ctrl+K) |
| `code` | `` `code` `` | ⌘E (Ctrl+E) |
| a code block | a line of three backticks before and after it | |
| a diagram | a code block that starts with `` ```mermaid `` and then `flowchart`, `graph`, `sequenceDiagram` or `stateDiagram` | |
| a table | rows of cells between `\|`, the second row `\|---\|---\|` | |

**Enter** on a list line starts the next item, and **Tab** and
**Shift+Tab** move an item in and out. The link button and ⌘K open a small
box for the text and the address: a web address (`https://…`, opened in a
new tab) or a page in Alternera (`/systems/…`). Other addresses are shown
as the text that was written. Pictures are shown as their Markdown, and
HTML in the text as the text it is. A Mermaid diagram is drawn in the
page's light or dark theme, as in this guide; another kind of Mermaid
diagram, or one that cannot be drawn, shows as its code. Pasted text goes in as plain text.

What is stored is the text as written, so the brief, the Markdown
download, the versions and the changes of a request show the same
Markdown.

The text you start a request from on [**New request**](app:/requests/new),
notes, questions and what someone said in a
[conversation](conversation.md), comments and replies on a task, and a
new task's **More about it** are Markdown too. Their box is always open,
with the same bar; **⌘↩** (Ctrl+Enter) adds what you wrote, and the box
empties for the next one.

## The status of a request

Every request goes through the same statuses:

| Status | Meaning |
|---|---|
| Draft | Being written; not yet asked for. |
| Submitted | Asked for, waiting for a builder to look at it. |
| Approved | Accepted for building. |
| In progress | Being built. |
| Built | Built, as of a version: "Built · version 3". When a later version is saved, the request says **Not built yet** beside it and the builder has a task to bring what was built up to it. |
| Declined | Not built. A tenant admin can reopen it. |

A tenant admin moves a request from its actions menu (**Mark as …**). A
request is never locked: its answers stay editable for whoever may change
it, whatever its status, and every change after the first submit is a
new version (below). A question for the requester is a **Question** on
its [conversation](conversation.md); it waits on them until they write
on the request again.

A tenant admin picks the **Builder** in the line under the title. The
builder reviews, scopes, approves and hands over a submitted request from
tabs of its own, and approval waits for the yes of whoever decides about
its systems: see [Building a request and tasks](work.md).

## Who may do what

Every member of the tenant, whatever their role, reads every request,
starts requests, and changes and submits their own. Changing someone else's request, every
other move between statuses, assigning a builder, linking results and
changing the request types need a tenant admin. A tenant admin may delete
a request from its actions menu.

An API key acts with its own role: a key below tenant admin changes only
its holder's own requests, even when the holder is a tenant admin.

## When a request changes

A request is a living page: the ask changes as people learn more. From
its first submit on, it has **versions**. Submitting makes version 1;
each change saved after it makes the next, with who saved it, when, why,
where it came from (a person on the page, a message, the assistant) and
each answer before and after. The line under the title says **Now on
version N**.

**The draft change.** After the first submit, an edit does not change
the request at once: it goes into the request's one **draft change**,
which every editor of the request (its requester, its builder, a tenant
admin) joins. Only they see it; the deciders, the builder's reader view,
the assistant, releases and guests read the saved version. A changed
answer shows its old value struck through under a pencil mark, with who
changed it and when, and **Undo** puts one answer back. A pencil beside
a section in the page's menu says it holds a changed answer. The draft
is the first row of the **Versions** card on the right, **Draft**, above
**Now**: the version it would become and what is in it, with

- **Save…**: asks **Why did it change?** (required), and **Save as
  version N+1** saves the version. Tick **Starts on** and pick a day to
  save it as a **coming change** instead (below). It also says whose yes
  the change needs again, if any.
- **Throw away**: drops the whole draft change.

On a narrow screen, where that card sits below the page, a line at the
top says there is a draft change and leads to it.

Another editor who opens the page while a draft change is open sees a
quiet line saying who is changing it, and **Look at the draft** to join
in. A draft change left untouched for two weeks waits on whoever started
it, in **Work** (as "Waiting for you") and on their [People](people.md)
row, until it is saved or thrown away.

**A change that needs a new yes.** The request type marks which questions
**change the decision** (by default the systems and the data that moves).
A saved version that changes one of them needs the decider's yes again:
the request says **Waits for <name>'s yes**, the bar says so before
saving, the decider is mailed, and their earlier yes is kept but no
longer counts. A change to anything else keeps the yes. A
[release](pipelines.md) of a pipeline built against a version still
waiting for its yes is refused until the yes comes.

**Coming changes.** A change with a day ahead is saved as coming: it is
shown under the answer with a hollow dot and on the **Changes** tab with
a dashed border, it gets a builder task two weeks before its day, and on
the day it becomes the next version by itself. **Change the date** moves
it, and **Withdraw it** drops it.

**The Changes tab** lists the versions newest first, each a card with its
number, why, who and when, each changed answer before and after (a list
row added or struck), its source, and pills saying which version is
**Now**, which is **Built**, which is **Not built yet** and who said yes
to it. **All**, **Since it was built** and **Since <decider>'s yes** pick
the cards; **Compare** shows what changed between any two versions. The
**Versions** card on the right says the same in a few lines, with **See
every change**.

**Changes from messages.** When a mail or note on the conversation says
an answer changed, the assistant can suggest the change on that message
(see [Conversation and documents](conversation.md)). The card shows the
answer, the old value struck and the new one, and whether it needs the
decider's yes again. **Make it version N+1** saves it with the message
as its source (or **Save as coming** when the message gives a day);
**Change it first** puts it into the draft change to adjust before
saving; **Dismiss** drops it.

## Result and history

**What came of it** lists what was built from the request: pipelines, API
definitions, sites, clients and other requests, each linking to its own
screen, which lists the requests behind it. Each says the version it was
built against; the builder marks it **up to version N** when it catches
up, which closes the task to bring it up. Deleting a linked object does
not touch the request: it keeps the name the object had and says it was
removed. In the same way, an answer that named a system or pipeline since
deleted keeps its name.

**History** lists everything that happened: when it was started, each move
with its note, each version saved, assignments, and links added or
removed, each with who did it and when.

## The assistant and requests

The **Assistant** button in the top bar opens the assistant with the
request as its context. A conversation started on a request's page, or first used there,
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
dates), then the answers under the three tabs, `## The request`,
`## Systems and data` and `## Technical details`, each with its short
answers as `key: value` lines and its long answers as sections, then
`## Unanswered`, the questions with no answer yet and the tab each is on,
which an agent is told to ask about rather than guess, then the
systems with their parts, the flows (each with its path and whether it
is built or planned), the data that moves, the result and
the history. It is built from the saved version, never from a draft
change: save a version and the brief changes.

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
whether it is required, its **Section**, whether it
**Changes the decision** (a saved change to it needs the deciders' yes
again) and, for a choice, the choices, one a line. **Systems** and **Data
that moves** below the questions mark the same for those two parts of a
request; both are ticked unless you untick them. The **Section** is the
tab of the request the answer is on: **The request (What is asked)**,
**Systems and data** or **Technical details**, whatever its kind. **Add
a question**, the
arrows and × add, move and remove rows; **Save as version** saves them
together, and **Discard** drops the changes.

The kinds of answer are short text, long text, number, date, yes/no,
single choice, multiple choice, URL, system, environment, pipeline and API
definition.

Every save that changes the questions makes a new **version** of the type.
New requests use the latest version. A request always keeps the version it
was started on, so changing a type never changes the questions or answers
of an earlier request. A type with no questions cannot be saved.

**Copy** makes a new type from a type's current questions and what
changes the decision. **Archive**
retires a type: no new requests start from it, and the requests of it stay
as they are. **Use again** brings it back. Types are never deleted.
