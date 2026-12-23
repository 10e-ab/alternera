---
title: Building a request and tasks
section: Tenant administration
order: 41
summary: Review a request section by section, scope it, get the owner's yes, keep one task list for people and the assistant, and hand over what was built.
verified: "0.9.0"
---

Once a request is submitted, its builder (or a tenant admin) works on it
from the same page. Its steps are the **Build** group of the page's
sections: **Review**, **Scope**, **Tasks** and **Hand over**. The requester sees
none of them; they see the status, the conversation and, at the end, the
message they were handed. The one exception is **Tasks**: once a request
has a task, everyone who opens it sees **Tasks**, a draft's included.

## The Work page

[**Work**](app:/work) has two tabs, **Requests** and **Tasks**, each with
the count of what is still open, and a filter panel above the list.

**Requests** groups the requests by who each is waiting for: **Waiting
for you**, **Waiting for someone else**, **Being built**, and **Built or
declined**, each with how many it holds. Each row says who asked, the
desired date, the status and its next step: review it, answer the
question, start building, or how many of its tasks are done and whether
the assistant is working on one.

The filter's **Whose** keeps **Mine** (what you asked for, build, or may
pick up as a tenant admin), **Everyone's** (the whole tenant) or
**Waiting for me**. **Search** finds words in a request's title and
answers; **State** keeps **Open** (not yet built or declined, or built
and changed since) or one status; **Type** and **System** keep the
requests of a request type or naming a system; **Wanted by** keeps the
overdue ones, those wanted in the next 7 or 30 days, or those with no
date. The line under the fields says how many of the requests are shown,
**Clear** empties the filter, **Refresh** reads the list again, and **New
request** starts one.

**Tasks** is the one task list for people and for the
assistant, grouped as **Yours**, **The assistant's** and **Other
people's**. Each task says where it comes from (a request, a system, or
nothing), when it is due (marked late when it is past), and its state:
**Not started**, **Working**, **Waiting** for someone's answer, or
**Done**. Its filter has the same fields except **Type**: **Whose** is
**Mine** (the tasks given to you and the assistant's tasks you added) or
**Everyone's**, **Search** also finds the task's request and system, and
**Due** takes the place of **Wanted by**. In its actions **New task**
opens the form that adds a task, as **Add a task** under the list does.
The filter is kept when you switch tabs, except a **State** or **Type**
the other tab does not have.

## Review

**Review** shows the request in four sections: the request itself,
**Systems and data**, **Technical details**, and **Documents and examples**.
Beside each, what Alternera already knows: whether each system is in the
registry and who owns it, which questions are unanswered, which answers
came from a mail, which files are attached. A tick is a fact that holds,
an exclamation mark one to check, an "i" a note.

**Looks right** marks a section checked. **Ask** sends your question to
the requester as a message in the request's
[conversation](conversation.md); the section stays **Asked** until you
check it.

## Scope

**Scope** turns what was asked into what will be built: the picture, the
flows (one row per thing Alternera does: what starts it, its name, its
path from system to system, what it calls and the pipeline that runs it,
as on [the request's Systems and data](requests.md)), and the estimate: agent time, your own time, and how long
until it runs in production, each typed as a length (**4 hours**,
**1 week**, **2 months**; the usual ones are offered as you type) and
saved on Enter or when you leave the field. Lengths count working time:
a day is 8 hours, a week 5 days, a month 20 days, and the line under a
field says what it was counted as. Text that is no length is refused
under its field. Under the
estimate, what finished requests against the same systems took, from
their tasks. **What was decided** keeps what you settled with the
requester and the owners, edited in place in Markdown (see [Writing in
Markdown](requests.md#writing-in-markdown)).

## Before you approve

On a submitted request the right-hand column lists what approval waits
for: all four sections checked, no question waiting for an answer, flows
written down, an estimate, and the yes of everyone who decides about a
system the request names (their part on the system is **Decides**, see
[People](people.md)). **Approve** stays greyed out until every line
holds. A line that does not hold yet is a link to where it is done: the
first section not checked or with a question waiting on **Review**, the
flows or the estimate on **Scope**, and a missing yes to its **Ask** and
**Record their yes** below the list.

For each missing yes, **Ask** puts the question in that person's
conversation, and **Record their yes** keeps a yes they gave elsewhere,
with where they gave it. When a yes cannot be had in time, a tenant admin
may **Approve without the yes** by giving the reason: the reason stays on
the request and each owner whose yes is missing is told in their
conversation. A system set to **Nothing is built without a yes** (on its
[page](systems.md)) takes no reason: its owner's yes is required.

Link each flow to its pipeline in the **Pipeline** column once it is
built: the flow's **New** becomes **Built** and the picture draws it
solid, so the picture shows what runs and what is still planned.

## Tasks

**Tasks** lists the request's tasks with who does each, its state and its
time. **Add a task** gives it to you, to someone who logs in, to someone
in People without a login, to nobody yet, or to the assistant.

A task for the assistant starts from the request. **Give to the
assistant** opens a new assistant conversation with the task: the
assistant reads the request, its conversation and documents, marks the
task **Working**, and when it is done records what it did; when it needs
an answer it asks on the request and marks the task **Waiting**. The time
it worked is counted from that conversation and shows on the task while
it works.

**Done** on your own task asks how many minutes it took; they are
recorded as people's time. **Remind** sends whoever the task is given to
a reminder in their conversation.

A task's title opens its page; **All tasks** goes back to the list. The
open task is in the page's address, so the browser's Back and Forward go
between it and the list, and a copied link opens the task. On a
request the page takes the width of the right-hand column while it is
open. It holds:

- **What to do**: the task's line and more about it, written in Markdown
  and shown as it reads (see [Writing in
  Markdown](requests.md#writing-in-markdown)): click the text to write in
  it, and it is saved when you click away. Under it, once the task is
  done by the assistant, **The assistant's report**: its own account of
  what it did, written when it finished the task, with when, in a frame
  of its own with a lock at its foot. It is a record, so it is not
  edited: add to it in a comment.
- **Steps**: the things to do, in order. Tick a step when it is done;
  the task shows how many are ticked, in its page and in the list.
- **Comments and activity**: comments, with a **Reply** under each, and
  what happened to the task (added, given to someone, a new due date,
  started, done, reminded). Comments and replies are written in Markdown
  in a box with the same bar of marks, always open; **⌘↩** (Ctrl+Enter)
  sends one. A comment on a task of a request is part of
  the request's **Conversation**, and one on a system's task part of the
  system's: it shows there with **On task**, which opens the task for
  whoever can open the request's Tasks section. Those
  in the conversation and the person the task is given to are told as
  they chose for conversations.
- Beside them: who does it, the due date, **Priority**, **Estimate**
  (minutes or hours, such as `90` or `1 h 30 min`), the time spent, the
  version it is for, the tasks it **Waits on**, and the tasks waiting on
  it under **Blocks**.

Who may change a task (its creator, the person it is given to, a tenant
admin, anyone on a task given to the assistant) changes these as they
type; everyone else reads them and comments.

Once the request is approved, the **Time** card in the right-hand column
shows the agent time used against the estimate, and people's time.

## Hand over

**Hand over** shows what was built against what was asked, in two
tables.

**Checked against "What should happen"** has one row per line the
requester wrote under **What should happen** (a list's bullets and
numbers are left off; a request type without that question is checked
against its first long-text answer). **Set** on a row picks the tests
that check the line, from the tests of the pipelines linked to the
request (the assistant, too, may name only those), and takes a note on what else checks it ("40 orders in the test
environment") and, when tests do not settle it, a result in words that
passes or falls short. **Checked by** names the tests and the note.
**Result** says **Passes** in sky blue when every test passed, **Fails**
in orange when one failed, **Not run yet** while one has not run, and
**Not checked** when nothing checks the line; a written result shows in
its words, sky or orange, unless a test failed. A check belongs to the
line's text: change the line and it has none until it is set again.

**What was built** lists what is linked to the request (the same objects
as **Result and history**): each pipeline with the release it runs in
and the environments that run it, an API definition, a site or a client.
A last row counts the linked pipelines' tests and how they last came
out (passed, failed, not run yet); they run when a pipeline is saved.

Write the message to the requester, or **Draft it with the assistant**
and paste its text, then
**Hand over and mark as built**: the message goes into the request's
conversation and the request is built, as of the version it is on. The
page stays as the record of what was asked and what was built.

The table of what to hand over says, in **Against**, how far the request
had got when each check was made (the version, or the day of the change),
marked when the request changed since. When a built request
[changes](requests.md#when-a-request-changes), the change says **Not
built yet**, and the builder gets one task, **Bring … up to date**, in
**Waiting for you** on Work. **What was built** on **Result and
history** lists each linked object with how far the request had got
when it was built; **It is up to date** marks one caught up, and the
task is done once every one is. A coming change gives the
builder a task two weeks before its day.

## Tasks on a system and a person

A [system's page](systems.md) has a **Tasks** tab with the work set on the
system itself, such as naming an owner or renewing a certificate, and the
tasks of the requests that name it.
A [person's page](people.md) has a **Tasks** tab with what is given to
them, wherever it comes from.

## The assistant and the API

The MCP tools `list_tasks`, `add_task`, `update_task`, `start_task`,
`finish_task` and `plan_request` do the same from the assistant or a
client: see [MCP](mcp.md). `plan_request` also sets what checks each
line of What should happen, so an assistant given the task of writing
tests from it records which test checks which line.
