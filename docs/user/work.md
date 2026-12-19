---
title: Building a request and tasks
section: Tenant administration
order: 41
summary: Review a request section by section, scope it, get the owner's yes, keep one task list for people and the assistant, and hand over what was built.
verified: "0.9.0"
---

Once a request is submitted, its builder (or a tenant admin) works on it
from the same page. Four tabs come before the requester's own:
**Review**, **Scope**, **Work** and **Hand over**. The requester sees
none of them; they see the status, the conversation and, at the end, the
message they were handed.

## The Work page

[**Work**](app:/work) lists the requests grouped by who each is waiting
for: **Waiting for you**, **Waiting for someone else**, **Being built**,
and **Done or declined**. Each row says its next step: review it, answer
the question, start building, or how many of its tasks are done and
whether the assistant is working on one. **Mine** keeps what you asked
for, build, or may pick up as a tenant admin; **Everyone's** shows the
whole tenant.

**Tasks** on the same page is the one task list for people and for the
assistant, grouped as **Yours**, **The assistant's** and **Other
people's**. Each task says where it comes from (a request, a system, or
nothing), when it is due (marked late when it is past), and its state:
**Not started**, **Working**, **Waiting** for someone's answer, or
**Done**.

## Review

**Review** shows the request in four sections: the request itself,
**Systems and data**, **Technical details**, and **Files and examples**.
Beside each, what Alternera already knows: whether each system is in the
registry and who owns it, which paragraphs the assistant drafted and
nobody has changed since, which questions are unanswered, which answers
came from a mail, which files are attached. A tick is a fact that holds,
an exclamation mark one to check, an "i" a note.

**Looks right** marks a section checked. **Ask** sends your question to
the requester as a message in the request's
[conversation](conversation.md); the section stays **Asked** until you
check it.

## Scope

**Scope** turns what was asked into what will be built: the picture, the
flows (one row per thing Alternera does: what starts it, its name, what
it calls), and the estimate: agent time, your own time, and how long
until it runs in production, each picked with a click. Under the
estimate, what finished requests against the same systems took, from
their tasks. **What was decided** keeps what you settled with the
requester and the owners, edited in place.

## Before you approve

On a submitted request the right-hand column lists what approval waits
for: all four sections checked, no question waiting for an answer, flows
written down, an estimate, and the yes of everyone who decides about a
system the request names (their part on the system is **Decides**, see
[People](people.md)). **Approve** stays greyed out until every line
holds, and Alternera refuses the approval until then however it is
asked for, from this page, the assistant or a client.

For each missing yes, **Ask** puts the question in that person's
conversation, and **Record their yes** keeps a yes they gave elsewhere,
with where they gave it. When a yes cannot be had in time, a tenant admin
may **Approve without the yes** by giving the reason: the reason stays on
the request and each owner whose yes is missing is told in their
conversation. A system set to **Nothing is built without a yes** (on its
[page](systems.md)) takes no reason: its owner's yes is required.

## Work

**Work** lists the request's tasks with who does each, its state and its
time. **Add a task** gives it to you, to someone who logs in, to someone
in People without a login, to nobody yet, or to the assistant.

A task for the assistant starts from the request. **Give to the
assistant** opens a new assistant conversation with the task: the
assistant reads the request, its conversation and files, marks the task
**Working**, and when it is done records what it did; when it needs an
answer it asks on the request and marks the task **Waiting**. The time
it worked is counted from that conversation and shows on the task while
it works.

**Done** on your own task asks how many minutes it took; they are
recorded as people's time. **Remind** sends whoever the task is given to
a reminder in their conversation.

Once the request is approved, the **Time** card in the right-hand column
shows the agent time used against the estimate, and people's time.

## Hand over

**Hand over** shows what was asked ("What should happen") beside what was
built: the flows and the tasks with their results. Write the message to
the requester, or **Draft it with the assistant** and paste its text, then
**Hand over and mark as done**: the message goes into the request's
conversation and the request is done. The page stays as the record of
what was asked and what was built.

## Tasks on a system and a person

A [system's page](systems.md) has a **Tasks** tab for work on it that is
not part of a request, such as naming an owner or renewing a certificate.
A [person's page](people.md) has a **Tasks** tab with what is given to
them, wherever it comes from.

## The assistant and the API

The MCP tools `list_tasks`, `add_task`, `update_task`, `start_task`,
`finish_task` and `plan_request` do the same from the assistant or a
client: see [MCP](mcp.md). `plan_request` also records a yes given
elsewhere (`yeses`, each with its system and where it was given), and
`change_intake_status` approves without the yes (`without_yes`, the
reason; each owner is told) and hands over (`hand_over`, the message to
the requester), as the buttons here do. A yes, approving without one
and the hand-over are a person's: the assistant may do none of them.
