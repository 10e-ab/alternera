---
title: Building a request and tasks
section: Tenant administration
order: 41
summary: Check a request section by section, keep its build plan, change its pipelines in a draft, get the owner's yes, keep one task list for people and the assistant, build it with its scenarios proven, and have the requester confirm it.
verified: "0.9.0"
---

Once a request is submitted, its builder (or a tenant admin or a
developer) works on it from the same page. Its steps are the **Build** group of the page's
sections: **Check request**, **Plan**, **Tasks**, **Pipeline drafts** and **Migrations**, and the request ends with
**Mark version 1 as built** in the column on the right. The requester sees
none of them; they see the status, the conversation and, at the end, the
message they were sent. There are two exceptions: once a request has a
task, everyone who opens it sees **Tasks**, also before it is submitted,
and once it holds a draft of a pipeline, everyone sees **Pipeline drafts**.
A tenant admin or a developer sees **Pipeline drafts** from the start,
before the request is submitted.

## The Requests and Tasks tabs

[**Specs**](app:/specs) in the sidebar has three tabs.
[**Requests**](app:/work) and [**Tasks**](app:/work?list=tasks) are two
of them, each with the count of what is still open and a filter panel
above the list; the first, **Specs**, is described in [Specs](specs.md).

**Requests** groups the requests by who each is waiting for: **Waiting
for you**, **Waiting for someone else**, **Being built**, and **Built or
declined**, each with how many it holds. Each row says who asked, the
desired date, the status and its next step: check it, answer the
question, start building, how many of its tasks are done and whether
the assistant is working on one, that it was [sent
back](#confirming-what-was-built), or, once it is built, that the requester says
whether it works or that a release has to make it live.

The filter's **Whose** keeps **Mine** (what you asked for, build, or may
pick up as a tenant admin or a developer), **Everyone's** (the whole tenant) or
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
**Done**. A task opened here links to the request, system or alert it is
on. Its filter has the same fields except **Type**: **Whose** is
**Mine** (the tasks given to you and the assistant's tasks you added) or
**Everyone's**, **Search** also finds the task's request and system, and
**Due** takes the place of **Wanted by**. In its actions **New task**
opens the form that adds a task, as **Add a task** under the list does.
The sidebar has quick filters under the tabs, each with how many it leaves
within the other filters. On **Requests** they are **Waiting for me**,
**Open** and **Overdue** (the desired date has passed and the request is
still open), on **Tasks** **Open** (not done), **Overdue** and
**Waiting**. They set **Whose**, **State** and **Wanted by** or **Due**.
The first one is **All of mine**, or **All requests** or **All tasks**
while **Whose** is **Everyone's**.

The filter is kept when you switch tabs, except a **State** or **Type**
the other tab does not have.

## Check request

**Check request** shows the request section by section: the request itself,
**Landscape**, **Features**, **Technical details**, and **Documents and
examples**. Beside each, what Alternera already knows: whether each
system is in the registry and who owns it, which questions are
unanswered, which answers came from a mail, how many scenarios the
request adds, rewords and removes and how many of them are proven, which
files are attached. A tick is a fact that holds, an exclamation mark one
to check, an "i" a note.

You are asked only about the sections the request says something in.
The request itself is always one. **Landscape** is asked about when the
request has a system, a flow or a data row, and on a request that
changes a [spec](specs.md) only when its landscape differs from the
spec's. **Features** is asked about when the request changes a scenario,
**Technical details** when one of its questions is answered, and
**Documents and examples** when the request has a document. The count
beside **Check request** in the menu is over the sections asked about, and a
line under them names the ones left out and why.

**Looks right** marks a section checked. **Ask** sends your question to
the requester as a message in the request's
[conversation](conversation.md); the section stays **Asked** until you
check it. A section with a question still waiting keeps its place on
**Check request** until you check it, even when the request no longer says
anything there.

When you asked for the request yourself and also build it, there is
nothing to check off: **Check request** has no sections and no count, and
**Next step** has no step for them. That is so when the
request's builder is its requester. While it has no builder, it goes by
who moved it on: when only its requester approved, started or built it,
they are the one who builds it, and until anyone has, a requester who is
a tenant admin or a developer is taken to build it. Everyone who opens
the request sees the same.

What will be built is the request's flows, one row per thing Alternera
does. They are written and changed on [the request's
Landscape](requests.md), by you as by the requester: after the first
submit each change is a new version of the request.

## Plan

**Plan** is what comes before the drafts: the plan with its tasks, the
analysis it is made from, and the estimate, in that order. Only whoever
builds the request sees the tab.

**Analysis** says what you found: how the pipelines work today, what the
recorded traffic shows, and what is unclear. **The plan** says what changes
in which pipeline and what stays, what you agreed with the requester and
the owners, and a test for each scenario. Both are edited in place in
Markdown (see [Writing in Markdown](requests.md#writing-in-markdown)). The
plan's [tasks](#tasks) are under **Tasks**; a small request needs none, and
**No tasks needed** on **Next step** says so.

**The plan looks right** is a person's word on the plan and
its tasks together, and the page then says who reviewed it and when. Until
then the tasks stand under the plan with who does each, and a long analysis is
folded: its heading opens it. The button is under the plan and, while the plan is
open, on **Next step**. When
the plan is changed after that, a task is added, removed or
reworded (its steps too), or the next version is started, it is reviewed again. Ticking a task off, giving it to someone, its dates and
its time change nothing, nor does the task that Alternera adds itself when
the request changes after a build.

Nothing stops you from starting without a plan. **Skip**, at the right of
**Analyze**, **Make a plan**, **Create the tasks** and **Review the plan** on
**Next step**, goes on without that step, and **Skip to this** on **Start the
pipeline** passes over all that are left before it. A skipped step says
**(skipped)** and has **Bring back** until the pipeline is being changed. A
skip holds for the version being built: the next one asks for the steps
again. With no plan written there is nothing to review, so skipping the plan
skips its review. You can also create a draft under
[Pipeline drafts](#pipeline-drafts), and the steps you passed show as
skipped. The [assistant](#building-with-the-assistant) waits for the
review, unless you skipped it or tell it to go on without one.

The **Estimate** is optional: nothing asks for it and nothing waits for
it, not even **Approve**. It has three lengths: **In production in**
(how long until it runs in production), **Agent time** and **Your time**
(your review, the decisions and the release), each typed as a length
(**4 hours**, **1 week**, **2 months**; the usual ones are offered as
you type). **Save estimate** saves what you filled in; a field left
empty stays without a value. Lengths count working time: a day is 8
hours, a week 5 days, a month 20 days. Text that is no length is
refused under its field. Under the fields, what finished requests
against the same systems took, from their tasks.

Once given, the card says who estimated it and when, with the three
values, and everyone who opens the request sees a chip beside its
status: **In production in 5 working days**. Until the request is
built, **Change estimate** opens the same three fields with **Save**
and **Cancel**. Every change is kept: the chip then ends with the day it
was changed (**· changed 28 Dec**), a click on it opens **Result and
history** at the estimate's lines, and **History** there says who
estimated what, and for each change the new value and what it was. A
changed estimate asks nobody to approve again. The assistant's
`plan_request` writes the estimate the same way, with the same lines in
the history.

When the requester asked for an estimate before the build (**I need an
estimate before this is built** on [the request](requests.md#asking-for-an-estimate)),
the card says so instead of **Optional**, the **Next step** card asks
you to **Give an estimate** with **Open the plan**, and a gray chip
beside the status says **Estimate asked for** until you have. Once you
gave it, the requester accepts it there. The estimate's card says who you
wait for and, after it, who accepted it and when; the chip then ends
with **· accepted**. An estimate you change after that is accepted
again. None of this applies to a request you asked for yourself.

## Pipeline drafts

**Pipeline drafts** holds the request's drafts of the pipelines it will change. A
draft is a whole copy of a pipeline, kept with the request: you change
and test the copy while the pipeline stays as it is. Saving a draft
changes only the draft. Nothing in it is live, and no caller reaches it;
you can send a request through it yourself, with **Send request** on the
draft (**Send through** on a [private pipeline's](pipelines.md#live-saved-and-drafts-for-requests)), or [from your own API client](#calling-a-draft-from-outside).

**Create a draft** copies the pipeline as it is saved now,
whether or not that version is released. With several pipelines to choose
from, the button lists them. A request holds one draft per
pipeline, and only of a pipeline that it names on one of its flows under
**Landscape** or in an answer (**Flow to change**), or that is linked to it. One the assistant made for the
request is linked, and the assistant or the MCP tool `link_request` links
one you already have. A new integration has no pipeline to copy yet: see
[Start a pipeline](#start-a-pipeline). Drafts are started, changed and discarded by a tenant
admin or a developer, also before the request is submitted.

While you build the request, **Next step** has the same button: **Create a
draft of** every pipeline the request is about, with **Create draft**, which
also opens the draft. Those are the pipelines its answers name and those
linked to it, or, without any, those on its flows. When a draft is there and
nothing is saved in it, the card says **Change the draft**, with **Open the
draft**, once the request's tests are agreed on. It asks for no draft once the pipeline was saved after the building
started, or once every scenario is proven.

Each draft says which version of the pipeline it was copied from and
when, how many steps and settings it changes, and who saved it last.
**Up to date** means that the pipeline has not been saved since. **2
versions behind** means that it was saved twice since, and that the draft
does not have those changes. **Open the draft** opens it in the
[flow view](pipelines.md#live-saved-and-drafts-for-requests), where a
switcher beside the pipeline's name goes between the draft and what is
live. Tests written in a draft belong to the request: they
are not among the pipeline's own tests.

**History** in the open draft shows what the draft changes: each step
added, changed, moved or removed, the settings, and the same as **Text**.
It compares the draft with the version it was copied from. When the
pipeline was saved since, a line says so, with **Bring up to date**, and
those later changes are not mixed with the draft's. Below **Draft** are the
pipeline's saved versions: click one to look at it, or tick one and the
draft to compare them. A version is restored from the pipeline's own
[History](pipelines.md#history-in-the-flow), not from a draft.

**Make it live** saves the draft as the pipeline's new version, and
traffic runs its changes at once. With [release control](pipelines.md#releases)
on, the button is **Save into the pipeline**: traffic keeps running the
released version until the next release. It asks first. The tests written
in the draft move to the pipeline and run on it, and the draft is gone. A
scenario proven by one of them is proven again once that run passes. The
same button is on the draft itself, in the flow view.

A draft can also change the pipeline's [alert
rules](alerts.md#rules-in-a-requests-draft), on its **Alerts** view. The
request's page says how many it changes. They go live with the pipeline, and
only a tenant admin can make them live: a draft that changes rules is
refused to a developer where it would make them live at once.

If the draft renames a parameter that other pipelines use, the page names
those pipelines and nothing is saved. Change them first, or press the
button again to go on. Nothing happens either, and the page says why, when
someone has unsaved changes in the draft or saved it after you opened the
page.

While the draft is behind the pipeline the button is **Bring up to date**
instead. It opens a window that shows what comes in from the pipeline and
what stays as you made it in the draft. Where the same thing was changed
in both places, it shows the two beside each other, and you choose: **Use
the pipeline's**, **Keep the draft's** or, where the two changes fit
together, **Keep both**. Nothing is chosen for you, and you can't go on
until each one is. **Bring up to date** then changes the draft, never the
pipeline, and runs the draft's tests. If the pipeline is saved again while
you look, the window shows it as it is then, and you choose again.

The pipeline's own tests follow a step that the draft renamed. If the
step was changed or moved as well, they still name the old step: open
them and pick the new one.

**Discard** removes the draft with its changes and the tests written for
it, after asking.

A request that holds a draft can't be marked as built, because the
draft's changes are not in the pipeline yet. Put each draft into its
pipeline, or discard it, and then build the request. A
declined request keeps its drafts, but no other pipeline can be changed
for it.

### Start a pipeline

When none of the request's flows has a pipeline, **Next step** has **Start the
pipeline** before the drafts. **Start a pipeline** opens a dialog:

- **New pipeline** or **One that exists**.
- **For the flow**: the flow it runs, among those that have none.
- **Name** and **Host**, for a new one. The host is the one of the system the
  flow goes to when that system has one, and may be empty: the pipeline is then
  private, so it matches no traffic until you give it a host and turn
  **Private** off.

A new pipeline is created turned off, named on the flow and opened as the
request's draft, so no traffic runs it. The draft has it turned on: putting
the draft into the pipeline is what puts it in use. One that exists is named
on the flow and copied, and stays as it is.

When some of the request's flows have a pipeline and others none, the card offers
**Start a pipeline** beside the other steps, and waits for nothing. A request
that names a pipeline in an answer, or is linked to one, is about that one, so
it offers none. **Skip**
takes the step away when the request needs no pipeline.

### Calling a draft from outside

**Call it from outside**, under the drafts, lets you run them from an API
client, a script or an application under test. The call goes to the same
address as always, with one header more:

```
Alternera-Draft: <the token>
```

The call then runs the request's drafts together with the other pipelines as
last saved. A call without the header runs what is live, on the same
connection too. The pipelines that the draft calls, with a Call, Request or
Async step, run their drafts of the same request as well. **The systems the
steps call are the real ones.**

**Make a token** asks what it is for and how long it works: 7 days unless
you choose otherwise, 30 at most. The whole header is shown once, to copy.
You have one token per request; a new one ends the one before. A tenant
admin or a developer makes tokens, and a token works only while its owner is
one. With [release control](pipelines.md#releases) on, a token can instead
run the **Last saved version** of every pipeline.

A request that holds no draft any more, because each was put into its
pipeline or discarded, refuses its tokens: nothing runs, and the call does
not run what is live instead.

Where the call may go:

- **A reverse site** takes the header only where a tenant admin has switched
  on [**Accept draft calls**](reverse-proxy.md#accepting-draft-calls), and only
  from a client that signs in there.
- **The forward proxy** takes it from any client that signs in. For an
  `https://` address the proxy must decrypt the connection: in a tunnel that
  it passes on unread it can neither see the header nor take it out, so the
  token would reach the other side. Do not send it there.

A token works only together with a client's own sign-in, never alone, so
somebody who finds one can do nothing with it without a client's key too. Send
both: the client's key, token or certificate as always, and the
`Alternera-Draft` header beside it. A client that the site knows by its
[address](reverse-proxy.md#asking-clients-to-sign-in) alone counts as signed in.

The token opens nothing either:
a client that may not make the call without the token may not make it with it.
The [access settings](pipelines.md#who-may-run-a-pipeline) of the pipelines and
the APIs that are live decide first, and then the draft's own, so a draft can
be stricter than what is live and never looser. The same holds for the address a
draft's step sends the call on to: where the client may not call that address
live, the draft may not take it there. A pipeline that is limited by what the
body holds refuses such a client before the body is read, whatever it holds. To try looser access, release
it, or send the request [from the app](replay.md).

**Checks that are steps are the draft's own.** A Rate limit, a Throttle, a
script that checks a signature or a Respond step that answers `401` is part of
the flow: where the draft has changed or removed it, the call runs the draft's
version, also for a client that the live check would have stopped. Put a rule that must always hold in the site's sign-in, the access
settings or a [usage plan](usage-plans.md).

The header is taken out before a pipeline, a recording or the upstream sees
the call.

The answer says what ran: `Alternera-Ran: draft` and the request's reference
(the last eight characters of its id), or `Alternera-Ran: saved`. It also
carries `Cache-Control: private, no-store`, so that no cache keeps a draft's
answer for others.

A header that isn't accepted is never ignored, because the call would then
run live. It gets `403` with the text "The Alternera-Draft header was not
accepted. Nothing was run." The reason is in the monitor and not in the
answer: the token expired, was ended or is unknown, the client did not sign
in, or the site does not accept draft calls. Many wrong tokens from one address get `429`, with
`Retry-After`. A draft that can't be read, or that was discarded, gets
`503`.

In the [monitor](app:/monitor?monitor_tab=http) such a call is marked
**Draft of** and the request's reference. Search finds them with the
**Draft** field, by the reference or the request's whole id. They are always
recorded: where a pipeline or a pause would leave the call out, its head is
kept without the bodies. What a draft stores, caches, throttles and counts
in a circuit breaker is kept apart from live traffic. The client's usage
plan is shared, so draft calls count against it. No alert is raised or ended:
a **Raise an alert** step does nothing in a draft's run, and the alert rules
do not count its calls, whether live or changed in the draft.

**End** stops a token at once, also when the request holds no draft any more. All of a request's tokens end when it is
built or declined.

## Before you approve

On a submitted request **Next step** lists what approval waits for:

1. **Check the request**: every section **Check request** asks about is
   checked, and no question waits for an answer. It is not there when you
   asked for the request yourself.
2. **Write down the flows**, on **Landscape**.
3. **Accept the estimate**, when the requester asked for one before the
   build.
4. The yes of everyone who decides about a system the request names (their
   part on the system is **Decides**, see [People](people.md)).
5. **Approve the request**.

The step that is open has a button to where it is done. **Approve** comes
when the others are done. A yes and the estimate can take days, so their
buttons are there before their turn.

For each missing yes, **Ask** puts the question in that person's
conversation, and **Record their yes** keeps a yes they gave elsewhere,
with where they gave it. When a yes cannot be had in time, a tenant admin
or a developer may **Approve without the yes** by giving the reason: the reason stays on
the request and each owner whose yes is missing is told in their
conversation. A system set to **Nothing is built without a yes** (on its
[page](systems.md)) takes no reason: its owner's yes is required.
A client does both over [MCP](mcp.md): `plan_request` records yeses
given elsewhere (`yeses`, each with its system and a note), and
`change_request_status` to approved takes the reason as `without_yes`.
The assistant may do neither.

Link each flow to its pipeline in the **Pipeline** column on
**Landscape**, or [start it](#start-a-pipeline) from **Next step**: the
picture draws the flow solid, and the flow says [how far it has
come](specs.md#how-far-a-flow-has-come).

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
- **Pipeline changes**: the pipeline revisions saved for the task (see
  [Pipeline changes](#pipeline-changes)).
- Beside them: who does it, the due date, **Priority**, **Estimate**
  (minutes or hours, such as `90` or `1 h 30 min`), the time spent, the
  version it is for, the tasks it **Waits on**, and the tasks waiting on
  it under **Blocks**.

Who may change a task (its creator, the person it is given to, a tenant
admin, a developer, anyone on a task given to the assistant) changes these as they
type; everyone else reads them and comments.

Once the request is approved, the **Time** card in the right-hand column
shows the agent time used against the estimate, and people's time.

## Pipeline changes

A pipeline save is linked to the task it was made for, so a task and its
request show which pipeline revisions came of them, and the pipeline's
[History](pipelines.md#history-in-the-flow) shows which task each
revision was for.

- **Which task a save goes to.** An assistant's save goes to the task it
  started in that conversation. A person's goes to their one **Working**
  task; with several, to the one whose request has a flow that runs the
  pipeline. A save with no such task, or with two that both run it, is
  not linked. A save that changed nothing takes no revision and links
  nothing.
- **On the task.** **Pipeline changes** lists each pipeline with the
  revisions made for it, as the revision before the first and the last
  (`3 → 5`), or **Created** when the task's first save made the
  pipeline, and when the last of them was saved. A task that brings
  what was built up to a version of the request says **For version 3**
  beside its title. The name opens the pipeline as it is now; **Compare** opens
  its History with those two revisions compared, the task's whole
  change (**Open** when the task created the pipeline: its History).
- **On the request.** The **Pipeline changes** tab, under History, lists
  the revisions of all the request's tasks, grouped by the
  version they went into: **Version 2** holds those saved before version
  2 was built, and **Since the last build** (or **Not built yet**) those
  saved after.
- **Fixing a link.** A tenant admin or a developer links a missed
  revision from the task (**Add a pipeline change**: the pipeline and its
  first and last
  revision; **Cancel** closes the form) or from the pipeline's History (**Link to a task**), and
  takes a wrong one away there with **×**. A link made by hand says
  **Linked by hand** on the task and who made it in History. Revisions
  saved before links were kept are not linked by guesswork.

## Build

What the request should do is written as scenarios under
[Features](requests.md#features) on its page: the scenarios it adds to
its spec, rewords there and removes. The builder says what proves each
one there, by naming tests of the pipelines linked to the request, or in
a note when no test can.

From the moment the request is approved, **Next step**, first in the
column on the right, lists the steps of the build in order:

1. **Start building**
2. **Analyze**
3. **Make a plan**
4. **Create the tasks**
5. **Review the plan**
6. **Create a draft of** the pipelines to change, or **Start the pipeline**
   when there is none yet
7. **Write the tests**
8. **Agree that the tests are right**
9. **Change the draft**
10. **Make the tests pass**

The tests come before the change, so they say what the request asks for and
not what was built. They are written in the draft while it is still a copy
of the pipeline, and most of them fail then: such a scenario says **Fails until
the draft is changed**, in grey, which is as it should be. A test of
something that must stay as it is, such as a call that is not repeated,
passes from the start. Nothing holds you to the order: you can change a draft
first, and the steps then show what is done and what is not.

When the pipeline was changed without a draft, the ninth step reads
**Change the pipeline**. While tests are to be written, run or put right,
the card has a button to each draft's **Tests** tab. Two things there are
easy to miss:

- A test is saved with what it expects, and the editor takes that from a
  run. For a test written before the change, take the run's result and then
  edit it to what the scenario says.
- The request counts the result that is stored with the draft: saving the
  draft stores one, and **Run and save** does without a change. The tab also
  shows runs that are not stored, so the draft can say Passed while the
  request still says Failing.

Name each test on its scenario afterwards: the pencil on the scenario under
**Features**, **Tests that prove it**.

A step that does not apply is not listed: a request without scenarios has
no test steps. Steps that are done have a tick, and three or more of them
at the top fold into one line, such as **4 done**. One step is open, with
what to do and its button: your own first one, else the first one that waits
for someone else, with who that is ("Eva reads 2 tests and says whether they
are right."). A scenario it names opens under Features.

The tasks are the work itself, so they are no step of their own: tick them
off as you go. When the rest is done the drafts are put into their
pipelines, and you mark the version as built (without release control this is the
stage **Go live**). Tasks that are
still open then are listed first, as **Finish the tasks (2 left)**. They, and on a
rebuild **Bring the rest up to date**, hold nothing up.
A request that changes no pipeline can also be marked as built at any time from
its **Actions** menu.

### Building with the assistant

Ask the [assistant](assistant.md) on the request's page to start building. It
follows the same steps, and stops at those that are a person's:

- It asks you before it submits a request and before it starts building an
  approved one. Every other change of status is yours.
- It writes the analysis, the plan and the tasks in one go, links every
  pipeline the plan changes, so that **Next step** names them all, and stops
  for you to review them. When something has to be cleared up first, it asks in the
  request's **Conversation** and stops before the plan.
- After your review it starts the request's drafts, writes the
  tests in them, names the tests on the scenarios, and says which fail as
  expected. Then it stops, because only a person says that a test is right.
- When the tests are agreed on, it changes the drafts until they pass, and
  ticks its tasks off along the way. It can't change a draft before that,
  unless you tell it to go on, and then it asks you each time.

What it changes for a request goes into the request's drafts. It does not
change the pipeline itself, or the unsaved edits in an open editor, unless you
ask for that in a message, and then the question that asks for your permission
says that the pipeline itself is saved. It asks each time before it discards a
draft, makes or deletes a pipeline, or makes or activates a release, also when
you let it [run such steps without asking](assistant.md#running-them-without-asking).
It does not put a draft into its pipeline.

**Ask for the 2 tests first** asks the assistant to write the tests that
are missing, from what each scenario says, to run them and to name them
on the scenarios, or to say in a scenario's note why no test can prove
it. It is there from the moment the request is approved, so the tests
can be written before the pipeline is. Such a test fails until the
pipeline does what it checks.

### Agree that the tests are right

A test that passes proves little if it checks the wrong thing. So a
person says that each scenario's test is right: that it checks what the
scenario says, not that it passes. That is best done before the draft is
changed, and it holds when the draft changes, for as long as the test and the
scenario stay the same. **Next step** says when some wait for you: **Read them** opens
each one under Features, with what its test sends and checks. Press
**This test is right**, or **I have seen the note** when the scenario
has a note in place of a test. **Ask about it** takes you to the
conversation instead.

Whose word it is:

- When someone else builds the request, it is the requester's. A tenant
  admin who does not build it may say it for them.
- When you build what you asked for yourself, it is yours, and one button
  on **Next step** agrees on all of them at once. A test that changed
  since you agreed on it is left out: read it first.
- When the requester has no login here that opens requests, such as a
  guest, it is the builder's.
- When the builder is the only tenant admin, nobody else can speak for a
  requester who is away. The builder may then agree in the requester's
  place, after a question that says so, and the scenario and the history
  read "agreed by …, who builds it, in place of …".

An API key and the assistant can't agree on a test.

The scenario shows who agreed and when. When the test then changes in
what it sends, checks or answers with, is turned off, or the scenario is
reworded or given another test, it says **Test changed since it was
agreed** and counts as not proven until it is agreed on again. A new
name, a step renamed in the pipeline and the test's move from the draft
into the pipeline change nothing. Put back as it was, it is agreed on
again.

**Mark version 1 as built** opens a dialog: what it writes into the spec ("4
new scenarios and 1 new wording into Sales quotations"), how far the
scenarios are proven, and the message to the requester. Write the
message in the same editor as the request's answers (headings, lists,
bold and links), or **Draft it with the assistant**: it writes the
message into the field, for you to read and change. What the field holds
is kept on the request until it is sent, so it is still there after a
reload. **Mark as built and send** then does it all at once: the
request is built as of the version it is on, its scenarios and its
landscape are written into the spec, whose History says this request
did it, and the message goes into the request's conversation. If the
build is refused, no message is sent. The notice says
what landed there. The dialog closes on ×, **Cancel** or Escape, and
nothing is sent.

The build waits until every scenario the request adds or rewords is
proven: its tests are agreed on and pass as they are now, or a person has
seen its note. A scenario with an open question is not proven. Until then
the button is not there, and a status change over the API or MCP is
refused too. A scenario that sits under no feature also stops the build:
the card says how many to place first. A request that was already approved
when this rule came is built once more without it, and its card counts
the proven scenarios beside the button; the rule holds from its next
version. Marking a request as built is a tenant admin's and a
developer's.

When a built request [changes](requests.md#when-a-request-changes), the
change says **Not built yet**, and the builder gets one task,
**Bring … up to date**, in **Waiting for you** on the Requests tab. A
request with no builder gives the task to whoever built it.
**What was built** on **Result and history** lists each linked object
with how far the request had got when it was built; **It is up to
date** marks one caught up, and the task is done once every one is.
Finishing the task yourself marks every object up to date at once. A
coming change gives the builder a task two weeks before its day.
Building again makes version 2 and writes only what changed since.

### Confirming what was built

When someone else built the request than the one who asked for it, the
**Next step** card of a built request asks the requester **Does it work
as asked?** With release control this comes before **Go live**, and the card names
the environment to try it in, when one already runs it. A tenant admin may answer for
the requester. Everyone else reads that the requester does this.

**Works as asked** records their word, with the day, for the version that was built.
It is not a status and is listed in the request's **History**. It holds nothing up:
**Activate** on the [Releases](pipelines.md#releases) screen, and promoting a pipeline to
Live, say which requests nobody has confirmed yet, and still go on.

**It doesn't work** opens a box in the card. Write what doesn't work, or what should
change, and press **Send back to Build**. **Open in Conversation** takes the text to
the editor in the **Conversation** instead, for a table, a list or bold text; the
editor has the choice **Doesn't work** while the request waits for the answer. Either way:

- The request goes back to **Build**.
- The message is in the **Conversation**, marked **Doesn't work**, and the builder is
  mailed it as they chose for conversations.
- **Next step** shows its first lines to the builder until the next version is built.

When that is built, the requester is asked again. A later build is confirmed anew: the word given
for version 1 does not count for version 2. A request whose requester
built it themselves is not confirmed at all.

## Tasks on a system and a person

A [system's page](systems.md) has a **Tasks** tab with the work set on the
system itself, such as naming an owner or renewing a certificate, and the
tasks of the requests that name it.
A [person's page](people.md) has a **Tasks** tab with what is given to
them, wherever it comes from.

## The assistant and the API

The MCP tools `list_tasks`, `add_task`, `update_task`, `start_task`,
`finish_task`, `list_pipeline_changes`, `link_pipeline_change`,
`unlink_pipeline_change` and `plan_request` do the same from the assistant or a
client: see [MCP](mcp.md). `plan_request` also sets the scenarios a
request changes and the tests that prove each, so an assistant given the
task of writing tests records which test proves which scenario.
