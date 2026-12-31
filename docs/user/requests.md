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

[**Specs**](app:/specs) in the sidebar (**G W**) has three tabs:
**Specs** (see [Specs](specs.md)), **Requests** and **Tasks** (see
[Building a request and tasks](work.md)). [**Requests**](app:/work) lists
the tenant's requests. The filter above the list
narrows it: **Search** finds a request by the words of its title and
answers, **Whose** keeps **Mine**, **Everyone's** or what is **Waiting
for me**, and **State**, **Type**, **System** and **Wanted by** (overdue,
in the next 7 or 30 days, or no date) pick the rest. The filter stays in
the page's address, so a filtered list can be bookmarked or shared.
**New request** sits in the page's title bar. Requests are part of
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
- **Start with an empty page** starts a draft with nothing filled in and
  asks the assistant for nothing. What you typed is kept on its
  **Conversation** tab, and its first line is the title.

Pick the type before you start: it can't be changed on the request. Work
on something no pipeline does yet is a **New integration**, also when it
changes a spec; **Change to an existing flow** asks which pipeline to
change.

Where the assistant is not available to you, Draft the request still
starts the draft and keeps the text on its **Conversation** tab, to write
from.

### A request that changes a spec

When the tenant has [specs](specs.md), **Changes the spec** is under the
box: type part of a spec's name and pick it. Leave it empty for a request
that changes no spec; it then works as described on the rest of this
page. **Request a change** on a spec that has a pipeline starts with
**Change to an existing flow** picked.

A request that names a spec starts with a copy of that spec's systems
(each with its role), flows and data that moves. You change them on the
request as on any other: add a flow, change one, take a system out. The
spec stays as it is while the request is written, approved and built.

When the request is marked **Built**, what it changed is written to the
spec, and the spec's [history](specs.md#history) shows the change with
who marked the request built and "from the request" with its title. It
is undone there like any other change of the spec. The same goes for
the spec's scenarios: the ones the request adds, rewords and removes
are listed under [Features](#features) and written when it is built.

Only what the request changed is written, row by row, so what happened
to the spec meanwhile is kept:

- A flow, data row or system the request added is added to the spec.
- A row the request changed replaces the spec's row. If the spec's row
  was changed too since the request started, the request's wins.
- A row the request removed is removed from the spec, unless the spec's
  row was changed since: then it stays in the spec.
- A row the request did not touch stays as the spec has it, and so does
  everything added to the spec since the request started.
- A system the request removed stays in the spec while one of the spec's
  flows still names it. Removing a system from a spec by hand takes its
  flows along; a request never does.

A request that is built again (after **In progress**) writes only what
it changed since its last build. If the write cannot be made (a flow
names a system the request does not list, say), the request is not
marked built and the message says why. If the spec was deleted
meanwhile, the request is built as one that changes no spec.

The request's page says all of this as it stands. **Changes the spec**,
under **Details** on the right, links to the spec. The top of
**Landscape** says what the request changes there, such as "1 flow
added, 1 flow changed", or that it is in step with the spec. The systems,
flows and data rows concerned carry **New in the spec** or **Changed in
the spec**, what the
request takes out is listed under **Removed from the spec by this
request**, and a note says what the spec would keep against the request.
When the request is marked built, the notice says what landed in the
spec: how many rows were added, changed and removed, and what was kept.

## A request's page

The title and the sentence under it are edited where they are: click
them. The line under them says the status, who asked and when, the
builder, and the wanted date and priority when the request has them.

What the assistant wrote is not marked as its own: the text is the
request's, whoever wrote it.

The page's sections are listed in the sidebar, in groups. A request opens on **Landscape**,
whoever you are and whatever its state. **The request** holds what was asked:

- **What is asked**: the answers whose section is **The request**, such
  as why it is needed and what should happen.
- **Landscape**: the picture, drawn from the systems and flows on
  this tab, never by hand. **Systems in this request** are picked from the
  [systems](systems.md) you already have, by name: in **Add a system**,
  type part of the name and choose the system from the suggestions; the part each plays (**Sends**,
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
  is **Landscape** follow them. **Add a system**, **Add a flow**
  and **Add a row** each open a form with a line under every field on
  what to put there; it closes on ×, **Cancel** or Escape, and once what
  it adds is saved. A system that is not on [**Systems**](app:/systems)
  yet is added there first. The same forms change what is there: the
  pencil on a system's card, a flow's row or a data row opens the form
  with what is there in it, saved in its place with **Save**, and the ×
  beside it removes it.

  Each flow's row reads its path (where it starts, what it comes in
  through, Alternera, what it goes out through and where it ends) and the
  pipeline that runs it. The pipeline's name is an underlined link: it
  opens the pipeline in the Workbench; the same link is in a flow's details and in
  the box the picture shows when you click a flow. A click on the flow's
  name opens its details under the row: each part of the path with the
  systems it names, linked to their pages, and the pipeline. In the flow's form the path's parts are picked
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
  then it is **Not built** and drawn as a still, dashed line, after it
  says [how far it has come](specs.md#how-far-a-flow-has-come), **Pipeline
  named**, **Being built** or **Built**, and is drawn as a line that moves slowly the way the call goes (solid and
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
  path and its pipeline. A system that has since been deleted has no
  **Open**: the panel says it has been removed. Click it again, press Escape or close the panel
  to let go.
  The picture opens fitted, all of it in view. Zoom with **+** and **−**
  in its corner, by holding Ctrl (Cmd on a Mac) and turning the wheel or
  pinching on a trackpad, or with **+** and **−** while the picture is
  focused, from 20% to 250% of its own size. The percentage between the
  buttons goes to its own size (100%, or **0**), **Fit** shows all of it
  again (or **F**), and a zoomed picture is moved by dragging it.
  **Fullscreen** shows the picture alone, as on a pipeline's flow; Esc
  leaves.
- **Features**: the scenarios the request adds to its spec, rewords
  there or removes from it, feature by feature, each with its proof.
  The menu counts the changes still to be written, such as "5 scenarios
  changed". See [Features](#features).
- **Technical details**: the answers whose section is **Technical
  details**.

On **What is asked**, **Landscape** and **Technical details**, a long answer is a text edited in place, written in
Markdown (see [Writing in Markdown](#writing-in-markdown)), and any other
answer a row saved as you change it. An answer that is
required and still empty says so, and an orange ring shows beside the
tab's name.

**Context** holds what was said and handed over, and what the assistant
reads:

- **Conversation**: the text the request was started from, notes,
  questions and mail about it, and the assistant's suggestions to apply;
  see [Conversation and documents](conversation.md).
- **Documents**: files, pages and the request's brief.
- **What the assistant reads**: the request as an agent gets it, see
  below.

**History** holds what happened to it:

- **Changes**: every change since it was submitted, what happened to it
  on the way, and the coming changes; see
  [When a request changes](#when-a-request-changes).
- **Pipeline changes**: the pipeline revisions saved for its tasks; see
  [Pipeline changes](#pipeline-changes).
- **Result and history**: what was built from it, how far the request
  had got when each thing was built, and everything that happened to it.

A tab with a required answer still empty has a hollow orange ring; a
tab with nothing missing has no mark. **Next step** on the right
lists the required answers still empty, each with a link to its tab. An
optional answer left empty holds nothing up. The **People** panel names the requester, the builder and the
person who [decides](people.md) about each system.

Some answers pick a record instead of taking text: a **System**,
**Environment**, **Pipeline** or **API definition** answer picks one of
the tenant's. A question can be shown only when an earlier answer has a
given value; a question not shown is not required.

**Submit** is on **Next step** while the request is a draft, once every
required answer is in. A
refused submit marks the answers to fix and changes nothing.

## Features

**Features** says what the request changes in the scenarios of its
[spec](specs.md#features): one sentence for each thing that should
happen, grouped under the spec's features. Marking the request as built
writes them into the spec; until then the spec reads as before. A request that
names no spec keeps its scenarios for itself: it can only add them, and
marking it as built writes them nowhere.

A feature the request changes is listed with all its scenarios, in the
spec's order. To the right of its name is the count, such as "4 added ·
1 reworded · 3 of 5 proven". The scenarios the request leaves alone are
grey. A changed one has a mark:

- **Added**: a new sentence. A feature the spec does not have yet says
  **new feature** beside its name, and is added with its first scenario.
- **Reworded**: the spec's wording struck through above the new one.
- **Removed**: the sentence struck through. It leaves the spec when the
  request is built.

Beside the mark is the scenario's proof, with the spec's own marks and
words: a tick when every test named for it passes, otherwise
**No test yet**, **Test not run**, **Test cannot run**, **Failing** or
**Has a question**.
Once the request is approved, the tests of a scenario it adds or rewords
are also [agreed on by a person](work.md#agree-that-the-tests-are-right):
until then it says **Test not agreed on yet**, or **Has a note, not seen
yet**, and after that **Test agreed, failing**, **Test agreed, cannot
run**, **Test changed since it
was agreed** or, with a tick, **Proven by a note**. A
scenario that is not proven shows its note under the sentence: what else
shows it, or why no test can. A click on a scenario opens it: Given,
When and Then, its open question, **Why** the request changes it, and
**Tests that prove it**, each test with what it sends and checks, its
pipeline and latest outcome, linked to the test. Below them is who said
that the tests are right, or the button to say it.

A feature the request does not change is one line, "7 scenarios,
unchanged by this request", with **Show them** to list them.
**Not placed under a feature yet**, at the top, holds the scenarios that
were added without a feature (the assistant may write one before it
knows where it belongs). A request that names a spec cannot be built
while it has one: edit it and choose its feature.

Whoever may change the request changes its scenarios: **Add a scenario**
at the top and under each feature, the pencil on a changed scenario to
edit it, and on a scenario the request leaves alone the pencil to reword
it or the bin to remove it. **Undo this change** (the arrow) takes a
rewording or a removal off the request, and the scenario shows as the
spec has it. A scenario the request adds has a bin instead, **Delete**. The form asks for the sentence and its feature (one of the spec's,
or **New feature…** with a name); Given, When, Then, an open question
and why are optional. A removal asks only why. For the request's
builder, a tenant admin and a developer the form also has **Tests that
prove it**, found by typing part of a test's name or pipeline among the
tests of the pipelines linked to the request, and **What else shows it,
or why no test can**. The form closes on ×, **Cancel** or Escape, and
once it is saved; a refusal is said at its top.

From the first submit on, a change of what the request asks for (a
scenario added, reworded, removed or dropped, its feature or why) is
kept on **Changes** like any other, in words: "Added the scenario …".
The tests and the note are the builder's work and are not.

When the spec changed a scenario after the request reworded it, the
scenario says so, and a build still writes the request's wording. When
the spec changed a scenario the request removes, a build leaves it in
the spec. A change a build has written says **In the spec since build
1**; changed again, it is written again by the next build.

On the right, **Proof of this change** counts the changed scenarios that
are proven, as a number and a bar, and the others by reason. How a
request is built from here is under
[Build](work.md#build).

## Writing in Markdown

The long texts of the work module (a request's long answers and its
decisions, the three texts on a [system's](systems.md#a-systems-page) and
a [person's](people.md#a-persons-page) page, a **Solved before** entry,
a page under **Documents**, a task's **More about it**) are written in
Markdown and shown as they read: paragraphs, headings, lists, code, quotes,
tables and links. Click the
text, or the pen in its corner, to write in it (a click on a link in it
follows the link); an empty one shows a dashed box with **Write it**. The
text is saved when you click away from it or on **Done**, and the page
shows **Saved**. **Esc** or **Cancel** closes it at once when nothing
changed; after a change it asks first: **Save**, **Discard** or **Keep
editing**. A long text scrolls inside the box, so the bar above it stays
in reach.

The text stops at 100 characters a line, which is easier to follow on a
wide screen. **Text width** in your menu (your initials, top right)
switches every text to the full width of the page and back. The choice is yours alone and is kept in this
browser.

While you write, the marks stay in the text but dimmed, headings are
larger and in the accent colour, and bold and code already look like
themselves. The bar above the text puts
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
diagram, or one that cannot be drawn, shows as its code. So does one
with HTML in it other than `<br>`, with `@{…}` settings on a node, or with
a `%%{…}%%` directive. Pasted text goes in as plain text.

What is stored is the text as written, so the brief, the Markdown
download and the changes of a request show the same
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
| Built | Built, and each build gives it a version: "Built · version 1", then version 2 when it is built again. When it changes after a build, the request says **Changed since version 1 was built**, the change says **Not built yet**, and the builder (or, with none, whoever handed it over) has a task to bring what was built up to date; finishing it marks everything built as up to date. |
| Declined | Not built. A tenant admin or a developer can reopen it. |

A tenant admin or a developer moves a request from its actions menu
(**Mark as …**). A request is never locked: its answers stay editable for whoever may change
it, whatever its status, and every change after the first submit is a
new version (below). A question for the requester is a **Question** on
its [conversation](conversation.md); it waits on them until they write
on the request again.

**Edit**, in the title bar, opens the request's particulars in one
dialog: the builder, the name, the purpose in one sentence, and, where
its type asks for them, the day it is wanted by and its priority. It is there for whoever may change the
request. The type and the person who asked are shown and can't be
changed. **Save** writes everything as one change; × and **Cancel** close
the dialog and change nothing. If someone else changed one of the same
things while you had it open, nothing is saved: the dialog says what they
changed it to, and a second **Save** uses what you wrote. The answers are
edited on their own tabs.

A tenant admin or a developer picks the **Builder** there: a tenant admin
or a developer of the tenant, or **Nobody yet**. Others see who it is.
The builder checks, plans, approves and hands over a submitted request from
tabs of its own, and approval waits for the yes of whoever decides about
its systems: see [Building a request and tasks](work.md).

## Who may do what

Every member of the tenant, whatever their role, reads every request,
starts requests, and changes and submits their own. Changing someone else's request, every
other move between statuses, assigning a builder, linking results and
changing the request types need a tenant admin or a developer, and
either may delete a request from its actions menu.

An API key acts with its own role: a key below developer changes only
its holder's own requests, even when the holder is a tenant admin.

## When a request changes

A request is a living page: the ask changes as people learn more, much
like a wiki page. Every change is saved as it is made, whoever makes it:
its requester, its builder, a tenant admin, a developer, or the
assistant working for one of them. Nothing waits to be saved or approved, and no reason is
asked for.

From its first submit on, every change is kept on the **Changes** tab:
who changed what and when, each answer before and after, and where the
change came from (the page, a message, the assistant). One person's
changes within half an hour show as one entry, unless something happened
to the request in between. Under a changed answer a dot says when it
last changed and who changed it.

**Versions come from building.** A request gets a version number only
when it is built: the first build is version 1, the next build
version 2. Until then it has its history and no number. After a build,
a change says **Not built yet**, the status card says **Changed
since version 1 was built**, and the builder gets a task to bring what
was built up to date; building it again makes version 2.

**The way to done.** The status card at the top shows the request's stages as
blocks: **Describe**, **Approve**, **Build**, **Confirm** and **Go live**. Those
behind you have a tick, the one it is at is bold, and each says a few words, such
as **Built 31 Dec** or **Waits for release 1.4.0**. **Confirm** is left out when
you build what you asked for yourself, and **Go live** when nothing was built that a
release could hold. A change after a build takes the request back to **Build**, for
the next version.

Without [release control](pipelines.md#releases) a pipeline is live as soon as it is
saved, so **Go live** comes before **Confirm** there: the requester confirms what is
already live.

**Next step.** The card beside the status card lists the steps of that stage, in
order, with those that are done ticked. One step is open: what to do, and the
button for it. When it is someone else's turn, the card says whose. Once you have
scrolled past the card, the open step is in the bar at the top of the page.

- **Describe**: answer the questions, then submit the request.
- **Approve**: see [Before you approve](work.md#before-you-approve).
- **Build**: from **Start building** to tests that pass, see
  [Build](work.md#build). After an earlier build the card also lists what
  changed since (**What changed** opens the Changes tab) and the changes
  coming, and the first step is **Start version 2**. The steps before the
  pipeline is changed have a **Skip** button; one you skipped has **Bring
  back**.
  Last, finish the tasks still open, put the drafts into their pipelines and **Mark
  version 1 as built** (without release control these are the stage **Go live**).
- **Confirm**: the requester [confirms that it works as
  asked, or sends it back](work.md#confirming-what-was-built).
- **Go live**: activate the release that holds what was built. The card names it, or
  says that one has to be made. The step is done once that release is active, and open
  again after a roll back to one without the change.

**What others change shows at once.** While the page is open it follows the
request: what the [assistant](assistant.md), another person or an MCP client
changes comes in without a reload. The part that changed says who did it, as in
**The assistant changed**, for about fifteen seconds. When the change is in another
section, its entry in the menu says **changed** until you open it. Your own
changes are not marked. A text or a dialog you have open is left as it is;
when someone else saved the same text meanwhile, the editor says so and asks
before yours takes its place.

**The estimate.** Once the builder has given an
[estimate](work.md#plan), a chip beside the status says
**In production in …**, with the day it was last changed; its tooltip
says the whole estimate and a click opens its lines in the History.

**A change that needs a new yes.** The request type marks which questions
**change the decision** (by default the systems and the data that moves).
A change to one of them, made after a decider said yes, makes that yes
stale: the request says **Waits for <name>'s yes again**, the decider is
mailed and sees what changed since their yes, and their earlier yes is
kept but no longer counts. A change to anything else keeps the yes. A
[release](pipelines.md) of a pipeline built against such a change is
refused until the yes comes.

**Coming changes.** A change can be planned for a later day: from a
message that names a day, or by the assistant or an MCP client
(`update_request` with `starts_on`). It shows under the answer with a
hollow dot and on the **Changes** tab with a dashed border, it gets a
builder task two weeks before its day, and on the day it is made by
itself. **Change the date** moves it, and **Withdraw it** drops it.

**The Changes tab** is one timeline, newest first. Each change is a card
with who made it and when, each changed answer before and after (a list
row added or struck), where it came from, and pills saying **Not built
yet** and **Asked for a yes again**. Between the cards, a line marks what
happened to the request: submitted, each move of its status,
**Built · version N**, and each decider's yes, marked **No longer
counts** when a later change asked again. **All**, **Since version N was
built** and **Since <decider>'s yes** pick what it shows.
**Undo this change** under a card puts each answer it changed back to
what it was before it, as a new change, and keeps the changes after it;
it is refused when a later change touched the same answer (undo that one
first). **Restore this version** puts the whole request back to how it
was right after that card, undoing every later change at once, also as
one new change. Both ask first, and the history keeps every card. One
person's changes made within 30 minutes of each other are one card; its
**N steps in this change** lists each save in it with an **Undo** of its
own, and the card's button is then **Undo all**.
**Side by side**, the default, shows **Before** and **After** in two
columns, a long text line by line, each changed line next to the one it
replaced and the unchanged lines folded behind **N unchanged lines ·
show**; **Inline** shows each change as the old value struck through and
the new one after it. The browser remembers which you picked. The **Changes**
card on the right says the same in a few lines (the last change, the
latest build, the latest yes, what is coming), with **See every change**.

**Changes from messages.** An MCP client can suggest the answers a mail
or note on the conversation changes (see
[Conversation and documents](conversation.md)). The card shows the
answer, the old value struck and the new one, and whether it needs the
decider's yes again. **Apply** makes the change with the message as its
source (**Apply on <day>** when the message gives a day ahead);
**Dismiss** drops it. A suggestion whose answer was changed after it was
made says **Out of date**, and its **Apply** is off: applying it would
undo that later change. **Dismiss** it. A long text is shown as the **Changes** tab shows it: **Before** and **After** side by side, the unchanged lines folded. The assistant in Alternera makes such changes
itself: **What does this change?** under a message asks it to.

### Asking for an estimate

On **What is asked**, tick **I need an estimate before this is built**
when you want to know how long it takes before anything is built. It can
be set in the draft and changed after the submit, where it is kept as a
change like any other. The builder then gives an estimate, a gray chip
beside the status says **Estimate asked for** until they have, and the
**Next step** card asks you to **Accept the estimate** with its three
values and **Accept estimate**.
The request is not approved before you have. When the builder changes
the estimate afterwards, the card says **It changed since you accepted
it** and asks you again. Who accepted which estimate is in the
**History**. A request you build yourself has no such box.

## Migrations

When the tenant has [migrations](migrations.md), this part lists the
integrations moved here from another platform for this request, with who answers
in each environment. **Start a migration** makes one for the request. A
difference accepted in a migration can be proposed for the spec: it is then a
scenario under **Features**.

## Result and history

**What came of it** lists what was built from the request: pipelines, API
definitions, sites, clients and other requests, each linking to its own
screen, which lists the requests behind it. Each says how far the request
had got when it was built (the version, or the day of the change it was
built as of) and what it does not cover yet; the builder marks it **up to
date** when it catches up, which closes the task to bring it up.
**Where it runs** lists the same objects with the release each pipeline
runs in and the environments that run it, and a last row counts the
linked pipelines' tests and how they last came out. Deleting a linked object does
not touch the request: it keeps the name the object had and says it was
removed. In the same way, an answer that named a system or pipeline since
deleted keeps its name.

**History** lists everything that happened: when it was started, each move
with its note, assignments, links added or removed, the builder's
estimate and each change of it (the new value and what it was), and the requester's
confirmation of what was built, each with who did it and when.

## Pipeline changes

The **Pipeline changes** tab lists the pipeline revisions saved for the
request's tasks, grouped by the version they went into: each pipeline
with its revisions (`3 → 5`), when the last of them was saved, the task
it was made for, and **Compare**,
which opens the pipeline's History with the two revisions compared. See
[Pipeline changes](work.md#pipeline-changes) for how a save is linked
and how a missed one is linked by hand.

## The assistant and requests

The **Assistant** button in the page's bar opens the assistant with the
request as its context. The panel shows the conversation you used last, in
every browser tab, so look at which one it is before you write from a
second tab. A conversation started on a request's page, or first used there,
keeps a reference to it (one request per conversation: the first), and
what the assistant creates in that conversation (a pipeline, an API
definition, a site, a client) is linked to the request's result, marked
"By the assistant". The assistant drafts and changes requests, and each
change it makes is on the **Changes** tab, marked as its. It can submit a
request and start building an approved one, and asks you each time. It cannot
approve a request, decline it, mark it as built, assign it or confirm it. How it builds
one is under [Building with the assistant](work.md#building-with-the-assistant).

## What the assistant reads

**What the assistant reads** shows the request as one Markdown brief, the
same text an agent gets from the `get_request` tool with `format: "brief"`
(see [MCP](mcp.md)) and **Download as Markdown** in the actions menu
saves, for a `developer` or `tenant_admin`. It starts with the facts (type, status, the spec the request
changes when it names one, requester, builder, dates), then the answers under the three tabs, `## The request`,
`## Landscape` and `## Technical details`, each with its short
answers as `key: value` lines and its long answers as sections, then
`## Unanswered`, the questions with no answer yet and the tab each is on,
which an agent is told to ask about rather than guess (left out once
the request is built or declined), then the
systems with their parts, the flows (each with its path and whether it
names its pipeline or is planned), the data that moves, the coming changes, the
changes since the first submit, the result and the history. It is the
request as it stands: change an answer and the brief changes.

A tenant export can include the tenant's requests as well (see
[import and export](import-export.md)).

## Request types

[**Request types**](app:/requests/types), above the Requests and Tasks tabs (tenant admins and
developers) lists the tenant's types. Three come with the product, each a copy of the tenant's own to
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
happens when it works and when something fails. The builder turns the
lines into scenarios under [Features](#features), where each is proven
by tests. A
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
**Landscape** or **Technical details**, whatever its kind. **Add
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
