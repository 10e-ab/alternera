---
title: Pipelines
section: Traffic control
order: 10
summary: Match requests by host and conditions, then run plugin steps before and after the response is made, nest pipelines around each other, answer locally, catch failures or call another pipeline.
verified: "0.1.0"
---

A **pipeline** pairs a host pattern and a set of conditions with its
**steps**, in three sections plus **On error**: **Before** runs on the
request, **Implementation** says where the response comes from (a
**Continue** or **Upstream** step, or the pipeline's own steps, which
make the response), **After** runs on the response, and **On error**
runs when a step fails or the upstream cannot be reached
([the sections](#the-sections)). Matched pipelines nest around each
other ([how pipelines nest](#how-pipelines-nest)). Each step is run by
a **plugin**: **Rewrite** changes the head of the request or of the response (headers, and on the
request path, query, host and protocol), **Transform** changes the body
of the request or of the response, **Script** runs a Lua script on the
body, **Configuration** replaces or adds to tenant settings for the
matched requests, **Authorize** sends the request with an
[auth profile's](variables-and-auth-profiles.md#auth-profiles) token,
**Respond** answers the request itself, **Fail** stops with an
error of your naming, **Call pipeline** runs another pipeline, and
**Request** calls a service through the forward side. Steps
can be grouped: a **choice** runs one of several branches, a **try**
catches the failures of the steps it holds ([choice and try](#choice-and-try)).
For a canned answer matched on the request, a
[mock](mocks.md#mock-responses) is still the simpler tool. Pipelines are evaluated before mock and
spy matching, but matching uses the address the client asked for: a
rewritten host, path, query or URL does not change what a mock or spy
sees, while headers a pipeline adds or changes (other than `Host`) do.
On the way back the After steps run on whatever answered: the
upstream, or a mock in its place
([pipelines and a mock's answer](mocks.md#pipelines-and-a-mocks-answer)).
They run before a spy checks the response, so a spy's response
assertions see the response the client receives.

## Walkthrough: add a header for one host

1. Open [**New Pipeline**](app:/pipelines/new). Give it a **Name** and
   the **Host Pattern** `api.example.com`.
2. A new pipeline's **Implementation** starts as **Upstream**, since
   `api.example.com` goes through the forward proxy. In **Before**, pick
   **Rewrite** from **Add step...**. In the step, pick **Header
   Manipulation** from **Add rewrite...** and under **Add headers** press
   **Add**, then type `X-Env` as the name and `staging` as the value.
3. **Save**, then expand the pipeline in the
   [list](app:/pipelines?pipelines_tab=pipelines) and check that
   the request-side step `rewrite-1` shows the header.
4. On a tenant with a compiled version active, compile and activate a
   new version; interpreted tenants pick the pipeline up on the next
   request ([compilation status](#compilation-status)).
5. Press **Match tester** and **Check match**: **Request Changes** should
   read `Headers added: X-Env` ([the match tester](#the-match-tester)).
   The tester runs in the tenant's current mode, which is why it comes
   after the compile.
6. Send a real request through the proxy. The exchange's badge in the
   **Pipelines** column of the monitor's
   [HTTP](app:/monitor?monitor_tab=http) tab opens the run, which is also
   listed under [Executions](#executions).

## Pipelines and steps

A pipeline is stored as its match — **Host Pattern**, conditions,
**Priority**, **Enabled**, labels and a description — its **Deadline**
(`deadline_ms`), its `before`, `implementation` and `after` sections
and its `on_error`. Each step names its plugin by the plugin id, holds
that plugin's settings, has a step id and may have a description:

```json
{"before": [{"id": "rewrite-1", "description": "Tag staging traffic", "plugin": "rewrite", "settings": {"rewrites": [{"type": "headers", "add": {"X-Env": "staging"}}]}}],
 "implementation": [{"id": "continue", "plugin": "continue"}],
 "after": [],
 "on_error": []}
```

The steps of a section run in list order, and each sees the message as
the steps before it left it. A pipeline whose Implementation is only a
Continue and whose other sections are empty matches requests and
changes nothing.

| Plugin        | Plugin id       | What it does                                                    | Gate                   |
|---------------|-----------------|-----------------------------------------------------------------|------------------------|
| Rewrite       | `rewrite`       | Changes the head of the request before it is forwarded, or of the response before it is returned | none |
| Transform     | `transform`     | Changes the body of the request before it is forwarded, or of the response before it is returned | none |
| Script        | `script`        | Runs a Lua script on the body as a string, JSON or any other, and sends on the string it returns | none |
| Configuration | `configuration` | Replaces the tenant's retry policy, read timeout, upstream protocol, spool threshold, large-body recording, recording or response decompression, or adds to its redaction, for the requests the pipeline matches | `configuration_plugin` |
| Respond       | `respond`       | Answers the request with a status, headers and a body of its own; the upstream is not asked, or its response is replaced | none |
| Fail          | `fail`          | Stops its side with an error of the type and message you give, for a try or On error to handle | none |
| Call pipeline | `call`          | Runs another pipeline's Before, own Implementation steps and After on the current exchange, with inputs, and gives its result | none |
| Return        | `return`        | Ends a called pipeline's steps with the result its Call step gets | none |
| Continue      | `continue`      | An Implementation: the next matched pipeline runs, then the upstream; After runs on the response that comes back | none |
| Upstream      | `upstream`      | An Implementation that calls the site's upstream now, skipping inner pipelines; After runs on its response | none |

A plugin checks its settings on every save, in the editor, over the
JSON:API, through the MCP tools and on import; a step it refuses is
named by its section and step id ("before step rewrite-2: …") and
the pipeline is not saved. What happens when a step fails while a
request is processed is the step's [error policy](#when-a-step-fails).

### Step ids

A step's `id`, its step id, tells it apart from the pipeline's other
steps in the editor, the pipelines list, the
[executions](#step-outcomes) and the logs. It is not the plugin id, which
is the step's `plugin`. A step id is optional when you save: in the
editor, over the JSON:API, through the MCP tools and on import. It is
lowercase letters, digits and `-`, starting with a letter or digit, such
as `strip-password`, at most 64 characters, and is used by one node of
the pipeline only, across the sections and On error and inside choices
and tries; any other is refused with "on_error step on_error/0: id
"tag" is already used by before step before/0" and the pipeline
is not saved. A step without an id is named by its path in such
messages: its section, its position and, inside a container, the branch
or list it is in (`after/2/branch:0/1`).

A step saved without a step id gets one: its plugin id and the smallest
number no node of the pipeline uses with it yet, counted per plugin —
`rewrite-1`, `transform-1`, `transform-2`; a choice gets `choice-1`, a
try `try-1`. A step keeps its step id after that: moving it, into a
container or into On error included, does not change it, and a step
sent back without its step id, its plugin and settings unchanged, keeps
the one it had. Pipelines saved before steps had ids were given theirs
in step order by the same rule, and an export made before then imports
with the same step ids.

A step's `description` is optional free text that says what the step is
for, at most 500 characters; it may run over several lines, and holds no
other control characters ("before step rewrite-1: description …"
otherwise). Several
steps may have the same one. It is shown in the editor, in the editor's
preview and in the pipelines list, travels with an export, and is not
recorded on executions. Changing a step's id or description does not
change the step: a step whose plugin is not licensed can still be given
another of either.

### Disabling a step

A step can be switched off without removing it: `"enabled": false` on
the step, or the switch next to the step's trash can in the editor. A disabled step
does not run on traffic or in the editor's preview, changes nothing, and
does not make the proxy hold a body for it; its executions list it with
the outcome `disabled`. A pipeline whose steps are all disabled still
matches requests and records executions. Its settings are still checked
on save, so it can be switched back on as it is. `enabled` is `true` or
`false` ("before step rewrite-1: enabled must be true or false"
otherwise); a disabled
step is stored with `"enabled": false` and an enabled one without the
key. Like the id and description, switching a step on or off does not
change it: a step whose plugin is not licensed or not installed can be
disabled or enabled again. A choice or a try can be disabled the same
way: nothing in it runs. A disabled Continue or Upstream step is no
pivot: the Implementation then counts as own steps, and with nothing
else in it, it makes no response.

## Drafts and saving

The editor keeps what you change as a draft of the pipeline, on the
server, from the first change on. Close the tab, lose the connection or
come back the next day: [**Pipelines**](app:/pipelines) marks the
pipeline **Draft**, with who changed it last when you point at the badge,
and opening it shows the editor as you left it, with the note "Unsaved
changes are kept as a draft until you save or discard them". Nothing in
a draft reaches traffic: the proxy runs the saved pipeline until you save.

- **Save** saves the draft as the pipeline's new version and keeps the
  editor open, so you can go on editing. A new pipeline is created and
  the editor stays open on it, as on any saved pipeline; **Close** then
  goes back to where you came from.
- **Close** returns to the list. When the draft has unsaved changes it
  asks first, and so do the ✕ and Esc: **Keep editing**, **Discard and
  close** (the changes are dropped for everyone in the draft), **Close and
  keep the draft** (the changes wait in the draft, with the **Draft** badge
  on the list), or **Save and close**. A new pipeline that was never saved
  has no draft to come back to: the editor says "Not saved yet: Save
  creates the pipeline", and closing it offers only to keep editing,
  discard it or save it.
- **Discard draft**, on the "Unsaved changes" line in the editor, and
  **Discard**, beside the **Draft** badge in the list, drop the unsaved
  changes, for everyone in the draft, and leave the saved pipeline as it
  was; both ask once more before they do. In a new pipeline that was
  never saved, discarding closes the editor.

A draft is never thrown away on its own. Deleting the pipeline deletes
its draft. A new pipeline that was never created has no draft to come
back to once its editor is closed.

If the pipeline is saved somewhere else while you edit it (an import, an
assistant using the MCP tools, the JSON:API, a version restore), the
editor says so at once, under **Saved outside this editor**, with who
saved it and when (an assistant's save names its API key). Update is refused until you choose (each asks once
more before it acts):

- **Take theirs** drops your unsaved changes and loads the pipeline as it
  is saved now.
- **Overwrite** saves your version over it. The other version stays in
  the pipeline's history.

A step id the save would refuse, one that is not a slug or that another
step already has, is shown under the field as you type and keeps Update
from saving until you correct it.

## Editing together

Several people, and assistants using the MCP tools, can have one pipeline
open at the same time. They all edit the same draft, and each change
shows in everyone's editor as it is made, without a reload.

- **Who is here.** The editor's heading shows a chip for each person in
  the pipeline, an assistant with a robot icon and the name of its API
  key. Someone who only watches is shown dimmed. With several instances
  of the proxy behind a load balancer, someone on another instance shows
  too, marked "on another instance" when you point at the chip, and may
  appear up to half a minute late.
- **Where they are.** A step shows, in its heading and in each person's
  colour, everyone who is working on it, from the moment they click
  anywhere in the step.
- **Pointers and cursors.** Each person's mouse pointer moves over your
  editor as a coloured arrow with their name, on the same spot of the
  same step whatever the size of your window. In the field they type in,
  a cursor in their colour, with their name, shows where they are in the
  text, including in a Script step's code.
- **Who is typing.** A field shows who is in it, and "is typing…" while
  someone is changing it. Nothing is locked: everyone can type in any
  field, and when two people change the same field the later change
  wins. A step's settings count as one field, and so does each
  condition. A field you are in shows someone else's change to it as it
  comes, as long as you have not typed there yourself, and typing in
  another field never sends the old text back.
- **What someone just changed.** A field, condition or step someone
  else changes rings for a moment, labelled "<name> changed this". An
  assistant's changes also show as a notification, "<name> changed the
  description, the settings of tag", with **Show**, which takes you to
  the first of them; changes that follow within a few seconds join the
  same notification. When an assistant says what it is about to do
  before a longer change (rewriting a script, translating a body), a
  notification "<name> is working on …" stays until its change lands,
  and its chip sits on that place meanwhile.
- **What an assistant changed, until you have seen it.** Where an
  assistant changed something, its own chip (in the step's heading, or on
  the field) becomes "<name> changed" with a robot, and pulses for a few
  seconds after the change. It stays until you have looked: click it for
  what the place was and is now, and **Seen** to put the chip back to
  normal (your browser remembers it). A newer change by the assistant to
  the same place marks it again, and saving the draft clears every mark.
- **Where people are, at a glance.** Everyone else in the draft, people
  and assistants, is listed in the editor's heading, which stays in view
  while you scroll; you are not, so an empty heading means you are alone. A chip
  pulses briefly when its person or assistant joins, and a chip's dot
  pings while they are active (moving the pointer, typing, changing
  something) and goes still a few seconds after. A step's
  heading names who is in it; the lines inside a step (Id & description,
  Configuration, Advanced) show a coloured dot per person, the name when
  you point at it.
- **Collapsed parts.** A collapsed section, step, Choice or Try still
  shows, on its heading, who is working inside it, and for a few
  seconds what someone just did there ("Bob added a step"). Inside a
  step, the headings **Id & description**, **Advanced** and the
  settings' own heading show who is in a field under them, open or
  closed, and so does each branch of a Choice and each catch of a Try.
  Where several people are in one place, the first shows by name and the
  rest as "+2"; point at it for all the names.
- **Changes in this draft.** Above the Activity panel, a list of what the
  draft changes compared with the saved pipeline: each pipeline field,
  label and condition, and each step added, removed, moved, renamed or
  changed (a step's settings one by one), with the old and new value and
  who made the change. It empties when the pipeline is saved. Its
  heading collapses the list; the browser remembers that, for the test
  editor's list too.
- **Activity.** The **Activity** panel lists the changes to the draft,
  who made them and when, and the saves, also when the pipeline was
  saved somewhere else. Repeated changes to the same thing by the same
  person are one line with a count, and the newest eight show until you
  ask for all. It shows what changed and where, never a value. Like
  Changes in this draft, it collapses from its heading.

When two people change the same field at the same moment, the later
change wins, and the Activity panel shows both. Watch for "is typing…"
on a field before you change it. A change to a step that
someone else has just removed is refused and shown on the step.

Without the licence for collaborative editing, one person edits a
pipeline at a time. Anyone else who opens it is told who is editing and
watches: they see the draft and every change live, but cannot change
anything, and the editor shows no **Save** for them. When the
editor leaves, **Start editing** lets the watcher take over. The draft, the Activity panel and the notice of a save made
elsewhere work the same with or without the licence.

Members who may not change pipelines always watch.

An assistant using the MCP tools can join the draft too. It shows by the
name of its API key, with a robot icon, its changes appear as anyone's
do, and it saves as any editor does. It does not count against the
one-editor limit: one person and their assistants can edit together
without the licence.

## When someone else changes a pipeline

The [**Pipelines**](app:/pipelines?pipelines_tab=pipelines) list follows
the tenant's pipelines while it is open. When a pipeline is created,
saved or deleted anywhere else (another member, an assistant using the
MCP tools, the JSON:API, an import, a version restore), the list reloads
the page you are on, with its sort, filters, grouping and page kept, and
shows what changed. Writes that come close together are gathered into
one reload, which follows within a second.

- **A changed row on the page** pulses once and keeps an amber dot
  beside its name. Point at the dot for who and how long ago: "Changed
  by Bo · 12 s ago", "Created by Bo · just now", "Changed by you
  (assistant)" for your own assistant, "Changed by you (another tab)"
  for a save of yours from another tab, "Changed by the system" when no
  person is behind it. The dot goes when the pointer leaves it, and
  after five minutes on its own.
- **In the tree**, a changed pipeline inside a collapsed group pulses the
  deepest group you can see; expand it to find the dot.
- **Changes the page does not show** (on another page, or filtered out)
  are counted in a chip above the list, "2 changed — not on this page".
  Click it for the list of them, newest first: the name, who and when,
  and a link that opens the pipeline in the editor. A deleted pipeline is
  listed struck through, without a link. A pipeline changed twice counts
  once. The chip's ✕ dismisses it, and a change of page, sort, filter,
  grouping or view starts it afresh.
- **A deleted pipeline you could see** leaves the list, and a
  notification says who deleted it ("Bo deleted 'orders'", or "Bo
  deleted 3 pipelines"). It is shown only on the open list: nothing is
  kept, and nobody on another page is told.
- **Many changes at once.** More than 20 pipelines in one go (an import,
  a group action) reload the list once and show a single notification,
  "300 pipelines changed by Bo", instead of marking each row.

What you do on the page yourself is not marked there: toggling,
deleting, the group actions and saving in the editor opened from the
list. Your other tabs mark it, as "you (another tab)". While the
**Executions** tab is shown the list waits, and catches up when you go
back to it. The pulse respects the operating system's reduced-motion
setting: the row is outlined instead.

## The sections

A pipeline's steps are in three sections, top to bottom, plus **On
error**:

- **Before** (`before`) runs on what the client sent, before the
  response is made. Its steps read and write the request and the
  [variables](#sources-targets-and-variables). A Configuration step
  stands here, or among the Implementation's own steps.
- **Implementation** (`implementation`) says where the response comes
  from: one **Continue** or **Upstream** step, or the pipeline's own
  steps, which make the response
  ([an implementation of its own](#an-implementation-of-its-own)).
  Never both.
- **After** (`after`) runs on the response, whichever made it: the
  upstream's, a [mock](mocks.md#pipelines-and-a-mocks-answer)'s, an
  inner pipeline's answer, or this pipeline's own Implementation. Its
  steps read the whole exchange and write the response and the
  variables.
- **On error** runs when an error reaches the pipeline that no
  [try](#choice-and-try) caught: a step that failed, or an upstream that
  could not be reached ([On error](#on-error)).

Continue and Upstream are the two **pivot** steps; neither has
settings:

- **Continue** (`{"plugin": "continue"}`) runs the next matched pipeline,
  then whatever is behind it: the upstream, or the proxy's own 404 on a
  [site with no upstream](reverse-proxy.md#a-site-with-no-upstream).
  After runs on the response that comes back.
- **Upstream** (`{"plugin": "upstream"}`) calls the site's upstream now,
  with the request as Before left it, and After runs on its response.
  Inner pipelines do not run: the matched pipelines end at this one. A
  save refuses it when the pipeline's host reaches only sites with no
  upstream; a site that loses its upstream later makes the step fail
  with `no_upstream`, which [On error](#on-error) can answer.

The section is a step's side: a step stores no direction, and moving a
step from Before to After in the editor makes it a response step. A
Rewrite, Transform or Script step works on its side's message; a step in
**On error** works on the side the error happened on. A step that writes
the response (a Response body, Response status or Response headers
target) stands in After or among the Implementation's own steps, never
in Before.

A pivot is the Implementation's only node, or the only step of a
**try** that is the Implementation's only node. A save refuses a pivot
in Before, in After, in On error, in a choice branch, in a catch or
beside another step in a try, naming the step ("before step next:
Continue stands only in Implementation, alone (or alone in a Try)"),
and refuses own steps beside a pivot ("implementation step rewrite-1:
Implementation holds either Continue continue or its own steps, not
both: move this node to Before or After"). A try around the pivot
catches what fails behind it: in an inner pipeline, at the upstream, or
in their After steps ([On error](#on-error)).

Within a section a step runs in the head phase, before any body is read,
unless it needs the body: a body step (a Transform body action, a Script
that reads the body) runs once the body is in, after every head step of
the section. A Respond or Fail step runs where the steps before it are:
after a body step (or a Call step, which counts as one) it waits for the
body too. It still answers or fails when there is no body to wait for: a
request without one, a `204` or another response without a body; only
the body steps before it are skipped. When the proxy cannot hold the
body (body transformations off, over the cap), the body step before it
fails first, unless the pipeline's Over the limit is Bypass: then the
body steps are skipped and it still runs
([When the body cannot be held](#when-the-body-cannot-be-held)). A Respond or Fail in Before
answers at once: this pipeline's Implementation and After do not run,
and the After steps of the outer pipelines do.

### An implementation of its own

An Implementation of the pipeline's own steps is a plain service: its
steps make the response and nothing is forwarded, not even on a site
with an upstream, and no inner pipeline runs. The response is what its
steps write to **Response body**, **Response status** and **Response
headers**. A [Script](#the-script-plugin) writes what it returns there
by default (with its content type); one whose To list is empty
(`"targets": []`) writes nothing and keeps its outputs for the steps
after it. A [Request](#as-the-response) or a
[Call pipeline](#inputs-and-the-result) step writes there only through
its To rows: with none it keeps its outputs for the steps after it. The
status is `200` when no step set one. An
Implementation whose steps wrote nothing fails with `no_response`, which
[On error](#on-error) can answer; the editor notes, and a save warns,
when no step of the Implementation can make a response. The response is
served as a pipeline answer (`answered_by: pipeline`, the upstream not
called). This pipeline's After runs on it, also when a Respond among
the Implementation's steps made it, then the After steps of the
pipelines outside it. When a step of the Implementation reads the request body,
the body is read first.

### Pipelines saved before the sections

Pipelines once had two lists, On receive and On send, and a **Continue
Processing** switch. The upgrade wrote each one's lists into the
sections and its pivot into Implementation:

| Before the upgrade | Before | Implementation | After |
|--------------------|--------|----------------|-------|
| Continue Processing on | On receive | **Continue** | On send |
| Continue Processing off, on a site with an upstream (or the forward proxy) | On receive | **Upstream** | On send |
| Continue Processing off, on a site with no upstream | (empty) | On receive, its own steps | On send |

A pipeline that another pipeline calls needs no row of its own: a
[Call](#the-call-pipeline-plugin) skips the called pipeline's Continue
or Upstream, which is what a call did with the old lists.

So no stored pipeline changed what it does, with two exceptions: the
After steps of matched pipelines now run inner first
([how pipelines nest](#how-pipelines-nest)), and an On error that does
not answer passes the error on ([On error](#on-error)). A pipeline on a
site with no upstream whose steps answered only some requests now fails
the others with `no_response` instead of the proxy's 404; add a Respond
for them, or replace its Implementation with Continue. An export made
before the sections imports the same way, and the import's check says
which pipelines it converted and by which row.
Pipelines saved before On receive and On send had a direction on each
step: their request steps went to On receive and their response steps
to On send, in their order, and each kept **On failure: Go on**, so
they behave as they did ([when a step fails](#when-a-step-fails)).

## Choice and try

Two kinds of node group steps inside a section or On error, and may hold each other.

A **choice** runs one of its branches. Each branch has **When**
conditions and steps, and, behind its own **Id & description** toggle,
an optional id (a [slug](#step-ids) no other branch of the choice has,
shown after "Branch N") and description; the first branch whose
conditions all hold runs, or else the **Otherwise** steps, when there
are any, or else nothing. A new branch starts with no condition: pick
one from **Add condition...**. In the editor a branch's conditions sit
in a framed **When** box and its steps under **Then run** below it (a
catch's under **Run**). The branches and **Otherwise** sit under the
choice's **Configuration** toggle, and each branch and **Otherwise**
folds on its own chevron to a line that counts what it holds.
The steps after the choice run either way. Branch conditions are the
pipeline's [conditions](#conditions) without the body ones (read a body
value into a variable with a body step and branch on the variable),
plus six of their own. A **Request
Headers** condition reads the request's headers on either side and in
On error too; to branch on what came back, use **Response Header**.

| Condition | Holds when | Example |
|-----------|-----------|---------|
| Variable | a [variable](#sources-targets-and-variables), or with a **Path** a value inside it, `equals`, `not_equals`, `contains` or matches (`regex`) a value, `exists`, or is there and `not_empty` (not `""`, `[]` or `{}`); one that is not text is compared as its JSON | `{"type": "var", "name": "order", "path": "customer.tier", "operator": "equals", "value": "gold"}` |
| Step output | an earlier step's [output](#step-outputs), with a **Key** (a header, a named output) or a **Path** inside it, with the operators of a variable; a step that did not run is absent | `{"type": "step", "id": "tech-class", "output": "body", "path": "value", "operator": "not_empty"}` |
| Input | in a called pipeline, an [input](#inputs-and-the-result) its Call step passed, or in a wrapper after its Continue, an [inner parameter](#inner-parameters); with an optional **Path** inside it, with the operators of a variable; an input not passed is absent | `{"type": "input", "name": "skip_package_parts", "operator": "equals", "value": "true"}` |
| Context | a [context](#context) value a pipeline around this one (or this one) wrote, with an optional **Path** inside it, with the operators of a variable; a value not written is absent | `{"type": "context", "name": "request_id", "operator": "exists"}` |
| Response status | in After, in a catch of the try around the pivot, or in On error: the status `equals` one, is `in_list` (`"400, 404"`), in a `class` (`"5xx"`) or a `range` (`"500-599"`) | `{"type": "response_status", "operator": "class", "value": "5xx"}` |
| Response header | in After, in a catch of the try around the pivot, or in On error: a response header, named in any case, `equals`, `not_equals`, `contains` or matches (`regex`) a value, or `exists`; a header sent more than once is its values joined with `, ` | `{"type": "response_header", "name": "content-type", "operator": "contains", "value": "xml"}` |
| Error | in a catch or On error: the error's `type`, `message`, `status`, `target`, `step_id` or `attempt`, or with `outputs` and a `key` a value the failed step's To rows selected ([Request](#statuses-errors-and-retries)), or `step`, `request` or `response` with an optional `path` inside it ([the error's details](#the-errors-details)), or `cause`, the error an On error was handling when it failed itself, with a `path` inside it (`type`, `response.status`; without one only `exists` and `not_empty`), with the operators of a variable | `{"type": "error", "name": "response", "path": "status", "operator": "equals", "value": "429"}` |

`"negate": true` inverts any of them. A response status or response
header condition in Before or among the Implementation's own steps is
refused on save; they and an error
condition never hold where there is no response or no error. In On
error that covers an error on the request side: the upstream never
answered, so a response condition does not hold.

The branch is decided when the choice is first reached and kept for the
exchange, so a body step inside a branch runs in the branch the head
phase chose. A choice after a body step (a Validate, a Transform or
Script on the body, a Request reading or writing it), at any depth
before it in the section, **waits for the body**, as a Respond or Fail
after a body step does: it is decided once the body steps before it have
run, so it sees the variables they wrote. Everything in its branches
then runs in the body phase. A step that reads no body and writes only
variables (a Script whose source never names `req.body` and whose result
and outputs go to variables, a Transform into a variable, a Request whose
To rows all write variables) runs there too, in the body phase, after
the body steps before the choice. A step that only works on the head (a
Rewrite, a Configuration) is refused there on save: move it before the
body step, or write the header with a Transform. Such a choice still
decides when the proxy does not hold the body (body transformations off,
over the cap) in a pipeline set to Bypass: the body steps before it are
skipped, so it sees their variables unset. In one set to Refuse the
body step before it fails first. A section with a choice that waits holds its body
rather than streaming it. In On error a choice never waits: On error
runs in the one phase of the error.

```json
{"type": "choice", "id": "choice-1",
 "branches": [{"when": [{"type": "header", "name": "X-Tier", "operator": "equals", "value": "gold"}],
               "steps": [{"plugin": "rewrite", "settings": {"rewrites": [{"type": "rewrite_host", "target_host": "gold.internal"}]}}]}],
 "otherwise": []}
```

A **try** runs its steps and catches their failures. Each **catch** has
**Errors**, the [error types](#when-a-step-fails) it takes (none, or
`*`, takes any), optional **When** conditions, its own steps, and
**Then**: **Continue**, the steps after the try run, or **Propagate**, the
error goes on to the enclosing try or out of the section once the
catch's steps have run. The first catch that takes the error runs;
inside it the error is readable as `${error.type}`, `${error.message}`,
`${error.status}`, `${error.target}`, `${error.step_id}` and `${error.attempt}`, with
[its details](#the-errors-details) (`${error.step.id}`,
`${error.response.status}`, …), as the **Error** location of a
Transform source and as `err` in a Script. A
failure inside a catch goes to the enclosing try, never to a sibling
catch. A catch may answer with a [Respond](#the-respond-plugin) step.

```json
{"type": "try", "id": "try-1",
 "steps": [{"plugin": "script", "settings": {"source": "return json.encode(json.decode(req.body))"}}],
 "catches": [{"errors": ["script_error"], "then": "continue",
              "steps": [{"plugin": "rewrite", "settings": {"rewrites": [{"type": "headers", "set": {"X-Body-Invalid": "1"}}]}}]}]}
```

A choice is refused on save without a branch, a branch without a
condition, a try without a catch and a catch whose **Then** is not
`continue` or `propagate`. Their outcomes are recorded like a step's:
the branch a choice took, the catch that caught.

## When a step fails

A step fails when its plugin reports an error, raises, returns what its
contract does not allow, writes where its side may not, or runs past
its time. Each failure has a **type**:

| Type | Raised by |
|------|-----------|
| `timeout` | a step that ran past its **Timeout** |
| `deadline` | a step that ran past, or started after, the pipeline's [deadline](#timeouts-and-the-deadline) |
| `script_error` | a Script that raised an error or went over its memory limit |
| `invalid_result` | a step whose result its target cannot take (a Script returning a table for a header) |
| `write_refused` | a step that wrote where its side may not |
| `no_response` | an [implementation of its own](#an-implementation-of-its-own) whose steps made no response |
| `no_upstream` | an [Upstream](#the-sections) step on a site that has no upstream any more |
| `unsupported_encoding` | a [Request](#as-the-response) step whose response is coded other than gzip or deflate, or does not decode |
| `crashed` | a plugin that raised |
| `memory_limit` | a body step that passed its [memory limit](#body-size) |
| `body_too_large` | a body step whose body is over the tenant's cap or the pipeline's [body limit](#body-size), or that left one over it, when the pipeline refuses (status 413 for a request body, 502 for a response body) |
| `body_unavailable` | a body step whose body the proxy could not hold for another reason (body transformations off, a coding it cannot decode, an event stream, a 206) when the pipeline refuses; see [When the body cannot be held](#when-the-body-cannot-be-held) |
| `malformed_body` | a [streamed](#streaming-the-body) Map or Script whose JSON array or XML document broke off or stopped parsing after part of it went out |
| `not_found`, `depth_exceeded` | a [Call pipeline](#the-call-pipeline-plugin) step, or a [Request](#the-request-plugin) step |
| `validation` | a [Validate](#the-validate-plugin) step whose body did not match its schema, was not JSON or could not be held |
| `connection`, `tls`, `timeout`, `unavailable`, `blocked` | an [upstream failure](#on-error), or a Request step's call |
| `http_status` | a Request step whose call answered a status it does not count as success |
| `forward_pipeline_failed` | a Request step whose call a forward-side pipeline failed |
| `auth_failed` | an [Authorize](#the-authorize-plugin) step, or a Request step with [Authorize](#authorizing-the-call-with-an-auth-profile), that found no enabled auth profile for the URL or could not get its token; nothing was sent |
| `unresolved_variable` | a step whose [tenant variable](#tenant-variables-and-secrets) reference has no value, names a variable of the other kind, or would send a secret to the client |
| any slug you choose | a [Fail](#the-fail-plugin) step (`failed` when it names none) |

What follows is the step's **On failure** (`on_error` in the stored step):

- **Fail**, the default: its side stops. The nearest enclosing try
  whose catch takes the error handles it; with none, the pipeline's
  [On error](#on-error) does. When nothing answers the error, the
  exchange **fails closed**: the request is not forwarded (or the
  response is not returned), and the client gets the
  [error answer](#the-error-answer), an OData error that names the
  error's type and the request id. For any other answer, answer the
  error yourself in [On error](#on-error). The execution records the
  step, the type and the message, whatever the answer shows.
- **Go on** (`"on_error": "continue"`): the failure is recorded, the
  message stays as it was before the step, and the steps after it run.
  This is the step's error policy, not the [Continue](#the-sections) step;
  the editor labels it **on failure: go on**.

When the response head has already gone to the client (a long response
streamed without a body step), there is nothing to answer with: the
connection is closed (HTTP/1.1) or the stream reset (HTTP/2), and the
error is recorded the same way.

A failure is the pipeline's outcome, not a fault of the proxy: every one
is in the pipeline's [execution](#executions) whatever the log says. The
proxy's log records it at the pipeline's **Log failures** level
(`failure_log_level`): **Debug** by default, so it reaches only the
debug log, or **Off**, **Info**, **Warning** or **Error**, set beside
**Over the limit** in the editor. The line names the tenant, the
pipeline, the step and the type, never a body. An On error that fails,
or does not answer, is logged at its own pipeline's level the same way.
A step that crashed (its plugin raised or exited) points at a fault of
the proxy and is logged as an error whatever the level says. A preview
logs its failures at Debug.

### The error answer

A failure that no try and no On error answers is answered with an error
in the [OData](https://docs.oasis-open.org/odata/odata-json-format/v4.01/odata-json-format-v4.01.html#sec_ErrorResponse)
format, with `Content-Language: en`:

```json
{"error": {"code": "http_status",
           "message": "The upstream answered 404 Not Found.",
           "innererror": {"request_id": "0199f0c4-7a10-7c3e-9d2b-3f2a1c9e4b11",
                          "innererror": {"code": "ODP_RESOURCE_NOTFOUND", "status": 404}}}}
```

- `code` is the error's [type](#when-a-step-fails), or a Fail step's own
  (a script's [`fail(...)`](#failing-on-purpose)'s).
- `target`, only when a [Fail](#the-fail-plugin) step's **Error target**
  resolved to text, is what in the request the error is about (`q`). It
  never names a pipeline, a step or a URL.
- `message` is a [Fail](#the-fail-plugin) step's message, or a script's
  [`fail(...)`](#failing-on-purpose)'s, which you wrote for the client, at
  every level. For any other error it is a fixed
  sentence per type that names nothing internal, unless the tenant's
  detail level is raised (below).
- `innererror` starts with `request_id`, the id the
  [**Monitor**](app:/monitor?monitor_tab=http) shows for the exchange, for
  a client to quote to support. When an On error (or a catch) failed while
  handling another error, the next level is that error, with its own
  `code` and `message`. When the innermost error is a Request step's call
  that answered an error status (`http_status`), the last level is the
  upstream's: its own error code and its status. The code is read from an
  OData body (`error.code`), Google's (`error.status`) or a Problem Details
  one (`type`, else `title`); otherwise it is the status in words,
  `NOT_FOUND` or `SERVICE_UNAVAILABLE`.

The status is a Fail step's `status`, or a script's `fail(...)`'s, when it
sets one (a 1xx, 204, 205
or 304, which cannot carry the answer, gives 502); for `http_status`,
the upstream's status when it is a 4xx (404 stays 404, the client's
problem) and 502 for anything else; 413 for a request body over a
[body limit](#body-size) and 502 for a response body over one; 502 for
every other error. A Validate step's 400 reaches the client only through
an On error.

The tenant's **Pipeline error detail** on the
[**Proxy Settings**](app:/tenants/{tenant}?tenants_tab=settings) card
decides what else the answer names ([Protocol](tenant-settings.md#protocol)):

| Level | Adds |
|---|---|
| **None** (default) | nothing: the code, a fixed message, the request id and the upstream's code and status |
| **Pipeline** | the pipeline and the step (`id`, `plugin`) that raised each error, and the error's own message (`the call answered 404`) |
| **Full** | also the call a Request step made (`method`, `url`) and the upstream's own message |

At **Pipeline**:

```json
{"error": {"code": "http_status", "message": "the call answered 404",
           "innererror": {"request_id": "0199f0c4-…",
                          "pipeline": "erp · get item",
                          "step": {"id": "item", "plugin": "request"},
                          "innererror": {"code": "ODP_RESOURCE_NOTFOUND", "status": 404}}}}
```

At **Full** the first level also holds
`"request": {"method": "GET", "url": "https://…/PartCatalogSet(PartNo='100000001D')"}`
and the upstream's level its `"message": "Resource not found."`. A step in
a called pipeline is named as the callee's.

At every level, the answer never holds the upstream's body (only its
error code and, at Full, its message), any response header, or the
request's headers or body. A secret in the call's URL shows as its
reference, `{{secret.NAME}}`, never its value. Each code, the target
and each pipeline or step name is cut at 256 bytes, each message at
1,024 and the URL at 2,048, ending in `…`. Even at **None**, the
upstream's own error code is shown, so a client can tell why the backend
refused.

A client of XML gets the same in OData's XML form, as `application/xml`
(or `text/xml`):

```xml
<?xml version="1.0" encoding="UTF-8"?><error xmlns="http://docs.oasis-open.org/odata/ns/metadata"><code>http_status</code><message>The upstream answered 404 Not Found.</message><innererror><request_id>…</request_id><innererror><code>ODP_RESOURCE_NOTFOUND</code><status>404</status></innererror></innererror></error>
```

The proxy answers in the kind of the message that failed (the
response's in After, the request's in Before) when the client takes it:
its `Accept` is absent, ends in `*/*` as a browser's does, or names that
kind or no JSON or XML type at all. Otherwise it answers in the first
JSON or XML type the `Accept` asks for, and with neither, in JSON.
`application/xhtml+xml` in a browser's `Accept` asks for pages, not XML,
and does not count. A vendor type such as `application/vnd.api+json` gets
the plain JSON type, since the body follows no vendor's schema. A HEAD
request gets the status and headers without the body. The
[preview](#previewing-against-the-recorded-exchange) shows the same answer at the tenant's
level, with `"preview"` as the request id.

A streamed request body whose step fails before the response gets this
answer on HTTP/1.1; on HTTP/2 the stream is reset, as for a failure after
the response head.

## On error

**On error** runs when an error reaches the pipeline that no try caught,
in the phase the error happened in, with the error readable as in a
catch. A failure on the request side goes to the failing pipeline's On
error. A failure on the response side, in an After step, in an inner
pipeline or at the upstream, first surfaces at the next outer pipeline's
pivot: a **try** whose only step is that pipeline's Continue catches it
there, and its catch runs as the start of that pipeline's response
side. The catch's answer, or the response as it stands when the catch
goes on, feeds that pipeline's After and the pipelines further out.

What no try catches goes to On error, the failing pipeline's first and
then outward, pipeline by pipeline:

- an On error that answers ends it: its answer is the response, and the
  response sides of the pipelines outside it run on the answer (never
  its own);
- an On error that finishes without answering passes the same error to
  the next outer pipeline's. Each reads its own pipeline's variables, so
  an inner pipeline that works out part of the answer (its own status or
  codes) and leaves the rest to a shared On error further out hands it
  over in an [inner parameter](#inner-parameters) the outer pipeline
  declares;
- an On error that fails passes its own error on, with the one it was
  handling as `${error.cause.type}` (`err.cause` in a script, and an
  error condition `{"name": "cause", "path": "type"}` in a branch).

The exchange fails closed only when no On error answers. The execution
records every pipeline whose On error ran (`handlers`, in order) and the
one that answered (`handled_by`, empty when none did).

On error runs in the phase the error happened in, the request head or
body, the response head or body. A [Respond](#the-respond-plugin) and a
[Fail](#the-fail-plugin) step run there whichever phase it is, and so
does a step that reads no body and writes only variables (as in a
[choice that waits](#choice-and-try)). Any other step that cannot run in
that phase is skipped (`not_in_phase`).

On error answers the error with a [Respond](#the-respond-plugin) step —
for example a `503` whose body names the error type with
`${error.type}`, or a status taken from the error with
`"status": "${error.status}"`. Its other steps still run when it does
not answer (to set a variable, say), and the error goes on outward.

**One handler for many pipelines.** A pipeline that matches first, with
a Continue, wraps every pipeline after it on the same host. Put its
Continue in a try with a catch that builds the error body from `err`
(the type, the status and [the error's details](#the-errors-details))
and answers with it: every failure inside, on the head or the body,
gets that answer. Its On error is the last resort for what is left.

### The error's details

Besides its type, message and status, the error names what failed:

| Field | When | What it holds |
|---|---|---|
| `step` | any step's failure | `id`, `plugin`, `description`, `pipeline_id`, `pipeline_name` of the step that failed; a failure inside a [called pipeline](#the-call-pipeline-plugin) names the called pipeline's step |
| `request` | a [Request](#the-request-plugin) step's failure | the call: `method`, `url` (scheme, host, port and path: `https://api.example.com:443/v2/orders`) and `query` (the parameters by name); a [secret](#tenant-variables-and-secrets) in them is its reference, never the value |
| `answer` | a step's failure, in a catch or On error | the [error answer](#the-error-answer) the client would get if nothing answered, at the tenant's detail level: `status`, `content_type`, `body`; empty for an upstream failure; never recorded |
| `response` | a Request step's `http_status` failure | the response that failed it: `status`, `headers` (lower-case names), `content_type`, `body` (JSON when it parses, else text; at most the tenant's body inspection cap and 1 MiB, `body_truncated` true when it was cut; left out when it is not text, with `body_binary` true) and `exchange_id`, the call's own exchange |

A template reads each whole or at a dot path inside it,
`${error.step.pipeline_name}`, `${error.request.url}`,
`${error.response.body.error.message}`; a Script reads `err.step`,
`err.request` and `err.response`; an **Error** condition takes the field
and a **Path**. A recorded execution keeps them redacted as the
exchange's own would be: the query by the tenant's query parameters, the
response headers as headers, the body by the body patterns, and a body
over 64 KiB cut. A template that writes them into a header or a body
sends them as they are, unredacted: redaction applies to what is
recorded, so `${error.response.headers.set-cookie}` or a whole
`${error.response}` (up to the body cap, too much for a header) goes to
the client as the service sent it. Pick the fields an answer needs. A service
may echo the request back, an error page or a `Location` quoting the
URL, so send a credential in a header rather than the URL (a forward-side
pipeline's choice), and copy `${error.response.body}` into an answer
only where what the service said may reach the client.

**Starting from the default answer.** `error.answer` lets a catch or On
error send the answer the client would get anyway, or a changed one,
without building it again. This Respond sends it as it is:

```json
{"plugin": "respond", "settings": {"status": "${error.answer.status}", "content_type": "${error.answer.content_type}", "body": "${error.answer.body}"}}
```

A Script can decode `err.answer.body`, add to it (a field of your own
API) and answer with the result. The answer follows the tenant's
[detail level](#the-error-answer), so the handler does not need to read
the setting, and the client's `Accept`, so its content type is
`application/json` for one client and `application/xml` for another:
take it from `${error.answer.content_type}` rather than writing one.
The `answer` field is not on an upstream failure: the answer to that is
the proxy's own.

An **upstream failure** reaches On error too: the upstream could not be
reached, reset the request or closed its connection before answering
(`connection`), its TLS handshake failed (`tls`), it gave no response
head in time (`timeout`), the proxy had no connection to give the
request (`unavailable`, the pool or the handshake limit was full) or
the proxy refused the address (`blocked`: a private, loopback,
link-local or metadata address the SSRF guard does not allow; see
[Blocked upstream addresses](blocked-upstream-addresses.md#which-addresses-are-refused)). On error runs from the last matched pipeline, in the response phase, with
`${error.status}` the status the proxy would answer with (502, 503 or
504). When it answers, the client gets its answer instead of the proxy's
error, on HTTP/1.1 and on HTTP/2 alike; when it does not, the proxy
answers as it always did. Only a failure before the response head
reached the client can be answered: once the head is out, a failing
upstream ends the response as before. In the
[monitor](app:/monitor?monitor_tab=http) the exchange shows the
pipeline's answer and still says how the upstream failed.

An upstream that sends no response head within the tenant's **read
timeout** (or a matched pipeline's timeout override), counted from when
the client finished sending its request, fails with `timeout` on every
protocol: HTTP/1.1, HTTP/2 to an HTTP/2 upstream, and HTTP/2 through the
bridge to an HTTP/1.1 upstream. Without an On error that answers, the
client gets `504`. An upstream that holds the head longer on purpose (a
long poll) needs a longer read timeout.

An upstream that answers is not a failure, whatever its status: a `404`
or a `500` is a response, and the After steps run on it. To treat a
status as an error, put a [choice](#choice-and-try) in After with a
**Response status** condition (class `5xx`, say) and a [Fail](#the-fail-plugin)
step inside it, with the type and status you want; the status then
reaches On error like any other error and gets the shared answer. A
Respond step in that branch replaces the response without going through
On error.

In the monitor's [HTTP](app:/monitor?monitor_tab=http) tab an exchange
whose On error ran carries an **On error** badge (**On error ran** when
it did not answer), and the **On error** filter lists them; whether the
upstream failed, was not called or had its response replaced is a
[badge and filter of its own](recording.md#what-happened-to-the-upstream).
The execution names the pipeline and the step that answered and, when On
error handled an error, the pipeline whose On error did.

## Timeouts and the deadline

A step has a **Timeout** (`timeout_ms`, 1 to 600000 ms, 10000 when
left out). A Script step is stopped when it runs out of time and fails
with `timeout`; any other step runs to its end, and a result that came
later than its timeout is discarded and the step fails with `timeout`.
A step that works on a body larger than 64 KiB runs in a process of its
own and is stopped at its timeout, like a Script.
The editor shows the field on Script and Call pipeline steps, the ones
whose time depends on what they run.

A pipeline has a **Deadline** (`deadline_ms`, 1 to 600000 ms, 10000 by
default): a budget of step time for the whole exchange. Every step's
time, in every phase, comes off it; the time spent waiting for the
upstream does not. A step gets the smaller of its timeout and the budget
left, and a step that would start with nothing left fails with
`deadline` without running. A pipeline it calls runs on the caller's
budget. On error has a budget of the same size of its own, so an error
caused by a spent budget can still be answered.

## Sources, targets and variables

A [Transform](#from-and-to) step reads a value from a **source** and
writes the result to a **target**; a [Script](#the-script-plugin) step
reads the whole exchange and writes one target; a
[Request](#the-request-plugin) step writes a list of them, one per thing
its call returned. Through the API or an import, a Transform or Script
step may also give its target as a one-row list,
`"targets": [{"output": "body", "to": <location>}]`. All of them name
places of the exchange the same way, as a kind and, where the kind
needs one, a name or a JSON path:

| Kind | Where | Stored as |
|------|-------|-----------|
| Query parameter | a parameter of the request's query, by name; without a name, all of them | `{"in": "query", "name": "page"}` |
| Request header, Response header | a header, by name, whatever its case; without a name, all of them | `{"in": "request_headers", "name": "X-User-Id"}` |
| Request body, Response body | the whole body, or the JSON value at a path such as `user.id` | `{"in": "response_body", "path": "user.id"}` |
| Variable | a variable of this pipeline, by name, with an optional `path` inside it | `{"in": "vars", "name": "order", "path": "items"}` |
| Response status | the response's status code, a number of 100 to 599 | `{"in": "response_status"}` |
| Error | in a catch or On error, the error handled: `type`, `message`, `status`, `target`, `step_id` or `attempt`; read only | `{"in": "error", "name": "type"}` |
| Step output | an earlier step's [output](#step-outputs), with an optional `key` or `path`; read only | `{"in": "steps", "id": "langs", "output": "headers", "key": "etag"}` |
| Path parameter | a value of the pipeline's [path template](#path-templates), by name; read only | `{"in": "path", "name": "id"}` |
| Input | in a called pipeline, an [input](#inputs-and-the-result) its Call step passed, or in a wrapper after its Continue, an [inner parameter](#inner-parameters); with an optional `path`; read only, missing when not passed | `{"in": "input", "name": "item_number"}` |
| Outer pipeline parameter | an [inner parameter](#inner-parameters) of the wrappers around this pipeline, by name; write only, a target | `{"in": "outer", "name": "health"}` |
| Context | a [context](#context) value, by name, with an optional `path` when read; read where a pipeline around this one (or this one) wrote it, written once by the pipeline that declares it, from Before | `{"in": "context", "name": "request_id"}` |

A header or query parameter sent more than once reads as its values
joined with `, `. All the query parameters, or all of a message's
headers, read as one JSON object of name to value (header names in
lower case), for a source only: a target names one. A header that is written keeps its spelling when the
message has it and takes the name you typed when it does not; a header
or query parameter written with a value that is not a string gets it as
JSON text. `Content-Length` and `Transfer-Encoding` are the proxy's and
cannot be written. A Script's target is always a whole body, never a
path in it: a script that changes one field decodes and encodes the body
itself. A Transform's body path is written into a JSON body (an empty one
starts as an object), with missing objects along the path created, as
**JSON set** does.

The step's side bounds what it may name. A step in Before reads and
writes the request and the variables: there is no response yet. A step
in After reads everything, the request as it was forwarded included,
and writes the response and the variables: the request has already
gone. A step among the Implementation's
[own steps](#an-implementation-of-its-own) reads and writes the request,
the variables and the response it is making. A step that names anything else is refused on
save ("a request step cannot read the response body: there is no
response yet"). A step in **On error** may name what the side of the
error allows. A request body step cannot write a query parameter, since
the request line is set before the body is read, and a response body
step cannot write the response status, set before the body is read. A
written status that would turn a response with a body into one without
(1xx, 204, 304), or the reverse, is not applied: the upstream's status is
kept and a warning logged.

A **variable** carries a value from one step to a later one of the
same pipeline, for one exchange: set on the request, it is read on the
response. Each pipeline has its own variables: another pipeline on the
same exchange may use the same name for a value of its own, and never
reads this one. A pipeline another calls starts each call with none, and
the caller's are as they were when the call returns. To give a value to
another pipeline, use [context](#context) (from a wrapper to the
pipelines inside it), an [inner parameter](#inner-parameters) (from the
pipelines inside back to their wrapper) or a call's
[inputs and result](#inputs-and-the-result). A save refuses a step that
reads a variable no step of its pipeline writes, naming it. It holds
any JSON value, as large as the tenant's **Body inspection cap**
([tenant settings](tenant-settings.md)) as JSON, but never less than
64 KiB, so a variable can hold a request or response body. A pipeline
holds at most 64 of them; a step that would go over either limit fails.
The [Executions](#executions) tab records a value of up to 64 KiB whole,
and of a larger one its first 64 KiB, marked "(cut, N bytes)" with its
full size; the exchange itself keeps the whole value. Its name is letters,
digits and `_`, starting with a letter or `_`, at most 64 characters.
Nothing outlives the exchange. A [Rewrite](#the-rewrite-and-transform-plugins)
value reads one as `${var.order_id}`.

A **path** reads one value inside a variable, with the dot syntax of a
body path: keys separated by dots, a number indexing an array.
`${var.order.customer.id}`, `${var.order.items.0.sku}` and, for all the
headers a [Request](#the-request-plugin) step wrote to `h`,
`${var.h.etag}` (header names there are lower case). A variable that
holds text is read as JSON first, so a header carrying JSON works too;
text that is not JSON has nothing inside it. A path that leads nowhere
reads as an unset variable does: nothing in a template, absent in a
condition. The same path goes on a **Variable** condition (**Path**) and
on a variable used as a From (`{"in": "vars", "name": "order", "path":
"items"}`).

A To takes a path too, and sets that one value inside the variable,
which is then stored back whole: two Transform steps writing to `ctx`
at `tenant` and at `region` build `{"tenant": …, "region": …}`, which
a Request step can then send as its body. A variable no step has set
starts as an empty object, and a missing key on the way becomes one; a
variable holding JSON as text is decoded first and keeps the decoded
value. A step fails when the path cannot be set: a number or text in
the way, an array index past the end, or a variable holding text that
is not JSON. The variable's size limit counts what it holds after the
write. In a [To list](#the-request-plugin), no two rows write the same
variable unless they name different paths, neither inside the other
(`ctx.a` and `ctx.b`, not `ctx` and `ctx.a`), and a **Headers** row
writes a whole variable only: its masking covers the whole variable.

A variable is shown and recorded like a header of the same name: the
tenant's header [masking](recording.md#masking) and
[redaction](recording.md#redaction) apply
to its name. The [preview](#previewing-against-the-recorded-exchange)
and the [executions](#step-outcomes) list, under a step that wrote, the
variables as they stood after it.

### Step outputs

Every step leaves what it produced under its [id](#step-ids), for the
steps after it in the same pipeline to read, without a variable:

| Step | Outputs |
|------|---------|
| Request | `body` (JSON when it is, else the text), `status`, `headers` (names in lower case) |
| Script | `body`, what it returned, and `outputs`, the values it set in its `outputs` table (kept when it returns `nil` too) |
| Transform, Map | `body`, the result |
| Validate | `valid` and `errors` |
| Continue, Upstream | `status` and `headers` of the response that came back |

A later step reads one as a From, **Step output** in the picker
(`{"in": "steps", "id": "item", "output": "body", "path":
"PartNo"}`; `key` names a header or a named output), in a template as
`${steps.<id>.<output>}` or `${steps.<id>.<output>.<key or path>}`
(`${steps.tech-class.body.value.0.TechnicalSpecNo}`; a value that is not
text is written as JSON, a missing one as nothing, and each value in a
Request's URL is percent-encoded), in a **Step output** condition of a
choice or a catch, and in a script as
[`steps`](#what-a-script-reads). A [Request](#the-request-plugin) step
with no row in its To list only keeps its outputs, so the step after it
can read the body it got, and so does a [Script](#what-a-script-writes)
whose To list is empty (`"targets": []`): it writes nothing, and the
steps after it read what it returned as `steps.<id>.body` and what it
set as `steps.<id>.outputs.<name>`.

A step reads only the steps before it: those earlier in Before, then
Implementation, then After, a step inside an earlier choice branch
included, and On error reads them all. A step in a branch that did not
run, or that failed, reads as absent. Saving a step that names a later
step, itself, or a step this pipeline does not have is refused, naming
both. Step outputs stay in their pipeline, and in the call they run in:
another pipeline, or a called one, never sees them. To keep a value for
a later step, write it to a variable; to give it to another pipeline,
use [context](#context) or an [inner parameter](#inner-parameters).

A step's `body` and `outputs` are kept only when a later step reads
them, so a large response body nobody reads costs nothing; `status`,
`headers`, `valid` and `errors` always are. Each output is held up to
the variable limit (the tenant's **Body inspection cap**, at least 64
KiB): a step whose output is larger fails with `step_output_too_large`.
The [executions](#step-outcomes) record a step's outputs under it as they
record its variables, cut at 64 KiB, with a `headers` output redacted
and masked by each header's name and a `body` output redacted by the
tenant's body patterns, as the exchange's own body is.

A step that reads a body step's output, and reads no body itself, runs
right after that step, in the body phase, when it writes only variables
or, in an Implementation's [own steps](#an-implementation-of-its-own),
the response (which is sent only when the request side ends): a Request
whose From is a script's output that read `req.body` sends its call
after the script, not on the head before it. Any other step that runs
on the head and reads a body step's output would run before that step
and read nothing, so saving it is refused: "reads the output of step
clean, which runs in the body phase, but this step runs on the head,
before it, and would read nothing: a step that reads a body step's
output may write only variables, or the response of an Implementation
of own steps". Write the value to a variable instead, or have the step
read the body itself.

### Tenant variables and secrets [pro]

A step can use the tenant's own
[variables](variables-and-auth-profiles.md), stored once on the
[**Variables**](app:/tenants/{tenant}?tenants_tab=variables) tab, so a
service's address or credential lives there instead of in the pipeline.
A reference names the variable in double braces, and its kind says which
kind of variable it reads:

| Reference | Reads | Where it goes |
|-----------|-------|---------------|
| `{{NAME}}` | a plain variable | every setting that takes references, and conditions |
| `{{secret.NAME}}` | a secret variable | only what is sent toward the upstream |

A plain reference resolves when the step runs, never when the pipeline
is saved: the pipeline itself, its versions, its export and the compiled
pipelines module keep the reference text, never a value. A secret
reference is checked when the step runs and otherwise left exactly as
written: no step ever holds a secret's value. The value goes in at the
last moment, as the proxy writes the request to the upstream, after
everything it records has been taken from the request. A reference of
the wrong kind does not resolve: `{{TOKEN}}` naming a secret variable is
refused when the pipeline is saved ("{{TOKEN}} is a secret variable;
reference it as {{secret.TOKEN}}"), and the other way round, so making
a variable secret stops every plain use of it. A name the tenant does not
define is saved with a warning, since an imported pipeline arrives before
its variables (the editor lists such names above its form as you type);
when the step runs it fails with `unresolved_variable`
("variable {{NAME}} is not defined") and nothing is sent in its place,
and so does a secret that can no longer be decrypted. Pipelines read the
tenant's global variables: environments do not apply to them.

The settings that take references:

| Plugin | Settings | Plain | Secret |
|--------|----------|-------|--------|
| Rewrite | header values, query values (Add, Modify) | yes | on the request only |
| Transform | the values of Replace, Append, Prepend, Regex replace (its replacement), JSON set and JSON merge | yes | yes |
| Request | the URL's path and query, header values | yes | yes |
| Respond | status, header values, body | yes | no |
| Fail | message | yes | no |
| Script | `tenant.var("NAME")`, `tenant.secret("NAME")` | yes | yes |
| Conditions | match, branch and catch condition values | yes | no |

A secret never goes to the client. A setting whose result certainly
does (a response header, a Respond answer, a Fail message, a condition,
which could be used to test guesses) refuses a secret reference. A
Transform or Script may hold one on either side, so a response-side step
can build the body or variable a Request step then sends; one that
writes the reference into the response instead, or a step that copies
text a reference sits in toward the client, sends the reference text,
not the value, because that is all it ever had.

**Where the value goes in.** Only the bytes the proxy writes to the
upstream carry the value: the request head and body it forwards for the
client, the call a Request step makes (resolved by the forward side the
call goes through, as it writes the call to the service), and the
request the preview's **Call upstream now** sends. Everything else the
proxy keeps or shows has the reference, for every viewer, whatever the
tenant's [masking](recording.md#masking) and
[redaction](recording.md#redaction) settings say: the recorded
exchange's headers, query, URLs and rewritten body, the
[executions](#executions), the [preview](#previewing-against-the-recorded-exchange),
the [match tester](#the-match-tester), a played Request step's kept
copy, and the exchange a Request step's call makes. A rewrite of
`Authorization: Bearer {{secret.TOKEN}}` is recorded as exactly that; a
header a later step copied it into, a body field a JSON set put it in
and a variable a script built from it all show the reference, because
the reference is what travelled.

**Only a step's reference is resolved.** The value goes in only for a
reference a pipeline step of the same exchange wrote from its settings.
A `{{secret.NAME}}` that a client puts in its own request (a header, the
URL or the body) reaches the upstream as the text it wrote, so a client
of the proxy cannot have a tenant secret sent to a host it chose. To use
a secret, put the reference in a step's setting.

Three things follow. The proxy never looks for a value: text that
happens to equal a secret is recorded as it is, so nobody can learn a
secret by sending guesses and watching for a mask. A step cannot compute
with a secret: a script that base64-encodes `tenant.secret("TOKEN")` for
a Basic credential, or a regex that reshapes it, works on the reference
text and sends the service the result of that, which it refuses; put the
reference where the service reads it, as it stands. And a service that
echoes a credential back (an error page quoting the request, a redirect
with the token in it) is recorded as it answered, so keep its
`Authorization` in the tenant's masking or redaction lists too. A secret
reference that cannot be resolved as the request is sent (its variable
deleted since the step ran, or a value a header cannot carry) fails the
exchange with a 502, the call with `connection`, naming the reference
and no value. A Request step's body is searched for references only up
to the tenant's **Body inspection cap**: when the body the step sends
can hold one (its **From** reads a place a step may have written a secret
reference into) and it is larger than the cap, the call is not sent and
the step fails `http_status` with 502, since the reference would
otherwise reach the service unresolved. A larger body that can hold
none is sent as it is. A pipeline on the call's host with body steps
does not change this: whatever its steps do with the body (or skip, with
body transformations off or under **Bypass**), the body that is sent is
searched, failing the same way when it cannot be; a larger body limit on
that pipeline raises the cap.

A test or mock created from such an exchange copies the reference text
into its condition, where it is compared literally, and matches the
requests the pipeline goes on sending. Replaying the exchange through
the proxy runs the pipeline again: a step that sets the header or field
writes the reference afresh, and the value goes in. A reference that is
only in the recorded text the replay sends goes out as that text, as a
client's would; so does every reference in a replay direct to the
upstream.

Saving a pipeline with a new reference needs the variables licence
feature; a pipeline saved earlier keeps its references and resolves them
after a licence lapses, and can still be edited and saved around them.
An import on an installation not licensed for variables leaves out every
step that references one, with a warning.

## Conditions

Every pipeline has a **Host Pattern** and any number of match
conditions; all must hold. The host field offers **Any host** or
**Specific hosts**. A specific host pattern is compared
case-insensitively against the request host without its port or a
trailing dot:

| Pattern                   | Matches                                    |
|---------------------------|--------------------------------------------|
| `api.example.com`         | Exactly that host, not the hosts below it  |
| `*.example.com`           | Every host below `example.com`, at any depth (`a.example.com`, `a.b.example.com`), never `example.com` itself |

A pattern is one of those two shapes, or **Any host**. The proxy refuses
on save a pattern it cannot read (`example..com`), a wildcard anywhere
but the front (`api-*.example.com`, `*.*.internal`), a regular
expression (anything starting with `^`) and a port (`api.example.com:8443`).
To match a port, add a **Port** condition; to match several hosts that
share no suffix, use one pipeline per host.

**Any host** runs the pipeline's conditions on every request to the
tenant. Both host shapes are looked up directly, never tried one
pipeline at a time, so name a host wherever you can.

### Private pipelines

Turn on **Private** under the host and the pipeline matches no request,
whatever its host and conditions: it runs only when another pipeline's
[Call step](#the-call-pipeline-plugin) calls it. It keeps its host, so
grouping by host puts it beside the pipelines that call it, and the host
still says which site it belongs to (whether an **Upstream** step can
reach one). It never wraps another pipeline and is never wrapped. Use it
for steps several pipelines share, such as fetching a token or looking
up a record.

Switching **Private** on also sets the pipeline's `path` label to
`[private]`, so organizing by path gathers the private pipelines. It is
set once, at the switch: change or remove the label like any other, and
switching **Private** off leaves it as it is.

The pipeline list and tree mark it **private**, and the Call step's
pipeline list shows private pipelines first. The editor's preview and
the flow view's dry run always run a private pipeline as a call (**Run
as a call** stays on), with the parameters a caller would pass.

The flow view draws a private pipeline as a call. A dashed frame runs
round the diagram, and a **Private** band above it says no request
reaches it and how many pipelines call it; under the Pipeline card,
**Called by** lists them, each a link to its flow. **Call in** and
**Return** take the place of **Request** and **Response**, **Call in**
saying how many parameters it takes, and a **Parameters** box takes the
**Match** box's: each parameter with its type and whether it is
required, and on a preview the value the call passed. Its panel still
holds the match, with the same **Private** switch while you edit. The
card leaves out the priority, which only orders matching. **Preview
against** offers **Last call** in place of **Last match**: the newest
call into it in the day, among its callers' last 50 runs.

Pipelines that stood in for private ones before the switch existed, with
a host ending in `.callee.invalid` or the host `[private]`, were made
private with **Any host**; give each the host to group it under.

Pipelines saved when the field took more were rewritten: a port became a
Port condition, and a regular expression naming one host
(`^api\.example\.com$`) became that host. One whose host could not be
rewritten (a wildcard pattern, a regular expression matching several
hosts) was disabled and a notification names it; give it a host the
field takes before you enable it again.

The [editor](app:/pipelines/new) offers eleven condition types under
**Add condition...**:

| Condition        | What it compares                                                     |
|------------------|----------------------------------------------------------------------|
| Path Pattern     | The path, with **Equals without query params**, **Equals with query params**, **Starts with**, **Contains**, **Regex** or **Template**. Equals without query params ignores a `?query` on the pattern; Equals with query params also asks that the request's query string is exactly the one after the pattern's `?`, parameters in the same order. Both equals and Starts with ignore leading slashes; Contains is a substring test; Regex matches anywhere in the path unless you anchor it. A regex that needs too much work on a value, here or in any other condition, counts as no match and is logged. A [template](#path-templates) names parts of the path for the steps to read |
| Method           | One HTTP method (GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS)       |
| Protocol         | HTTP or HTTPS                                                        |
| Request Headers  | A request header by name, compared case-insensitively (a trailing `*` matches a name prefix), with **Equals**, **Exists**, **Contains**, **Starts with**, **Matches regex** or **Wildcard** on its value |
| Query Parameters | A query parameter name, exactly                                      |
| Port             | The request port                                                     |
| Client IP        | The client address with **Equals**, **Starts with**, **Contains**, **Regex** or **In List** (comma-separated, each entry an exact address) |
| Proxy User       | The [proxy user](members-and-proxy-users.md#proxy-users) the request authenticated as, picked from a list. A request that authenticated as none (reverse proxy traffic, a replay) never matches. The pipelines list names the user by id |
| Request Body     | The request body with **Contains**, **Equals** or **Regex** (see [Body conditions](#body-conditions)) |
| Request Body JSON | A JSON path into the body, e.g. `$.order.kind`, and an expected value; no value tests that the path exists |
| Request Body XML | An XPath into the body, e.g. `//kind`, and an expected value; no value tests that the path exists |

A Request Headers or Query Parameters condition starts as **Exists**:
the header or parameter has to be there, whatever its value. The other
operators, `equals`, `starts_with`, `contains`, `regex` (or `matches`)
and `wildcard`, compare the value, case-sensitively. A condition with an
empty value, or with the operator `exists`, asks only that the header or
parameter is there, even when a value is filled in. A Request Headers
condition reads the request, in every section; in a
[branch](#choice-and-try) a **Response Header** condition reads the
response.

The same channels accept `negate: true` on any condition, which inverts
it; the pipelines list prefixes such a condition with **NOT**. They also
accept condition types and operators the editor does not offer:

- `url` with `equals`, `equals_without_query`, `starts_with`, `contains`,
  `regex` or `wildcard`; `matches` is the same as `wildcard`, and a
  wildcard pattern starting with `^` is a regex.
- `boolean` on `ssl`, `has_request_body` or `has_query_params`.
- A list of methods.
- The path operators `matches`, which takes a wildcard or a `^` regex,
  and `wildcard`, a wildcard pattern only.
- The Client IP operator `wildcard`, e.g. `10.0.*`.

An operator its condition type does not take, such as `ends_with` on a
path, is refused when you save, with a message naming the ones it does
take; Method, Protocol, Port, Proxy User and `boolean` take `equals`
only. `=` is the same as `equals`. A condition without an operator uses
its type's default. Conditions saved before this check are not refused
until you change them.

These conditions mean the same on a pipeline as on a
[mock or spy](tests.md#the-test-editor). A condition of a type the proxy
does not know, or one missing the value it compares against (a method,
protocol or port without a value), never matches, so its pipeline never
applies. Older condition types that stored pipelines may carry are read
as their current equivalent: `scheme` as **Protocol** (the scheme of the
listener the request arrived on), `header_exists` and `header_equals` as a
**Request Headers** condition, `query_param_exists` as a **Query Parameters**
condition, and `user_agent` and `content_type` as a condition on the
`User-Agent` and `Content-Type` headers. A `request_size` condition has no
equivalent and never matches; the proxy logs a warning naming the type.

`has_request_body` is answered from the request's head, since a pipeline
runs before the body has arrived: a request has a body when it declares
one, with a `Content-Length` above zero or a chunked transfer coding on
HTTP/1.1, and on HTTP/2 when its HEADERS frame does not end the stream and
does not say `content-length: 0`. A chunked body, or an HTTP/2 one without
a declared length, counts even if it turns out to be empty. The same
holds for the condition on a mock or spy.

Conditions see the request as earlier pipelines left it, so a pipeline
with a Continue can feed one inside it.

### Path templates

A Path Pattern condition with the **Template** operator matches a path
made of literal segments and named parameters, and hands the parameters
to the pipeline's steps:

```json
{"type": "path", "operator": "template", "pattern": "/orders/{id}/lines/{line}"}
```

| Template | Path | Match | Values |
|----------|------|-------|--------|
| `/orders/{id}` | `/orders/AB-12` | yes | `id` is `AB-12` |
| `/orders/{id}` | `/orders/AB-12/` | yes | `id` is `AB-12` |
| `/orders/{id}` | `/orders/` | no | |
| `/orders/{id}` | `/orders/a/b` | no | |
| `/a/{id}/b/{n}` | `/a/x%2Fy/b/3` | yes | `id` is `x/y`, `n` is `3` |
| `/Orders/{id}` | `/orders/1` | no | |

A parameter is a whole segment, `{name}`, its name a letter or `_`
followed by letters, digits or `_`. It matches exactly one segment that
is not empty; there is no parameter for the rest of the path. Literal
segments are compared case-sensitively, and one trailing slash is
ignored. A value is the segment percent-decoded: `%2F` reads as `/`,
`%20` as a space, a `+` stays a `+`. A segment that decodes to a control
character, such as `%0D%0A` or `%00`, or to bytes that are not UTF-8,
such as `%FF`, does not match, so no value carries a line break into a
header or a URL. The query is not part of the path.

The steps read a value three ways:

- `${path.id}` in a template (a Respond body, a header, a Request URL):
  `${path}` alone stays the whole request path;
- the source **Path parameter** (`{"in": "path", "name": "id"}`), read
  only;
- `req.path_params.id` in a [script](#what-a-script-reads).

A value written into a [Request URL](#the-request-plugin) is encoded
again, `/` included, since it was one segment: `x/y` goes out as `x%2Fy`.
A [Rewrite](#the-rewrite-and-transform-plugins) of the path writes it as
it is, without encoding.

A save is refused for a template the proxy cannot read (`/a/{}`,
`/a/{1x}`, a name used twice, `/a//b`, `/a/x{id}`, an unclosed `{id`),
for a second template condition in the same pipeline, and for a step
that reads a parameter the template does not name. The values belong to
the pipeline whose template matched: a pipeline inside it reads its own,
and a pipeline it [calls](#the-call-pipeline-plugin) reads none; the
caller passes a value on as an [input](#inputs-and-the-result).

### Answering 405 when the path takes another method

A step can ask which methods the request's path would have been answered
with: `${allowed_methods}` in a template (`GET, POST`, empty when
none) and `req.allowed_methods` in a script (a list, empty when none).
They list the methods of the pipelines that answer the request
themselves (an Implementation of **Upstream** or of their own steps)
and whose host pattern and conditions all hold for the request except
their **Method** condition. One
last-resort pipeline with no conditions can then answer like an API
framework does, with no list of the API's paths of its own:
`DELETE /v1/ping`, where only a `GET /v1/ping` pipeline exists, gets
`405 Method Not Allowed` with `Allow: GET`, and `GET /v1/nope` gets
`404 Not Found`.

Which pipelines count:

- Enabled pipelines only, in the set the request runs against: an active
  compiled version answers for its own pipelines, as the
  [match tester](#the-match-tester) does.
- A pipeline counts when it has a **Method** condition and every other
  condition, and its host pattern, holds. A list of
  methods counts all of them; two Method conditions count only the
  methods both name.
- A pipeline whose Implementation is **Continue** never counts: matching
  it means the request goes on, not that the path is answered. A wrapper
  on paths ending in `/health` limited to `GET` therefore does not make
  `DELETE /other-api/v1/health` a 405 when no pipeline serves that path.
  A Continue that does reach the upstream is not listed either. That
  happens only when the pipeline reading the list has a Method condition
  of its own: a `GET` Continue on `/legacy/*` that goes on to the
  upstream, and a "not GET" pipeline on `/legacy/*` that answers 405,
  give that pipeline an empty list. Write its `Allow` out instead.
- A pipeline without a Method condition matches every method, so it
  never makes a 405. Neither does a negated Method condition ("not
  DELETE"), which no `Allow` header can express, nor a pipeline with a
  [body condition](#body-conditions), since the body is not known when
  the list is read.
- The methods are written in capitals, each once, in pipeline priority
  order. `HEAD` is not added for `GET`; give the pipeline both if it
  answers both.

The list is read from the request as the step sees it, after earlier
pipelines' Before steps, like `${path}`. It is worked out only when a step
reads it, so a request one of the endpoint pipelines answers pays
nothing for it.

The last-resort pipeline's Implementation, with a priority after every
endpoint pipeline (900):

```json
[
  {"plugin": "script", "settings": {
    "language": "lua",
    "source": "if #req.allowed_methods > 0 then\n  return table.concat(req.allowed_methods, \", \")\nend",
    "target": {"in": "vars", "name": "allow"}}},
  {"type": "choice",
   "branches": [{"when": [{"type": "var", "name": "allow", "operator": "exists"}],
                 "steps": [{"plugin": "respond", "settings": {
                   "status": 405,
                   "headers": [{"name": "Allow", "value": "${var.allow}"}],
                   "body": "method not allowed"}}]}],
   "otherwise": [{"plugin": "respond", "settings": {"status": 404, "body": "not found"}}]}
]
```

The script keeps the list in the variable `allow` only when it is not
empty, and the choice answers 405 with it or 404.

The last-resort pipeline matches every request, so a Continue in front
of it always goes on to it, never to the upstream. Each endpoint
pipeline therefore needs an **Upstream** Implementation or its own
steps; with a Continue, the last-resort pipeline answers its requests
too, and its methods are not listed. A new pipeline on a site with an
upstream starts with a Continue, so change it there. The
[match tester](#the-match-tester) shows the list for a request under
**Allowed Methods**.

### Body conditions

The three body conditions work as they do on a
[mock or spy](tests.md#body-conditions), and like those they hold only
while the tenant's **Allow body matching** is on in
[**Proxy Settings**](app:/tenants/{tenant}?tenants_tab=settings); while
it is off a pipeline with one never applies, and the editor says so under
the conditions.

A pipeline runs before the request body has arrived, so the proxy first
applies the pipelines to the request head. Only when a pipeline whose
other conditions hold has a body condition does it read the request body
into memory, up to the tenant's **Body matching cap**, and apply the
pipelines again with it; mocks and spies are then matched on the same
body. That request reaches the upstream only after the client has sent
all of it. Every other request streams as before. A body over the cap,
or on HTTP/2 one without a `Content-Length` or in a content coding the
proxy cannot decode, is not read: the pipeline's body conditions do not
hold for it.

A negated body condition (`negate: true` through the API) holds when the
body does not match. A pipeline whose only conditions are body conditions
is refused unless its host pattern names one host: **Any host** or a
`*.example.com` suffix could match every request and have every body
read.

## The Rewrite and Transform plugins

A **Rewrite** step changes the head of a message, a **Transform** step
its body, or any other place of the exchange it is pointed at
([From and To](#from-and-to)). Each works on the side its
[section](#the-sections) gives it: in Before on the request before it
is forwarded, in After on the response before it is returned. Moving
the step from one to the other switches it. A Rewrite step holds a list
of `rewrites`, each naming its `type`; a Transform step a list of `actions`, body actions
that carry no type. The step's editor lists them under
**Configuration**, with an **Add rewrite...** or **Add action...** picker
and a bin per row. A pipeline may
hold any number of either, on either side, in any order with its other
steps.

```json
{"before": [{"plugin": "transform", "settings": {"actions": [{"action": "json_remove", "field": "password"}]}}],
 "implementation": [{"plugin": "continue"}],
 "after": [{"plugin": "rewrite", "settings": {"rewrites": [{"type": "headers", "remove": ["Server"]}]}}]}
```

A step stores no `direction`; one that names one is refused ("settings
take no direction: the side is the step's phase"). An entry the step does
not take is refused on save, naming the section, the step and the
entry's position, for example "after step rewrite-2: response
rewrite 1: a Rewrite step on the response changes headers only, not
"rewrite"" or "before step transform-1: request action 1: a
Transform action has no "type"; drop "type": "body"". A body action
belongs in a Transform step and every other transformation in a Rewrite
step.

Moving a Rewrite step into After in the editor keeps its rows.
On the response a Rewrite changes headers only, so a step with a path,
query, host, URL or protocol rewrite is refused on save there with the
message above until those rows are removed or the step is moved back. A
Transform step's actions work on either side.

**Request Rewrite transformations** change the request head before it is
forwarded:

| Transformation      | Fields                                                      |
|---------------------|-------------------------------------------------------------|
| Protocol Rewrite    | Target protocol HTTP or HTTPS                               |
| Host Rewrite        | **Target host**, e.g. `localhost:8089`; one per step        |
| URL Rewrite         | **Target URL**, e.g. `https://staging.example.com/api/v2`; one per step |
| Header Manipulation | **Add**, **Set** and **Modify** (a name and a value per row), **Remove** (a name per row) |
| Path Rewrite        | **New path** — the path is replaced by this literal value    |
| Query Parameters    | Add, modify and remove query parameters, like headers        |

What each one does exactly:

- **Protocol Rewrite** sets the scheme. The port is swapped only between
  the defaults, 80 for HTTP and 443 for HTTPS; any other port stays.
- **Host Rewrite** replaces the host and port and rewrites the value of
  the `Host` header, keeping the name's casing as the client sent it. The
  scheme is kept, with one exception: a target of `localhost`, a
  `*.internal` or a `*.local` name on port 443, or on a port above 8000
  that ends in 443 such as 8443, is dialled over HTTPS. Picking it a
  second time in one step is refused at once with "Only one host rewrite
  is allowed per step".
- **URL Rewrite** sends the request to another URL: its scheme, host,
  port, path and query replace the request's, and the `Host` header takes
  the new host (with the port unless it is the scheme's default),
  keeping the name's casing as the client sent it. The target has to be
  an absolute `http` or `https` URL with a host and no space or control
  character, or the pipeline is refused. Picking it a second time in one
  step is refused at once with "Only one URL rewrite is allowed per
  step".
- **Header Manipulation** runs Add, then Set, then Remove, then Modify.
  Add sets the header under the exact name you type, so an existing
  header with different casing is left in place next to it. Set adds the
  header, or replaces one of the same name found case-insensitively,
  under the name you typed: the one to use when a header must end up with
  your value whether or not the message carried it (an API key). Modify
  only changes a header that is already there, found case-insensitively,
  and stores it under the name you typed. Remove is case-insensitive.
  Add, Set and Modify values may use `${client_ip}`, `${request_id}`, `${timestamp}` (Unix
  seconds), `${method}`, `${path}`, `${path.<name>}` (a value of the
  [path template](#path-templates)),
  [`${allowed_methods}`](#answering-405-when-the-path-takes-another-method)
  (on the request; it reads empty on the response) and `${var.<name>}`, an exchange
  [variable](#sources-targets-and-variables) an earlier step set (a JSON
  value as JSON text, nothing when no step set it), or
  `${var.<name>.<path>}`, a value inside it, `${context.<name>}` (and
  `${context.<name>.<path>}`), a [context](#context) value, and the tenant's own
  [variables](#tenant-variables-and-secrets) as `{{NAME}}` and
  `{{secret.NAME}}`. A header name has to be a
  valid one — letters, digits and ``!#$%&'*+-.^_`|~``, no spaces and no
  colon — or the pipeline is refused with "is not a valid header name". A
  step cannot change `Content-Length` or `Transfer-Encoding` of a
  request, in any casing: the body is forwarded as the client framed it,
  and such a change is ignored.
- **Path Rewrite** replaces the whole path with the literal you type,
  adding the leading `/` if it is missing, and keeps the query string.
  There are no capture groups or placeholders: the value is taken as
  written. It may not contain a
  space or a control character (write `%20` for a space); such a pipeline
  is refused with "carries a space or a control character".
- **Query Parameters** Add sets a parameter, Remove drops it, and Modify
  sets it whether or not it exists — unlike Modify for headers.
  Placeholders are not substituted in query values.

Header and query manipulations are edited as rows: **Add** under a list
(add, set, modify or remove; set for headers only) appends a row, the
bin removes it. A row without a name is not stored. A name keeps the
case you type; when a name repeats in **Add**, **Set** or **Modify** the
last row wins and the earlier one says so.

The fields take effect as you type (the preview follows a moment after
you stop). For a pipeline made from an exchange, fields suggest from the
recorded exchange in a list under the field (arrow keys and Enter, or a
click): a header name field the headers of that side (the request as the
client sent it, or the response), a query parameter name field the
request's parameters, and the JSON field of a **JSON set** or **JSON
remove** body transformation the paths of that side's recorded body,
such as `$.user.name`. Where a name matches a recorded one, the value
field shows the recorded value as a hint, redacted and masked as the
preview shows it to you. Through the API, an MCP
tool or an import a request Rewrite step can also carry a `path` rewrite
with action `prefix`,
`strip_prefix` or `rewrite`, and a header `set`, which replaces a header
case-insensitively. [Plugins](reference-plugins.md) lists every field
each kind of rewrite and body action takes.

A WebSocket handshake is a request too, and request Rewrite steps
apply to it before the upgrade: a pipeline can add a header to it or send
it to another host. On a [reverse site](reverse-proxy.md) the WebSocket
always goes to the site's upstream. Response steps do not apply to a
WebSocket.

**Response Rewrite transformations** offer Header Manipulation only,
applied to the header list as it arrives so duplicate headers such as
`Set-Cookie` survive. A response has no host, path or query of its own.
`${var.<name>}` reads a variable here too.

### From and To

A Transform step reads one value from its **From** and writes the
result of its actions to its **To**, two
[locations](#sources-targets-and-variables) its section allows
(a kind, and a name or a JSON path, with the recorded exchange's header
and query names or body paths as suggestions). Both start as the
section's whole body, which is the step that changes the body; a step
that keeps them is stored without them, as before:

```json
{"plugin": "transform", "settings": {
  "source": {"in": "request_headers", "name": "X-User-Id"},
  "target": {"in": "request_body", "path": "user.id"}}}
```

Without actions the value is copied. With actions they run on the value
read: a string as it is, any other JSON value (read from a body path or
a variable) as JSON text, read back as JSON when it still is. A source
with nothing there (no such header, field or variable) skips the step,
saying which. A step that names its section's body runs on the body,
which the proxy then holds; any other step runs on the head and holds
none. A response step whose source is the request body has the request
body kept until the response.

### Content type

A Transform step whose actions change the body's format (a **Replace**
that puts JSON in place of XML) names the new `Content-Type` in
**Content type**, stored as `content_type`: one header value, checked as
the [Script's second return value](#the-script-plugin) is and written
into the head the same way, where the header stood, or added when the
message had none. Left empty, the header stays as it was. It goes with a
write of the step's own body, whole or at a path in it; a step pointed
at a header, a query parameter or a variable ignores it. When you add a
Transform step, the field starts with the content type the step would
see at its place: its side's header on the exchange the
[preview](#previewing-against-the-recorded-exchange) runs on, as the
enabled steps before it leave it (a Transform or Script before it that
set one). It is empty without an exchange.

### Body transformations

A Transform step's **Add action...** lists the body actions below, on
the request or the response side; picking one adds that action with its
fields empty, headed with the action's name. It is stored as, for
example, `{"action": "append", "value": "!"}`. To change an action's
kind, remove it and add another.

| Action        | Fields | Effect |
|---------------|--------|--------|
| Replace       | Value  | The body becomes the value |
| Append, Prepend | Value | The value goes after, or before, the body |
| Regex replace | Pattern, replacement | Every match of the pattern is replaced |
| JSON set      | Field, value | Sets the field of a JSON object body. The field is a dot path, `user.address.city`, where a number addresses an array element (`items.0.price`); missing (or null) objects along it are created, and a string, number or boolean in the way makes the action skip rather than be replaced. The value is JSON: `42` is a number, `"42"` a string, and text that is not JSON is set as a string |
| JSON remove   | Field  | Removes the field |
| JSON rename   | Field, new field | Renames the field, or moves it: the new field is a path written the same way (`user.name` to `user.full_name`). Within one object the key keeps its place among the others, and a key of the new name already there is replaced; to any other path the value is removed and set there as JSON set does. A field that is not in the body makes the action skip |
| JSON merge    | Value (a JSON object) | Merges the object into the body, nested objects key by key |

Keys keep their order and only what the transformation names changes in
meaning, but a JSON action writes the whole body again: whitespace goes,
numbers are written in a canonical form (`1e3` becomes `1.0e3`, `1.50`
becomes `1.5`) and escaped characters are written out (`é` becomes
`é`). A key that appears twice in one object stays twice; JSON set
changes the first one and JSON remove removes both. A JSON action on a
body that is not a JSON object is skipped, and the other actions of the
step still run. A step with an action that could never work (a pattern
that does not compile, a JSON action without a field, a JSON rename
without a new field, a merge value that is not an object) is refused
when you save it.

#### Streaming the body

A Transform step on its own body whose actions are all **Replace**,
**Append** and **Prepend** works on the body as it passes, and so does a
[Script with `each`](#a-script-per-record). When every
body step of a side does so, the proxy does not hold that body: the
upstream or the client gets it as it arrives, with the values added
before and after it (or in its place, for Replace), and with its length
left open (chunked on HTTP/1.1, no `content-length` on HTTP/2). The step's
outcome reads `streamed`, and the body limit, the inspection cap and the
spool threshold do not apply to a body that is not held.

The side's body is held as described below instead when any body step on
it holds (another action, a From or To, a value that names a
[secret](#tenant-variables-and-secrets), or another plugin), when the
body is compressed, when a spy checks the body, when a response step
reads the request body, when a pipeline's [body limit](#body-size) is a
number of bytes set to refuse (a limit of 0 never refuses, so it does not
hold the body), when the client speaks HTTP/1.0 (it cannot take a chunked
body), and, for a request, when the body was already read to match on or
the request goes on over HTTP/2 from an HTTP/1.1 client. The editor
marks which steps stream and why the others hold, and
`validate_pipeline` says it per side. A streamed request body is never
re-sent to the upstream.

Since the head goes out before the body, a streamed body that breaks off
partway (the client or the upstream stops sending, or a connection drops)
cannot get an error status any more. A response is cut off where it
stopped. A request's upstream gets a body that ends early, and the client,
unless it is the one that left, gets the proxy's error. A held body has no such window: it is complete
before anything is sent.

A streamed step that fails partway (a Script's `each` that raises, or a
body that stops being the JSON array or XML document it maps, which
fails with `malformed_body`) ends the body the same way: the response
is cut off, and a request's client gets `400` when its own body was
malformed, `502` otherwise (over HTTP/2 the stream is reset). On error
does not run and **Continue** does not apply, since part of the body has
already gone. The execution records the step failed, with its type and
message, as for a held body, and the exchange's
[termination](recording.md#terminated-exchanges) blames the pipeline (`pipeline_failed`), or
the side that sent a malformed body.

Body transformations are applied only while the tenant's **Allow body
transformations** is on (the default for a new tenant) in
[**Proxy Settings**](app:/tenants/{tenant}?tenants_tab=settings); a
step that failed because it is off links there from the preview and the
pipeline executions. They are expensive: the request or response is held, up to the
tenant's **Body inspection cap** (in memory, or on disk past the
[spool threshold](#body-size)), decoded, rewritten, compressed again
with its own coding and only then sent on with a new `Content-Length`,
so the upstream or the client gets nothing until the whole body has
arrived.

#### When the body cannot be held

A body step the pipeline reaches either runs or fails: it is never
skipped silently because the proxy could not hold the body, unless the
pipeline's [**Over the limit**](#body-size) is **Bypass**. While
**Allow body transformations** is off for the tenant, the editor says
under the pipeline's first body step which of the two the pipeline does,
with a link to the setting, and the [pipelines list](#the-pipelines-list)
marks the pipeline. The proxy cannot hold a body when:

- **Allow body transformations** is off for the tenant (steps that would
  stream the body do not run either);
- the body is over the tenant's **Body inspection cap**, or over the
  pipeline's own [body limit](#body-size);
- it is compressed in a coding the proxy cannot decode, or does not
  decode;
- it is an event stream (`text/event-stream`) or a `206` partial
  response;
- the proxy has no room left to hold bodies (its held-bytes budget), or
  could not write the body to disk.

With **Refuse** (the default), the first body step the walk reaches
fails: with `body_too_large` when the body is too big, and with
`body_unavailable` for every other reason. The error's message says why,
for example "body transformations are off for this tenant", so a
[catch](#choice-and-try) or [On error](#on-error) can answer, or tell a
size problem (raise a limit) from a configuration one. Nothing
answering, the client gets 413 for a request body too large and 502
otherwise. A step in a branch the request does not take does not fail,
and a Respond or Fail after the body step still runs where the walk
reaches it. A step set to continue on failure lets the walk go on and
the body through untouched. With **Bypass**, the body steps are skipped,
the execution records why, and the body goes on as it came; a
[Validate step](#the-validate-plugin) there still fails, since it
demands the body.

On error runs on the same body, so the same holds there, by the setting
of the pipeline the On error belongs to, whichever pipeline's step
raised the error: with **Refuse** a body step in On error fails too, its error goes on to the pipelines outside it, and
with nothing answering the client gets the 413 or 502; a Respond or Fail
in On error still answers or fails. To answer a refusal, put the Respond
before any body step in On error. With **Bypass** the On error body steps
are skipped.

A step that makes the body larger than the cap fails `body_too_large`
too in a pipeline that refuses; in one that bypasses its change is
undone and the original body goes on. Either way the step has already
run when this is found: what it wrote to the exchange (the body, a
header, a variable) is dropped, but a call it made to another service
has happened.

A message without a body is not refused: a request without one, a HEAD
response, a 204 or a 304. Its body steps are skipped, a Respond or Fail
after them still runs, and on the request side a Validate step fails, as
it always did.

For example, a health check whose wrapper pipeline sets the status in a
head step and swaps the body in a body step: with the tenant's body
transformations off, the body step fails `body_unavailable` and the
wrapper's On error answers, instead of the client getting the right
status with the wrong body. This is a change: before, every one of
these bodies went through untouched and the body steps were skipped.
A tenant that has body transformations off sees its pipelines' body
steps fail from now on, unless those pipelines are set to Bypass.

The pipeline's [execution](#executions) records whether its body
transformations were applied, left the body unchanged, failed, or were
skipped and why.

### Body size

A pipeline's **Body limit (bytes)** (`body_max_bytes`) raises the
tenant's Body inspection cap for the exchanges the pipeline matches: its
body steps take a request or response body up to that size. It has no
maximum, and 0 means no limit at all. Left empty, the tenant's cap
applies. When several matched pipelines set a limit, the largest applies
to the exchange, and 0 is larger than any number; a limit below the
tenant's cap changes nothing.

A body the steps hold stays in memory up to the tenant's
[**Spool threshold (bytes)**](tenant-settings.md) (1 MiB unless changed;
a [Configuration](#the-configuration-plugin) step can set its own with
`spool_threshold_bytes`). Past it, the body is written to a file in the
body storage directory, in the tenant's folder for the day, while the
steps run, and the file is removed when the exchange is done. That is
what lets a limit go beyond what the proxy would want in memory: the
steps still read the whole body, each one in a process of its own (see
below), and a step that changes the body produces it in memory, but the
held body itself waits on disk. Nothing bounds the disk those files take
together: each holds up to the pipeline's limit (with 0, the whole body),
and every exchange held at the same moment has its own, so a large or
unlimited limit needs room in the body storage directory. An HTTP/2
client or upstream gets a large held body in pieces as it takes them in,
not all at once.

**Over the limit** (`over_limit`) says what the pipeline's body steps do
with a body the proxy cannot hold: one over its limit or the tenant's
cap, and every other case in
[When the body cannot be held](#when-the-body-cannot-be-held):

- **Refuse** (the default): the first body step the walk reaches fails,
  with `body_too_large` for a body too big and `body_unavailable`
  otherwise, and the body is not sent on. Without a
  [catch](#choice-and-try) or [On error](#on-error) that answers, the
  client gets 413 for a request body too big and 502 otherwise. A body
  whose length is declared is refused before it is read; one without a
  declared length, when it crosses the limit. A step set to continue on
  failure lets the body go on untouched.
- **Bypass**: the body goes through untouched and the execution records
  why (`body over the limit`, `body over the cap`, `body transformations
  are off for this tenant`, …). Bypass is allowed only for a limit up to
  16 MiB (16,777,216 bytes): what was read of the body before it crossed
  the limit is sent on from memory, so a larger limit must refuse.
  Saving a pipeline with a larger limit and **Bypass** is refused. A
  limit of 0 is never crossed. Since the largest limit applies, a
  pipeline at 0 also lifts the limit of every other pipeline the exchange
  matches: nothing is over it.

The editor shows **Over the limit** whether or not the pipeline sets a
limit, since it also decides a body held back by the tenant's cap,
body transformations off, a coding the proxy cannot decode, an event
stream or a 206; the ⓘ beside it says so.

Two limits keep large bodies from taking the proxy's memory. A step that
works on a body larger than 64 KiB, or on one written to disk, runs in a
process of its own, which reads the body there, with sixteen machine
words per byte of the body (for a response step that reads the request
body too, of both bodies), at least 128 MiB; past that it is stopped and
fails with `memory_limit`. And the proxy bounds the bodies it holds in
memory for body steps across all tenants (a quarter of the machine's
memory unless the operator sets another limit); a body written to disk
counts only up to the spool threshold. A body that would pass it is not
held: a pipeline set to Refuse fails its body step with
`body_unavailable`, one set to Bypass lets the body through untouched,
and the execution records `held-bytes budget`. If the body cannot be
written to disk (a full disk, a folder the proxy may not write), the same
holds with `spool failed`. When the disk fails after part of the body was
already written, the exchange fails instead (the client gets 503 for a
request body, 502 for a response body, or its HTTP/2 stream is reset). A spy on
an exchange whose pipeline raised the limit sees the whole body the
pipeline held, or its first spool-threshold bytes when the body was
written to disk.

The same setting governs every step that works on a body, not only
Transform: a Script that writes a body (its default target) or reads
one, and a Map. While it is off, such a step is skipped as a whole: a
Script that would fail does not fail, and its target is not written.
The editor says so under the first such step, with a link to the
setting.

A mock's body is rewritten like an upstream's: a matching mock answers
and its body goes through the response steps under the same conditions.

Mocks and spies are matched, and the exchange is recorded, on the body as
the client or the upstream (or the mock) sent it, not as the pipelines
left it. A spy's
response assertions are the exception: they run after the response
steps, on the body and the `Content-Length` the client receives. The
exchange keeps the body the pipelines produced as well: on the monitor's
[HTTP](app:/monitor?monitor_tab=http) tab an expanded exchange whose body
a pipeline rewrote has an **After pipelines** / **Before pipelines**
switch above that body, and the pipeline's execution shows the two side
by side. Both
are masked like any recorded body.

## The Script plugin

A **Script** step runs a script in Lua that reads the exchange and
writes one place of it. It is for what Transform's actions cannot
express: renaming and projecting fields, conditions, computed values,
filtering, reshaping by data, values built from several headers, and
edits to a body that is not JSON at all (XML, text, a form, CSV).

```json
{"plugin": "script", "settings": {"language": "lua",
  "source": "return string.upper(res.body)"}}
```

`language` is `lua`, the only language today. The source is a Lua 5.3
chunk of at most 64 KiB; it is compiled when you save it, and a syntax
error refuses the step with its line (`line 3: syntax error before:
'='`). The editor checks the source while you type and shows the same
message under it.

A Script step has a **mode**, chosen at the top of its configuration:

- **Full body**: the whole body is read first, up to the tenant's limit,
  and the script runs once on `res.body` (`req.body` on the request).
- **Stream**: the body is never held whole. The script defines
  `each(item)`, called for every element of a JSON array as it arrives
  ([a script per record](#a-script-per-record)), and may define `head`
  and `tail` for the keys around it.

A note under the choice says which of the two holds the body, and the
step's header says **streams** or **holds the body**. A script that
reads and writes no body (it reads only headers or variables and writes
only variables, headers or the status) runs on the head, before the body
arrives, and holds nothing in either mode: its header says **runs on the
head** instead. A Stream script
never has its whole body and writes only the body it streams: one that
reads `res.body` (`req.body` on the request), or uses `res` in a way the
proxy cannot follow, is refused with a message saying so, and its **To**
list is grayed out on the step's own body. A Stream step can still hold
the body when another step on the same side needs it whole; the header
then says so, with that reason. The source must fit the mode: a
Stream script without `each`, or a Full body one with it, is refused
with a message saying so. Switching the mode keeps a source that fits
the new one; otherwise the source is replaced by a generated one for the
mode (from the exchange, as **Generate from** with **step input** does),
and the switch asks first when the script is your own. **Generate from**
writes for the mode that is chosen. A new step starts in Full body; switch to Stream to stream it. In settings the mode is
`"mode": "stream"` or `"full_body"`; a step saved without one is Stream
when its source defines `each`, Full body otherwise.

A short summary of what a script reads and returns sits under **Help**
above the controls, closed until you open it; your browser remembers
whether you left it open. The source is edited in a code editor with
line numbers and Lua colouring; the line a syntax error names is marked
in it. **Ctrl-Space** lists completions: `req`, `res`, `vars` and the
helpers below, the members of `req`, `res`, `json`, `xml`, `time`,
`random`, `string`, `table`, `math` and `utf8` after their dot, a few snippets (`pairs` and
`ipairs` loops, `if`, `function`), and, when the pipeline has an
exchange to [preview](#previewing-against-the-recorded-exchange)
against, the field names of that exchange's JSON body on the step's side
after `input.` (key names only, as recorded, before any step). On a
`stream { … }` line and in `json.encode(v, { … })` it lists the keys not
yet written, then their values: `none`, `objects`, `arrays` and `all`
inside `omit_nulls = "`, `true` and `false` after `omit_empty = `, and
inside `from = "` the paths of the arrays in that JSON body (`$.rows`).
The list also opens by itself after such a dot, and at those keys and
values. Resting the pointer on a helper, a member such as `json.encode`, a
Stream hook (`each`, `head`, `tail`) or an option key shows its signature
and what it does. **Enter** or **Tab** takes the
highlighted completion. Otherwise **Tab** indents; to move the focus out
of the editor with the keyboard, press **Esc** and then **Tab**.

### What a script reads

The step's **Direction** says when it runs, as for a Transform step: on
the **Request**, where it reads the request and the variables, or on the
**Response**, where it reads the response too. A script gets these
globals:

| Global | What it holds |
|--------|---------------|
| `req` | The request: `req.headers` (values by name, names in lower case; a header sent twice as its values joined with `, `), `req.query` (parameters by name, joined the same way), `req.body` and `req.content_type`; and what a template reads of it: `req.path` (`${path}`, without the query), `req.method` (`${method}`), `req.request_id` (`${request_id}`), `req.timestamp` (`${timestamp}`, Unix seconds, a number), `req.client_ip` (`${client_ip}`), `req.path_params` (the values of the pipeline's [path template](#path-templates) by name, `${path.<name>}`; an empty table without one) and `req.allowed_methods` (a list, `${allowed_methods}`: see [Answering 405](#answering-405-when-the-path-takes-another-method)). On a response step, the request as it was forwarded |
| `res` | On a response step, the response: `res.headers`, `res.body` and `res.content_type`. `nil` on a request step |
| `vars` | This pipeline's [variables](#sources-targets-and-variables), by name |
| `context` | The [context](#context) the pipelines around this one (and this one) wrote, by name; a copy |
| `steps` | The [outputs](#step-outputs) of the earlier steps of the pipeline, read only: `steps["item"].body` (a table when the body is JSON), `.status`, `.headers["etag"]`, `.outputs.ids`; `steps.ghost` is `nil` for a step that did not run, and writing to `steps` stops the script |
| `tenant.var("NAME")`, `tenant.secret("NAME")` | The tenant's [variables](#tenant-variables-and-secrets): a plain one's value, and a secret one's reference text `{{secret.NAME}}`, which the proxy resolves where it sends a request; a name it does not define, or one of the other kind, stops the script and fails the step with `unresolved_variable` |

A body is a Lua string: its bytes as they are, whatever the content type
(Lua strings hold any bytes). It is the one the proxy holds for body
steps: decompressed when it came compressed, and within the tenant's
`body_inspect_max_bytes`. The proxy never decodes it for the script; a
script that works on JSON decodes it itself. `content_type` is the
`Content-Type` header, such as `text/csv; charset=utf-8`, or `nil`
without one; after an earlier body step that set one, that one.
Changing any of these tables changes nothing: what the script returns is
what is written.

`req.path` and the other request facts are the values the same
templates give at the same step, read from the same request: `req.path`
is the path after an earlier Rewrite of it in the exchange, not the path
the client sent, as `${path}` in a later step is. `req.timestamp` is the
time the script starts. Reading them holds no body, in a Stream script
too, and a script that only needs the path no longer has to stamp it
into a header with a Rewrite first.

Which bodies a step holds is worked out from its text when it is saved,
not by running it. A step holds its section's body when its text
names `req.body` (on the request) or `res.body` (on the response), or
when it writes that body; otherwise it runs before the body is read and
holds none, so a request script that sets a header from `req.headers`
does not hold or delay the request. A response script that names
`req.body` has the request body kept until the response. When the text
uses `req` or `res` in a way that cannot be followed (`local r = req`,
`req[name]`) the step holds every body its section allows. A `local`,
a function parameter or a loop variable you name `req` or `res` is your
own variable, not the exchange's: `local res = err.response` and then
`res.body` in an On error script reads the failed call's response and
holds no body. Under the
code, **Reads** says what the step reads: `req.headers, res.body`, or
"anything" for one that cannot be followed. The step outputs it names
(`steps.langs.body`, `steps["langs"].status`) are read the same way, so
only those are kept; `steps[name]` with a computed name keeps every
step's outputs, and holds no body. `req.body` is `nil` when the
body is not held.

### What a script writes

**To** is where the result goes: the side's whole body unless you pick
another [location](#sources-targets-and-variables), stored as `target`;
among the Implementation's
[own steps](#an-implementation-of-its-own) the response body, so what
the script returns is the response, with its second value (or
the type `json.encode` gives) as its `Content-Type`. A step with no
`target` and no `targets` shows that default as one **Result** row.
What the chunk returns is written there:

| Returned | Result |
|----------|--------|
| a string | written as it is, byte for byte, to a body, a header or a query parameter; to a variable as a JSON string |
| a table, a number, a boolean | to a variable, as the JSON value; a number to **Response status**; to anything else the step fails (`script must return a string (use json.encode(...) for JSON) or nil; got a table`) |
| a value and a second string | the value as above; for a body target the second is the message's new `Content-Type`, for any other target it is ignored, so a script written for a body can be pointed at a variable as it is |
| nothing, or `nil` | the target as it was; the values set in `outputs` are still written and kept |

A script can also hand over named values: it sets them in the global
table `outputs`, and **To**, a [list](#the-request-plugin) like a
Request step's, says where each goes:

```
local order = json.decode(res.body)
outputs.order_id = order.id
outputs.priority = order.total > 1000
return res.body
```

```json
"targets": [
  {"output": "body", "to": {"in": "response_body"}},
  {"output": "outputs", "key": "order_id", "to": {"in": "vars", "name": "order_id"}},
  {"output": "outputs", "key": "priority", "to": {"in": "vars", "name": "priority"}}
]
```

A **Result** row is where the returned value goes, at most one; an
**Output** row names one value of `outputs` by its key. The editor
suggests the names the script sets with `outputs.<name> =`; a name set
another way (`outputs["order-id"]`) can still be typed. A value is
converted as a returned value written to a variable is: any JSON value,
a table becoming an object or an array; a function or another value JSON
cannot hold fails the step. A name the script did not set writes
nothing. A list with Output rows and no Result row throws the returned
value away, so such a step holds no body for it and runs on the head.
Removing every row leaves an empty list, stored as `"targets": []`,
and the editor says under **To** that the step writes nothing: it only
keeps what it returned and set in `outputs` for the steps after it
([step outputs](#step-outputs), `steps.<id>.body` and
`steps.<id>.outputs.<name>`). An empty list never means the default
body; **Add target** on it brings the default **Result** row back.
On the response side such a step can set the status: an Output row to
**Response status** (`{"in": "response_status"}`) writes the value as
the status code, `outputs.status = 503`. A step that holds the body runs
after the status line is set and cannot. A script that fails writes
none of its outputs. A
[record script](#a-script-per-record) (`each`) takes no Output rows.

`return res.body` on a response step sends the body on unchanged. The
proxy writes a new `Content-Length` for a new body, and compresses it
again when the body came compressed. Without a second value the
`Content-Type` header stays what it was, with one exception: a body that
is exactly what `json.encode` or `xml.encode` returned in the script
gets `application/json` or `application/xml`, unless the header already
names that kind (`application/json`, `text/json` or a `+json` type for
JSON, `application/xml`, `text/xml` or a `+xml` type for XML), which
then stays as it was, charset included. So an XML body turned into JSON
with `return json.encode(output)` goes on as `application/json`, and
the step's outcome says the header came from `json.encode`. A body the
script builds or edits after the encode keeps the header it had, so a
script that turns one format into another that way names the new one:

```
return json.encode(rows), "application/json"
```

A second value always wins.

The header is replaced where it stands, its name written as it was
(`Content-Type`, `content-type`), and added when the message had none.
The value must be one header value: not empty, at most 256 bytes, no
line break, tab or other control character, no leading or trailing
space. Anything else fails the step, as does a second value that is not
a string or `nil`, or a content type returned with a `nil` body
(`a content type needs a body string`); the message then goes on as it
was. When several
body steps set one, the last one wins, and each later step's
`content_type` is the one set before it. On the request side the head is
held until the body steps have run on every path, so the upstream always
gets the new header. The exchange records the head as it was sent, with
the `Content-Type` before the steps kept as the original, so
[**Changes on this exchange**](#step-outcomes) shows it as a changed
header; as with a [Rewrite](#the-rewrite-and-transform-plugins) step
that sets the header, the recorded body is still the one that came in.

A request header built from two others, with **To** set to a request
header (the step holds no body):

```
return req.headers["x-tenant"] .. "/" .. req.headers["x-user-id"]
```

A plain-text body made upper case:

```
return string.upper(res.body)
```

A form field changed in place (`string.gsub` returns the new string and
a count; the parentheses keep the string only):

```
return (string.gsub(res.body, "qty=%d+", "qty=5"))
```

The second column of a CSV body doubled, line by line:

```
return (string.gsub(res.body, "([^,\n]*),(%d+)", function(name, n)
  return name .. "," .. string.format("%d", tonumber(n) * 2)
end))
```

A CSV body of `name,count` lines turned into JSON, with its new type
(`tonumber` gives a float here, which JSON would write as `1.0`;
`math.tointeger` makes it `1`):

```
local rows = {}
string.gsub(res.body, "([^,\n]+),(%d+)", function(name, count)
  rows[#rows + 1] = obj("name", name, "count", math.tointeger(tonumber(count)))
end)
return json.encode(rows), "application/json"
```

### JSON in a script

`json.decode(res.body)` turns a JSON body into Lua values, and
`json.encode(value)` turns them back into the string to return. A
weather response reduced to the temperature series, renamed:

```
local payload = json.decode(res.body)
local hourly = payload.hourly or {}

return json.encode(obj(
  "latitude", payload.latitude,
  "longitude", payload.longitude,
  "times", hourly.time,
  "temperatures", hourly["temperature_2m"]
))
```

A body that is not JSON makes `json.decode` raise an error, which skips
the step; test `res.content_type`, or call `json.decode` under `pcall`, when
a step sees both kinds:

```
local ok, payload = pcall(json.decode, res.body)
if not ok then return res.body end
payload.seen = true
return json.encode(payload)
```

| JSON | Lua |
|------|-----|
| object | a table with string keys |
| array | a table with keys 1..n |
| string, number, `true`, `false` | string, number (64-bit integer or float), boolean |
| `null` | `json.null`, a value that is not `nil` |

Reading a field that is not there gives `nil`, so `if item.discount then`
works. `json.null` is a table, and so true in a condition: test for it
with `item.x == json.null`. An object `json.decode` builds keeps its key
order through `json.encode`; keys the script adds come after the
original ones. A table a script builds itself is an array when its keys
are exactly 1..n and an object otherwise, and an empty one is an object.

`tonumber` returns an integer for integer text (`tonumber("42")` is `42`,
and `json.encode` writes `42`), as Lua 5.3 does; decimal and exponent
text stays a float.

Plain Lua table constructors lose key order and drop keys whose value is
`nil`. That is right for Lua and wrong for an API mapping, so the script
gets helpers:

| Helper | Purpose |
|--------|---------|
| `obj("k1", v1, "k2", v2, ...)` | An object with the keys in this order. A `nil` value becomes JSON null and the key is kept; an `omit_blank(...)` value that was blank leaves the key out |
| `arr(...)`, `arr()` | An array of the arguments (`nil` is null, a blank `omit_blank(...)` is left out); `arr()` is an empty array |
| `blank(v)` | `true` for `nil`, `json.null`, and a string that is empty or only whitespace; `false` for anything else, `false` and `0` included |
| `omit_blank(v)` | `v`, or, when `v` is blank, a value that `obj` and `arr` leave out: `"pushed", omit_blank(build.pushed)` writes `pushed` only when it has a value. An argument list takes no `if`, so this is how a key is left out inline. Anywhere else (a plain table, a return value) an omitted value fails the step, saying so |
| `map(list, fn)` | An array of `fn(element, index)` for each element of `list`; an element for which `fn` returns `nil` is left out, so `map` also filters |
| `merge(a, b, ...)` | A new object: `a`'s keys in order, then the keys of the later tables `a` does not have. On a key both have the later value wins, in the place the key first had, and two objects under one key are merged the same way (deep); arrays and other values are replaced. `nil` arguments are skipped, the tables given are left as they were |
| `fail(type, message, status)` | Ends the script and fails its step with that error, as a [Fail](#the-fail-plugin) step does: see [Failing on purpose](#failing-on-purpose) |
| `now()`, `now("ms")`, `now("unix")` | The time now: ISO 8601 text in UTC to the second (`"2026-10-23T18:50:03Z"`), or Unix milliseconds or seconds as integers |
| `time.add(t, seconds)` | `t` moved by `seconds` (negative goes back): ISO 8601 text gives ISO text back, a Unix number a number. `time.add(now(), 3600)` is an hour from now |
| `uuid()` | A random UUID (version 4) |
| `random.int(min, max)`, `random.pick(list)`, `random.string(n, alphabet)` | A random integer in `min..max` (both included), a random element of a non-empty array, and `n` random characters (letters and digits unless `alphabet` is given) |
| `random.seed(v)` | Seeds the random helpers, `uuid()` included, from `v` (text or a number) for the rest of the run: the same `v` gives the same values, so `random.seed(req.path)` is random but stable per path |
| `json.null` | JSON null |
| `json.decode(s)`, `json.encode(v)` | A JSON string to Lua values, and Lua values to a JSON string |
| `json.encode(v, { omit_nulls = "objects", omit_empty = true })` | The same, leaving things out. `omit_nulls` says where a null is dropped: `"none"` (as when left out) keeps every null, `"objects"` drops an object key whose value is null, `"arrays"` a null element of an array, `"all"` both. `omit_empty = true` then also drops an object or array left empty (or empty to begin with), innermost first, so `{"status": "UP", "error": {"type": null}}` with both becomes `{"status": "UP"}`. The value itself always stays, `{}` at worst. A starter writes both options with their defaults, so they are in view |

A mapping that turns each element of the `resultSet1` array into an
object of three renamed fields, and makes that array the body:

```
local payload = json.decode(res.body)

return json.encode(map(payload.resultSet1, function(item)
  return obj(
    "company_code", item.CompanyCode,
    "item_number", item.ItemNumber,
    "list_price", item.ItemListPrice)
end))
```

### XML in a script

`xml.decode(res.body)` parses an XML body into an element tree, and
`xml.encode(tree)` writes one back as the string to return. An element
is a table of three fields:

| Field | Holds |
|-------|-------|
| `name` | The element's name as written, prefix included: `"order"`, `"soap:Envelope"` |
| `attrs` | The attributes, name to value, in the document's order (like `obj`) |
| `children` | The child elements and the text between them, in document order; text is a string |

```
<order id="7"><item sku="a">2</item>
</order>
```

decodes to an `order` element whose `attrs` are `id = "7"` and whose
`children` are the `item` element and the string `"\n"`. Whitespace
between elements is text like any other, kept so the document comes back
as it was. Namespaces are not resolved: `xmlns` and `xmlns:x` are
attributes like the others. `xml.decode` answers the root element; the
XML declaration is not part of the tree.

| Helper | Purpose |
|--------|---------|
| `xml.decode(s)` | An XML string to its root element |
| `xml.encode(node)`, `xml.encode(node, {declaration = true})` | An element to an XML string; with `declaration`, it starts with `<?xml version="1.0" encoding="UTF-8"?>` and a line break |
| `xml.element(name, attrs, children)` | A new element; `attrs` is an `obj(...)` or `nil`, `children` a table or `nil` |
| `xml.find(node, "a/b")` | The first element at that path of child names below `node`, or `nil`; `*` matches any name |
| `xml.findall(node, "a/*")` | All the elements at that path, as an array |
| `xml.text(node)` | The element's text, its descendants' included, concatenated |
| `xml.attr(node, name)` | The attribute's value, or `nil` |
| `xml.totable(node)`, `xml.totable(node, {arrays = {"item"}})` | The element as a table for `json.encode` (below) |

The elements `xml.find` and `xml.findall` return are part of the tree:
change one and `xml.encode` writes the change. An order's `id` changed,
its total replaced, and an element added:

```
local input = xml.decode(res.body)
input.attrs.id = "8"
local total = xml.find(input, "total")
total.children = { "6" }
table.insert(input.children, xml.element("note", obj("lang", "en"), { "thanks" }))
return xml.encode(input)
```

An attribute set to `nil` or `json.null` is left out, and numbers are
written as text. In `children`, a `nil` or an empty string is left out,
and an array, such as the one `map` returns, is spliced in where it
stands, so `{ title, map(rows, fn) }` writes the title and then each row. A plain table works as an element too
(`{ name = "a", children = { "x" } }`), but its attributes come out in
Lua's order; use `obj` to choose it.

`xml.totable` turns an element into a table `json.encode` writes, so an
XML response can be served as JSON:

```
local input = xml.decode(res.body)
return json.encode(xml.totable(input)), "application/json"
```

The rules, applied to every element:

- The result is `{ [root name] = value }`.
- An element with no attributes and no child elements is its text
  (`""` when empty): `<total>5</total>` is `"total": "5"`.
- Any other element is an object: each attribute as `"@name"`, then
  `"#text"` with its text when that is not only whitespace, then each
  child element's name with its value, names in the order they first
  appear.
- A name that appears once is one value; a name that appears more than
  once is an array. So one `<item>` gives an object where two give an
  array; list the names that must always be arrays in `arrays`
  (`xml.totable(input, {arrays = {"item"}})`).
- Mixed content, text with elements between it, puts all its text in
  `"#text"` and loses where the elements stood.

```
<order id="7"><item sku="a">2</item><item sku="b">3</item><total>5</total></order>
```

becomes

```
{"order":{"@id":"7","item":[{"@sku":"a","#text":"2"},{"@sku":"b","#text":"3"}],"total":"5"}}
```

`xml.encode(xml.decode(res.body))` gives the body back byte for byte when
it is written the way `xml.encode` writes, and otherwise normalises it:

- The XML declaration is gone; `{declaration = true}` writes the
  standard one.
- Comments and processing instructions are dropped.
- A CDATA section becomes escaped text: `<![CDATA[<b>]]>` is written
  `&lt;b&gt;`.
- An empty element is written `<a/>`, `<a></a>` included; attributes are
  double-quoted; spaces inside tags are dropped.
- Text escapes `&`, `<` and `>`, so `x > y` is written `x &gt; y`;
  attribute values escape `&`, `<`, `>`, `"`, tab and line breaks
  (`&#9;`, `&#10;`). Character references (`&#65;`) are written as the
  character.
- XML turns a line break in an attribute value into a space and
  `\r\n` in text into a line feed, before the script sees either.
- Namespace declarations come first among an element's attributes.
- Whitespace before and after the root element is dropped.
- Whatever the document's encoding, the strings, and so the output, are
  UTF-8.

`xml.decode` refuses a document with a `DOCTYPE`: no DTD is read, no
entity is declared or expanded, and nothing is fetched, so a document
that names a file or a URL, or expands an entity a billion times, is a
Lua error rather than a risk. So is a document that is not well-formed
(the error names its line, never its content), one with content after
the root element, and one nested deeper than 256 elements. As with
`json.decode`, a step that sees other bodies too can call it under
`pcall`. `xml.encode` raises an error for a name that is not an XML name
and for text with characters XML cannot hold.

### A script per record

A script that defines a function `each` at its top level is called once
for each element of a JSON array body, or for each child element of an
XML body's root, instead of once for the whole body:

```lua
local currency = vars.currency          -- runs once, before the first record

function each(record)
  if record.status == "deleted" then return nil end   -- left out
  return obj("id", record.Id, "price", record.Price, "currency", currency)
end
```

The code outside `each` runs once, before the first record: it can read
the headers, `vars` and the other message, but not the body. `each` gets
one element, decoded, and returns what goes in its place; `nil` (or
nothing) leaves the element out. The body becomes a JSON array of what
`each` returned, in order, with `Content-Type: application/json` unless
the message already says JSON.

Such a step [streams](#streaming-the-body): the proxy does not hold the
array, it calls `each` on the elements as they arrive and sends what it
returns on, so a large array costs only the memory of one element. It
holds the body as before, with the same result, when another step of the
side holds it, and when the script also reads its whole body (`res.body`
or `req.body`) or writes somewhere other than its body.
While the script defines `each`, the Script editor shows under it **How
the body goes through the script**: each part of the body in order (the
keys before the array, each element, the keys after it), the function
that gets it, decoded, and that what it returns is encoded and sent in
its place, or that the part is sent unchanged. A starter script opens
with a short comment listing the three functions and what each gets.

- An XML body's records are the child elements of its root. `each` gets
  one as [`xml.decode`](#xml-in-a-script) gives an element, and returns
  an element (written as `xml.encode` writes one), a string (written as
  it is) or `nil`. Everything else stays as it came: the XML declaration,
  the root's start and end tags, and the text and comments between the
  records, including the whitespace around a record left out. The
  content type becomes `application/xml` unless the message already says
  XML. A record that uses a namespace prefix the root declares keeps the
  prefix in its name, as `xml.decode` keeps it.
- When the array is inside a JSON object, as in
  `{"customers": [...], "total": 3}`, the script names it with a
  `stream` line at its top:

  ```lua
  stream { from = "$.customers", as = "people" }
  ```

  `from` is where the array is: `$.customers`, or `$.data.items` for one
  deeper down (jq's `.customers[]` and `$.customers[*]` are read the
  same; object keys only, no array positions); `$`, or no `stream` line,
  is the body itself. `as` is the name the array is sent under, its own
  when left out; `as = "$"` sends the array alone and drops everything
  around it. Both must be written as plain strings: the proxy reads them
  before the body arrives. `omit_nulls` and `omit_empty` may be given
  there too, with the values `json.encode` takes (above), and apply to
  everything `each`, `head` and `tail` return; an element left a null or
  empty that they would drop is left out of the array and counted as
  dropped, and the objects on the way to the array stay even when left
  empty. `each` is then called for each element of that
  array, which streams as above. The keys before and after it are left
  out, unless `head` and `tail` below return them: with neither,
  `{"customers": [...], "total": 3}` becomes `{"customers": [...]}` (in
  the objects on the way, for an array deeper down). When keys after the
  array were left out this way, the step's result says so with
  `keys_after_left_out: true` next to its `records` and `dropped`
  counts. The content type
  follows the same rule. A body
  without that array (a key missing, or not an array) goes on unchanged,
  and the step is recorded as skipped (`records_not_found`). The editor
  warns when the step's exchange has no array at `from`.
- With the array inside the body, the script can also change the keys
  around it, with two more functions:

  ```lua
  local currency                   -- set by head, read by each

  function head(h)                 -- once, before the first record
    currency = h.invoice_amount_currency
    return obj("invoice", h.invoice_number, "amount", h.invoice_amount)
  end

  function each(row)               -- each element of $.rows, as it arrives
    return obj("account", row.account, "amount", row.amount, "currency", currency)
  end

  function tail(t, stats, h)       -- once, after the last record
    local outer = merge(h, t)      -- every key outside the array
    return obj("file", outer.file_name, "row_count", stats.records)
  end
  ```

  `head(h)` gets the keys that come before the array, decoded: the
  objects on the way to it with the keys before it (for `data.items`,
  `h.data` holds the keys of `data` before `items`). What it returns is
  sent in their place, and the array follows it. `tail(t, stats)` gets
  the keys after the array the same way, and `stats.records` and
  `stats.dropped`, what `each` did; what it returns is sent after the
  array. `tail(t, stats, h)` also gets `h`, the keys before the array as
  `head` got them (not what it returned); `merge(h, t)` gives every key
  outside the array in one object, nested objects merged (for
  `data.items`, `outer.data` holds `data`'s keys from both sides). Either returning `nil`, or not
  being defined, leaves its keys out, as `nil` from `each` leaves an
  element out; to keep them, return them (`return h`, `return t`), which
  writes them again compactly. What they return must be an object that keeps every object on the
  way to the array (`data` for `data.items`), and must not hold the
  array's own key: the array goes last in each object before it, and its
  key is written there. Anything else fails the step (`invalid_result`).
  The proxy holds the bytes before the array until it starts, at most
  16 MiB: a body without the array, or whose array begins later than
  that, goes on unchanged. It holds the bytes after it until the body
  ends for a script with `tail`, again at most 16 MiB;
  the array itself still
  streams. `head` runs after the code outside the functions, before the
  first record, and what it sets survives the reset every 1,000 records
  below. Both need an array inside the body; a script that defines one
  without it is refused, and with `as = "$"` `tail` is refused and
  `head` may only set locals (it must return `nil`). The starter writes them for the keys of its sample. Which
  keys each gets is decided by where they come in that body, so they only
  work if the upstream sends its fields in the same order every time: a
  key that comes before the array in one response and after it in the
  next goes to `head` in the first and to `tail` in the second.
- A body that is neither a JSON array nor XML goes on unchanged, and the
  step is recorded as skipped.
- Every 1,000 records the script goes back to the state it had just
  after its top-level code (and `head`) ran: what they set stays,
  changes `each` made are lost. Do not count or collect across records in
  globals; `tail` gets the counts in `stats`.
- The step's **Timeout** applies to the records of each piece of the
  body as it arrives; the whole body may take at most the tenant's read
  timeout. The memory limit applies to the records being mapped, not to
  the body.
- A script with `each` cannot call `pipeline.call`: saving one is
  refused.
- An XML body is split at its root only: records deeper in the document
  (a SOAP body's items) are not reached. A `DOCTYPE` is refused.
- An error in `each`, or a limit, after records already went out cannot
  get an error status any more: a response is cut off where it stopped,
  a request's client gets the proxy's error, and on HTTP/2 the stream is
  reset. The execution records the step failed with its type
  (`script_error`, `timeout`), as described in
  [Streaming the body](#streaming-the-body).

### Limits and failures

A script runs without `io`, `file`, `os`, `package`, `require`, `load`,
`loadfile`, `loadstring`, `dofile`, `print`, `eprint`, `debug`,
`collectgarbage` and `string.dump`: it sees `req`, `res`, `vars`,
`tenant` and, in a catch or On error, `err`, and nothing else, not the method, the path
or the status; it writes its **To** and, for a body, the content type,
and may [call another pipeline](#calling-another-pipeline-from-a-script). Each
call starts from the prepared script, so a global one request sets is
gone in the next. A call has limits:

- **Time**: the step's [timeout](#timeouts-and-the-deadline) (10
  seconds unless set), or the pipeline's budget left when that is less.
  A script still running then is stopped.
- **Memory**: sixteen machine words per byte of what it gets (the bodies,
  the variables, the earlier steps' outputs and the inputs), at least
  128 MiB, for everything the call holds. A single string operation
  (`string.rep`, `table.concat`, `string.format`, `string.gsub`,
  `json.encode`, `xml.encode`) that would build a string larger than a quarter of that
  stops with an error before it starts, and so does a returned string
  that large. The body itself counts once against the limit, and the
  string limit is at least 32 times the body, so the body and a result
  several times its size always fit.

A script stopped by its time fails with `timeout`; one stopped by the
memory limit or by a runtime error (reported with its line, `line 3:
…`) fails with `script_error`; a result its target cannot take fails
with `invalid_result`, with the message above. The step's
[On failure](#when-a-step-fails) decides what follows; its target is
left as it was. The [execution](#step-outcomes) records the type and the
message, and the proxy's log names the tenant, the pipeline and the
step, never the body. A script that returns nothing is skipped
(`no_result`). When it ran, the step records its run time (`time_us`),
the script's run with the pipelines it called. The step's own time in
the [execution](#step-outcomes) leaves those pipelines out and covers
preparing the script's input and taking its result. Its reductions
include the work of the process the script runs in, and leave out the
pipelines it called too.

### The error a script handles

In a catch or On error a script reads the error it handles as `err`:
`err.type`, `err.message`, `err.status`, `err.step_id`,
`err.attempt`, `err.target`, `err.outputs` and [its details](#the-errors-details),
`err.step`, `err.request`, `err.response` and `err.answer` (nil when the
error has none). (`error` stays Lua's own function.) Elsewhere `err` is `nil`.

### Failing on purpose

A script that finds something wrong fails its step with an error of its
own with `fail(type, message, status)`, as a [Fail](#the-fail-plugin)
step does, without a choice and a Fail step after it:

```lua
for _, dependency in ipairs(input.health or {}) do
  if dependency.status ~= "UP" then
    fail("dependency_down", dependency.name .. " is down", 503)
  end
end
```

The script stops there and the step fails with that type, message and
status: a [try](#choice-and-try)'s catch or [On error](#on-error) matches
it by its type, and a Respond there answers with `${error.status}`. When
nothing answers it, the client gets the [error answer](#the-error-answer)
with that status and message, as for a Fail step, so write the message
for the client. The
type is a slug (lowercase letters, digits, `-` and `_`, at most 64),
`failed` when `nil`; the message is text of at most 2000 bytes, `failed
on purpose` when `nil`; the status, optional, a number from 100 to 599.
Anything else fails the step with `script_error`, as an error in the
script does. Lua's own `error(...)` also fails the step, always as
`script_error`, so `fail` is how a script tells a deliberate failure from
a fault in itself. `pcall(fail, ...)` catches it, as `pcall` catches any
error. In a script per record the step fails with the type and message;
the body is already on its way out by then, so the status does not
apply.

### Calling another pipeline from a script

`pipeline.call("name")` runs another pipeline of the tenant, named or by
id, as a [Call pipeline](#the-call-pipeline-plugin) step would: its
Before, own Implementation steps and After, on the side the script's
step stands on.
It runs on the exchange as the step started it, plus what earlier calls
in the same script wrote, not on the script's own changes to `req` or
`res`; afterwards the script reads `req` and `res` as the call left
them, and what the called pipeline wrote to them stays on the exchange
whatever the script returns. The called pipeline's variables are its
own: each call starts with none, and the script's `vars` are the same
after the call as before it. What the called pipeline works out comes
back as its result.

```lua
pipeline.call("tax")
return req.headers["x-tax"]
```

A table as the second argument passes inputs, which the called pipeline
reads as [its inputs](#inputs-and-the-result), and the call returns the
called pipeline's result (a table when it is JSON):

```lua
local part = pipeline.call("get item", {item_number = req.path_params.id})
return part.PartNo
```

A called pipeline with no result returns `true`, so `if
pipeline.call("tax") then … end` works either way. In a called pipeline
a script reads its inputs from the global `input` (`input.item_number`,
`nil` when the caller did not pass it; empty outside a call). A called
pipeline that [declares its parameters](#declared-parameters) checks the
table as it does a Call step's inputs: defaults filled, values
converted, and a missing required one or a name it does not declare
raised as an `input_error`. The table is checked only when the call
runs; a save cannot read it.

A failure of the called pipeline is raised as a Lua
error naming the pipeline and its message; a script that does not catch
it with `pcall` fails with the called pipeline's error type. The call
counts against the step's time, and one made after it is spent is
refused. A called pipeline that answers (a Respond step) fails the call:
a script cannot answer, use a Call pipeline step.

### Starter scripts

When the pipeline has an exchange to [preview](#previewing-against-the-recorded-exchange)
against, a new Script step starts with a script generated from its
input instead of `return req.body` (`return res.body` on the response).
A starter reads its own side, `req` on a request step and `res` on a
response step; the examples here are a response step's. The input is
the body the step will
get: the exchange's body on the step's side as the earlier enabled steps
on that side leave it, run as the preview runs them (with body
transformations off for the tenant, an earlier body step does not run,
and neither does the script, so there is no input to build from). For a
step in **Full body** mode (a new step's) the script decodes the body
into `local input`, builds `local output` with an `obj(...)` per object, keys in the input's
order, and a `map(...)` per array of objects (`map(input, …)` for a body
that is itself an array), and returns it through `json.encode`. In
**Stream** mode the script is a [record script](#a-script-per-record)
over the body's array: `function each(item)` returns each element
rebuilt with `obj(...)`; for an object holding exactly one array of
objects (reached through keys that are plain names, as `customers` or
`data.items`) its `stream` line names that array (`as` set to its own
name, ready to change), and `head`/`tail` rebuild the keys around it.
For a body with no such array, Stream gives a record script that
returns each element as it is, saying to set `from`. In Full body the
script sets no content type, and as written it returns its input
unchanged, every field there to rename, drop or compute. Only key names go into it, never values. A key that is not a
Lua name is read with brackets (`input["temperature 2m"]`), and each
nested object is read once into a `local` with `or {}`, so a body
without it gives nulls rather than an error.

For an XML input the script decodes it with `xml.decode` and rebuilds
the document's structure with `xml.element`, element names and
attribute names only, never text or values, and returns
`xml.encode(output)`:

```
<order id="7"><customer>Ann</customer><item sku="a">1</item><item sku="b">2</item></order>
```

gives

```
local input = xml.decode(res.body)
local customer = xml.find(input, "customer")

local output = xml.element("order", obj("id", xml.attr(input, "id")), {
  customer and xml.element("customer", nil, { xml.text(customer) }),
  map(xml.findall(input, "item"), function(item)
    return xml.element("item", obj("sku", xml.attr(item, "sku")), { xml.text(item) })
  end)
})

return xml.encode(output)
```

- Attributes are `obj(...)` of `xml.attr` reads, in the document's
  order, namespace declarations included.
- An element with text gets `{ xml.text(element) }`; an empty one no
  children.
- A child element that appears once is read into a `local` and written
  as `customer and xml.element(...)`, so a body without it leaves it out
  rather than raising an error.
- Same-named elements side by side are a `map` over
  `xml.findall`, covering every attribute and child any of them has. The
  array `map` returns is spliced into the children where it stands, and
  a `nil` child is left out.
- An element whose children cannot be rebuilt in their order, text among
  its elements, or a name repeated apart (`<a/><b/><a/>`), copies them as
  they are (`p.children`), with a comment saying why.
- `{declaration = true}` is passed when the input starts with an XML
  declaration.

As written, the script returns the input as `xml.encode` writes it (see
[the normalisations](#xml-in-a-script)), with the whitespace between the
elements it rebuilds dropped: indentation goes, text inside an element
stays, and an element whose children are copied keeps its whitespace.
Elements one `map` rebuilds share one attribute list, so their
attributes come in the order first seen. A document whose script would
be over the 64 KiB a step takes gets `local output = input` instead,
which returns the tree as it is. An input that is not XML, or has a
`DOCTYPE`, gets `return res.body`. For any other input (text, a form,
bytes that are not text, JSON with no object in it) the script is
`return res.body`, which sends it on as it is, and so it is when there is
no input body at all.

**Generate from**, beside the language, builds that script again from
the body picked beside it: **step input** (the default), the step's input
as the steps before it are now, or the **recorded request body** or
**recorded response body**, the exchange's body as it was recorded. The
script reads the step's own side whichever body it is built from, so a
recorded body is a sample of the shape to expect. It asks first when the
source holds something else, and says why under the button when there is
no body to build from (none recorded, empty, over the cap, not stored as
text, or body transformations off). After **Call upstream now**, a response
step's input is the response from your call, so a response recorded
only in part still gives a full script once you have called the
upstream; the JSON field suggestions for the response follow the same
body. Switching **Request** and
**Response** swaps the generated script for the other side's (or
`return res.body`, when that side has no body) as long as you have not
edited it; an edited source stays.

On a JSON body a Script step that decodes and encodes it costs about
twice what decoding and writing the JSON costs, most of it moving the
data into Lua and back, so prefer a Transform step where its actions
are enough. A script that works on `res.body` as a string pays for no
decoding.

## The Configuration plugin [pro]

A Configuration step replaces tenant settings, or adds to them, and
replaces a reverse site's **Add Server-Timing**, for the requests its
pipeline matches. It needs the `configuration_plugin` licence feature:
without it **Add step...** does not offer it, and a Configuration step
already stored is kept but never applied (see
[Steps whose plugin is not available](#steps-whose-plugin-is-not-available)).
It never changes the request; it hands its values to the forwarder.

| Field                     | Setting key           | Values |
|---------------------------|-----------------------|--------|
| **Retry Policy**          | `retry_policy`        | `disabled`, `safe`, `idempotent`, `all_methods` |
| **Timeout (milliseconds)** | `timeout_ms`         | 1000 to 600000 |
| **Protocol Preference**   | `protocol_preference` | `http1`, `http2` |
| **Spool threshold (bytes)** | `spool_threshold_bytes` | 65536 to 1073741824 |
| **Large bodies**          | `large_body_recording` | `file`, `truncate` |
| **Record exchange**       | `record_exchange`     | `true`, `false` |
| **Record execution**      | `record_execution`    | `true`, `false` |
| **Response decompression** | `response_decompression` | `true`, `false` |
| **Add Server-Timing**     | `send_server_timing`  | `true`, `false` |
| **Pipeline call traceparent** | `pipeline_calls_send_traceparent` | `true`, `false` |
| **Redact headers**        | `redact_headers`      | header names |
| **Redact query parameters** | `redact_query_params` | parameter names |
| **Redact request body**   | `redact_request_body` | regular expressions |
| **Redact response body**  | `redact_response_body` | regular expressions |

**Use Tenant Default**, or an empty timeout, spool threshold or list,
leaves the tenant setting in force; **Use Site Default** leaves the
reverse site's **Add Server-Timing** in force. In the editor a list takes one
entry per line; over the API and MCP it is an array of strings, or one
string for a single entry. The five on/off fields also read `on`/`off`
and `yes`/`no`.

- **Retry Policy** replaces the tenant's retry policy for a request the
  upstream received but did not answer (a timeout or a dropped connection
  on the response): **Disabled** never re-sends, **Safe** re-sends GET,
  HEAD, OPTIONS and TRACE, **Idempotent** adds PUT and DELETE, **All
  Methods** re-sends anything. A request whose body has already been sent
  upstream is never re-sent under any policy.
- **Timeout (milliseconds)** replaces the tenant's read timeout for that
  request: the wait for the upstream's response head, the gap allowed
  between response chunks, and the idle window of the request-body floor.
  On HTTP/2 it bounds the request-body floor and a bridged stream's idle
  guard only.
- **Protocol Preference** replaces the tenant's outbound protocol
  preference: **HTTP/2** sends an HTTP/1.1 request upstream over HTTP/2
  through the bridge, **HTTP/1.1** keeps or bridges to HTTP/1.1. It never
  enables a protocol the tenant's allowed outbound protocols exclude, and
  the tenant's bridging control still applies.
- **Spool threshold (bytes)** replaces the tenant's spool threshold for
  that exchange's held bodies: a request or response body the
  pipelines' body steps hold stays in memory up to it and is written to
  disk past it ([body size](#body-size)). A string of digits is read as
  the number. It does not apply to the response of a
  [Request](#the-request-plugin) step's call, which uses the tenant's.
- **Large bodies** replaces the tenant's
  [**Large Payload File Storage**](tenant-settings.md#recording) domains
  for the exchanges the pipeline matches: how a request or response body
  over the inline threshold (64 KB unless the installation sets another)
  is recorded, and the copy a body step rewrote with it. **Record in full
  to a file** (`file`) keeps the whole body in the body storage
  directory, as for a listed domain, so the
  [preview](#previewing-against-the-recorded-exchange) can run on it;
  **Record the first part only** (`truncate`) keeps its first 64 KB,
  even for a listed domain. It changes only what is recorded, never what
  is forwarded.
- **Add Server-Timing** replaces the same switch on a
  [reverse site](reverse-proxy.md#trace-and-timing-headers) for the
  requests the pipeline matches: **On** adds the proxy's timings to the
  responses the upstream sends even on a site that has it off, **Off**
  leaves them out even on a site that has it on. It has no effect on
  forward-proxy traffic, and an answer a pipeline gives carries none.
- **Pipeline call traceparent** replaces the tenant's
  [setting of that name](tenant-settings.md) for the calls
  [Request](#the-request-plugin) steps make after this step, in this
  pipeline, in the pipelines after it and in On send sections. A call
  made before the Configuration step runs still follows the tenant. A
  Request step's own **Send traceparent** choice still decides for that
  step.
- **Record exchange** **Off** keeps a served exchange out of the
  [**HTTP**](app:/monitor?monitor_tab=http) tab and the exchange table:
  no row, no bodies, no pipeline executions, and a row the monitor showed
  while the request was still being read is removed when the exchange
  completes. The exchange still counts in the
  [**Metrics**](app:/monitor?monitor_tab=metrics) tab, and it does not
  count against the tenant's recording rate limit. An exchange that
  failed or was aborted is recorded anyway, so a failure is never
  hidden. **On** records as the tenant would.
- **Record execution** replaces the compile option **Record pipeline
  executions** (always on for pipelines that are not compiled):
  whether the exchange's rows in the
  [Executions](app:/pipelines?pipelines_tab=executions) tab are
  recorded. Nothing is recorded while **Record exchange** is off.
- **Response decompression** replaces the tenant's response
  decompression setting: whether a compressed response body is recorded
  decompressed. It changes only what is recorded, never what is
  forwarded.
- **Redact headers** and **Redact query parameters** add names to the
  tenant's [redaction](recording.md#redaction) lists for the exchange:
  their values are stored as `[REDACTED]` wherever the exchange keeps
  them (request and response headers, the URL and query, the request as
  it was before the pipelines, the executions). Names compare without
  regard to case.
- **Redact request body** and **Redact response body** add regular
  expressions to the tenant's body patterns, for that side only: every
  match is stored as `[REDACTED]`, in the body, in a body kept in a
  file, and in the copy a body step rewrote. A pattern that does not
  compile is refused on save. The size limit of body redaction applies
  as to the tenant's patterns.

The four redaction lists apply whether the tenant's own redaction is on
or off; with it on, they add to the tenant's lists. They cover HTTP
exchanges, not WebSocket sessions or messages.

A value the plugin cannot read is refused on save. A stored value it
cannot read (written by hand, or from an older release) is listed in red
in the step and ignored until you pick a value. When several
Configuration steps set the same key — in one pipeline or across a
continue cascade — the earliest step wins, key by key, except the four
redaction lists, which are combined: every step's entries are redacted. A tenant running
compiled pipelines must recompile before a change takes effect. The
[Executions](app:/pipelines?pipelines_tab=executions) tab lists the
overrides each step contributed to a request.

## The Authorize plugin [pro]

An **Authorize** step sends the request with the token of the tenant's
[auth profile](variables-and-auth-profiles.md#auth-profiles) for the
host it goes to, in its `Authorization` header. It is meant for your
clients' traffic through the proxy: a client that should not hold the
service's credentials sends its request without them, and a pipeline on
the service's host adds them. It needs the `auth_profiles` licence
feature: without it **Add step...** does not offer it, and a stored
Authorize step is kept but never applied (see
[Steps whose plugin is not available](#steps-whose-plugin-is-not-available)).
It stands in Before only, and has no settings. A pipeline with the
**Host Pattern** `api.example.com`:

```json
{"before": [{"plugin": "authorize", "settings": {}}],
 "implementation": [{"plugin": "continue"}]}
```

With an enabled profile for `api.example.com`, a client's
`GET https://api.example.com/v2/orders` through the forward proxy goes
upstream with `Authorization: Bearer <token>`. The profile is the one a
[replay](replay.md) to that URL uses, chosen as
[Which profile applies](variables-and-auth-profiles.md#which-profile-applies)
says, from the URL as it stands at the step (after an earlier Rewrite).
On a reverse site it is the site's upstream, not the public hostname the
client called.
The token is fetched once and reused until it is about to expire, and a
profile's `{{VARS}}` resolve from global variables. An `Authorization`
header the client sent keeps its case and only its value is replaced.

A request to the profile's own **Token URL** (the same scheme, host,
port and path; the query aside) goes on as it came, with no token added
and none fetched: it is a token request, most often the proxy's own
fetch, which goes out through the proxy and so meets the pipeline when
the token endpoint is on the service's host. Its execution says
`token_request: true`.

When no enabled profile applies to the request, or its token cannot be
fetched, the step fails with `auth_failed`, naming the profile or the
URL, never the credentials, and the request is not sent without its
token: the step's **On failure**, a try or [On error](#on-error) decides
what the client gets. `${error.status}` is empty for it.

The header the step writes is added to the exchange's redacted headers,
as a [Configuration](#the-configuration-plugin) step's **Redact headers**
would, so the exchange records `[REDACTED]` in place of the token
whether or not the tenant's own redaction is on. The step's execution
names the profile it used. The editor's preview fetches no token: there
the header reads `(token of auth profile "<name>")`, so you see which
profile applies without a token on the screen.

### When the service answers 401

The service may revoke a token before it expires. When it answers a
request that carries the step's token with a `401`, the proxy holds that
answer back, fetches a new token and sends the request once more with
it; the client gets the answer to the second request and never sees the
`401`. This happens once per request: a `401` to the new token goes to
the client. Requests that get a `401` at the same time share one new
token. When the new token cannot be fetched, the client gets the
service's `401` as it came, with the pipeline's After steps run on it as
on any answer.

A request can only go again when the proxy still has all of it:

- a request without a body (a `GET`, a `DELETE`, a WebSocket handshake);
- an HTTP/2 request with a body, to an HTTP/2 service, up to 1 MiB, when
  no step holds the body;
- an HTTP/1.1 request with a body, to an HTTP/2 service, up to 1 MiB;
- an HTTP/1.1 request to an HTTP/1.1 service whose body the proxy held
  whole anyway: a call a [Request](#the-request-plugin) step makes, or a
  request whose body a step reads.

An HTTP/1.1 request whose body went on to an HTTP/1.1 service as it
arrived, an HTTP/2 request with a body to an HTTP/1.1 service, an HTTP/2
request whose body a step holds, a request that ended with trailers, and
a CONNECT tunnel the proxy does not intercept cannot go again; their
`401` goes to the client. So does a `401` whose body is larger than
64 KiB; from an HTTP/1.1 service the client gets a `502` instead, since
part of the `401` has been read by then.

The exchange is recorded once, with the answer the client got; its
**Timing** section says **Auth token: renewed after a 401, request sent
again**, **Auth token: rejected with a 401 and not renewed** (the
renewal failed: no new token, or a `401` too large to hold), or **Auth
token: rejected with a 401; the request could not be sent again, so not
renewed** (one of the requests above that cannot go again), and the new
token's fetch is an exchange of its own in the same trace. A step
that writes `Authorization` after the Authorize step takes the header
over: its `401` is the client's.

A pipeline's [Request](#the-request-plugin) step whose call reaches a
service through a pipeline with an Authorize step gets the same: the
call is sent again with the new token before the step sees the answer.

## The Respond plugin

A **Respond** step answers the exchange itself:

```json
{"plugin": "respond", "settings": {"status": 200,
  "headers": [{"name": "X-Source", "value": "${var.source}"}],
  "body": "{\"status\":\"UP\"}", "content_type": "application/json"}}
```

- In Before, or among the Implementation's own steps, the upstream is
  not asked: the answer is served as a [mock](mocks.md#mock-responses)
  would be, after the request body, if any, is read or drained, and the
  After steps of the pipelines outside this one run on it
  ([how pipelines nest](#how-pipelines-nest)). In Before this
  pipeline's Implementation and After are skipped; among the
  Implementation's own steps the answer is the response the pipeline
  makes, and its After runs on it first.
- In After it replaces the response that came back; the upstream's
  status and headers are kept on the exchange as its original response,
  and the After steps of the pipelines outside this one run on the
  answer.
- In a catch or On error it answers the error, in whichever phase the
  error happened.

Its section stops at it; in Before no inner pipeline runs. **Status**
is a number of 100 to 599, 200 when left out, or a template that resolves to one (`${error.status}`); **Headers** are name
and value pairs whose values are templates; **Body** is a template, or
**Body from** reads a [location](#sources-targets-and-variables) instead
(a value that is not text is sent as its JSON); **Content type** is a
template too (`${error.answer.content_type}`) and adds a `Content-Type`
header when the headers have none, or none when it resolves to empty; a
value that is not one header value (over 256 bytes, a line break) fails
the step with `invalid_result`. It starts, on a new
step, as the response's content type on the exchange the
[preview](#previewing-against-the-recorded-exchange) runs on, which the
answer replaces; change or clear it. Templates resolve like
a [Rewrite value](#the-rewrite-and-transform-plugins): `${var.<name>}`,
`${error.<name>}`, `${error.outputs.<name>}`
([what a failed step selected](#statuses-errors-and-retries)),
`${method}`, `${path}`, [`${path.<name>}`](#path-templates),
`${client_ip}`, `${request_id}`, `${timestamp}`,
[`${allowed_methods}`](#answering-405-when-the-path-takes-another-method).
`Content-Length` and
`Transfer-Encoding` are the proxy's and refused on save; a header value
that resolves to a line break fails the step, and a `Connection` header
is replaced by the proxy's own; a template that resolves to a status outside 100 to 599
fails the step with `invalid_result`. A `HEAD` request, a 1xx, a 204 and
a 304 get no body. The exchange is recorded with the upstream **Not
called** (on the request) or **Replaced** (on the response), and its execution
names the step.

In the editor the **Body** is a code editor, as a Script's source is:
JSON is coloured and the placeholders, `${…}` and `{{…}}`, stand out
wherever they are. **Format** pretty-prints the body, with the
placeholders set aside while the JSON is read, so
`"dependencies": ${input.health}` stays as it is. Only the spaces and line
breaks change: keys keep their order and numbers stay as typed. A body
that is not JSON is left alone, and a line under it says so.

## The Fail plugin

A **Fail** step fails on purpose, for a [try](#choice-and-try) or
[On error](#on-error) to handle:

```json
{"plugin": "fail", "settings": {"type": "not_found", "message": "no route for ${path}", "status": 404}}
```

**Error type** is a slug of your choosing (`failed` when left out),
**Message** a template, and **Status**, optional, a number of 100 to
599 that On error can answer with (`"status": "${error.status}"` in a
Respond). When nothing answers, the client gets the
[error answer](#the-error-answer) with that status (502 without one),
the type as its `code` and the message as its `message`, at every detail
level: write the message for the client, and never put an internal
reason in it. **Error target**, optional, a template of at most 256
bytes, names what in the request the error is about:

```json
{"plugin": "fail", "settings": {"type": "bad_request", "status": 400, "message": "q is required", "error_target": "q"}}
```

It is the answer's `target` and `${error.target}` in a catch or On
error. Like the message it takes plain variables (`${var.field}`), never
a secret, and when it resolves to nothing there is no target. A Fail step with **On failure: Go on** is recorded as
failed and the steps after it run, like any failed step. A script fails
the same way with [`fail(type, message, status)`](#failing-on-purpose),
when the decision is easier to make in the script; unanswered, a
script's failure is answered as any step's, 502 and a fixed message at
the default detail level.

## The Validate plugin

A **Validate** step checks the body of its side's message, the
request in Before and the response in After, against a JSON
Schema (draft 4, 6 or 7):

```json
{"plugin": "validate", "settings": {"schema": {"type": "object", "required": ["texts"]}}}
```

The body is left as it is. When it does not match, or is not JSON, the
step fails with type `validation`, and its message says where and why
(`$.texts[1]: type must be string`) without quoting the body. The
error's status is 400 for a request body and 502 for a response body
(the upstream's): an [On error](#on-error) that answers with
`"status": "${error.status}"` sends it, and without one the exchange
fails closed with 502, like any failed step.

A Validate step needs the body. When the proxy does not hold it, a
Validate step in a pipeline whose Over the limit is Refuse fails as any
body step does, with `body_too_large` or `body_unavailable`
([When the body cannot be held](#when-the-body-cannot-be-held)); in one
set to Bypass, where the other body steps are skipped, and for a request
without a body, it fails with `validation` and the reason: when
[body transformations](tenant-settings.md) are off for the tenant (the
default), when the body is over the tenant's **Body inspection cap**
(also when it has no declared length and crosses the cap as it arrives,
on HTTP/1.1 and HTTP/2 alike), when the proxy's bound on held bodies or
the disk would not take it (`held-bytes budget`, `spool failed`), when
its coding is one the proxy cannot decode, for a request that has no
body, for a `206` partial response and for an event stream. A
response that has no body by the protocol (to a `HEAD`, a `204`, a
`304`) is not checked. So turn body transformations on for a tenant
whose pipelines validate bodies.

A schema's `pattern` and `patternProperties` are regular expressions run
on the body for every request the step sees. Keep them simple: a pattern
that backtracks heavily on some input costs time on every such request.

### Acting on the result

**On mismatch** says what a mismatch is. **Fail**, the default, is what
is described above. **Continue** makes it a result: the step does not
fail, and the walk goes on, so a [Choice](#choice-and-try) after it can
decide. Under **To**, a [list](#the-request-plugin) like a Request
step's, two outputs can be written:

| Output | What it is |
|--------|------------|
| Valid  | `true` when the body matched, else `false` |
| Errors | a list of `{"path": "$.texts[1]", "message": "type must be string"}`, empty when valid; at most 50, each message at most 500 bytes, and one last entry `… and N more` when there were more |

A body that could not be checked (not JSON, not held) is a mismatch with
one error saying why, its path empty. The errors name where the body
failed and what the schema asked for, never a value from the body.

```json
{"plugin": "validate", "settings": {
  "schema": {"type": "object", "required": ["texts"]},
  "on_invalid": "continue",
  "targets": [
    {"output": "valid", "to": {"in": "vars", "name": "order_valid"}},
    {"output": "errors", "to": {"in": "vars", "name": "order_errors"}}
  ]}}
```

The steps after it see both. A [Choice](#choice-and-try) after it waits
for the body, so a branch on **Variable** `order_valid` equals `false`
can answer 422 with `{"errors": ${var.order_errors}}` while valid
bodies go on; a Respond after it can answer with both, and a later
pipeline or a response step can branch on them too. Under **Fail** the rows are
not written, since the step fails, but their values go with the error,
and [On error](#on-error) runs in the body phase the error happened in,
so it can answer 422 with `{"errors": ${error.outputs.order_errors}}`.

## The Call pipeline plugin

A **Call pipeline** step runs another pipeline of the tenant on the
current exchange:

```json
{"plugin": "call", "settings": {"pipeline_id": "0192f0c4-…"}}
```

It runs the called pipeline's Before, its Implementation's own steps and
its After, in that order, on the side the Call step stands on (from a
catch or On error, the side of the error), on the message as it stands;
what the called pipeline writes to the request or the response is there
for the steps after the call. Its variables are its own: each call
starts with none, and the caller's are as they were when it returns.
What the called pipeline works out comes back as its
[result](#inputs-and-the-result).
A Continue or Upstream in the called pipeline's Implementation is
skipped: a call runs a pipeline's steps, it does not hand the request
on. So a pipeline that matches traffic with a pivot can be called too,
and a [private](#private-pipelines) pipeline is one that only a call
runs.
The called pipeline's host
pattern, conditions, priority, On error and deadline do not apply: it runs on the
caller's budget, and a failure in it is the calling step's (its On
failure, the enclosing try, the caller's On error), with the called
pipeline's failed step as `${error.step.…}`. Its step outcomes are
listed under the calling step.

A called step that reads no body and writes only variables runs in the
first phase the Call step runs in on that side of the exchange, and only
then: from a Call before any body step that is the head, from a Call in
a [choice that waits for the body](#choice-and-try) it is the body
phase. A pipeline of such steps can therefore be called from either
place. A called step that needs the body runs in the body phase, as it
would in the caller; one that only works on the head runs only when the
Call runs in the head.

A pipeline that is disabled or no longer exists fails the call with
`not_found`. Calls may form a cycle (the editor notes it), and nest at
most 8 deep: a deeper call fails with `depth_exceeded`. The step holds
the called pipeline's id, so renaming it does not break the call; a
pipeline another one calls cannot be deleted ("tax is called by
checkout: remove those calls first, or disable it"), and saving a call
to a pipeline the tenant does not have is refused. An export carries the
called pipeline's name next to its id, and an import into another tenant
points the call at the pipeline of that name. A Script can do the same
with [`pipeline.call`](#calling-another-pipeline-from-a-script); a
script that names the pipeline in quotes, `pipeline.call("tax")`,
counts as a caller too, but one that builds the name while it runs does
not, so deleting the pipeline is not refused for it. The MCP tool
`get_pipeline` and the API's `callers` field list a pipeline's callers
before a delete is tried ([Using MCP](mcp.md#building-a-pipeline-from-a-program)).

### Inputs and the result

A Call step can pass **inputs** and gets the called pipeline's
**result** back:

```json
{"plugin": "call", "settings": {
  "pipeline_id": "0192f0c4-…",
  "inputs": [{"name": "item_number", "value": "${path.id}"},
             {"name": "who", "from": {"in": "request_headers", "name": "X-User"}}],
  "targets": [{"output": "body", "to": {"in": "vars", "name": "part"}}]}}
```

Each input has a name and either a `value`, a template, or `from`, a
[source](#sources-targets-and-variables); both are read in the calling
pipeline before the call. The called pipeline reads an input as the
source `{"in": "input", "name": "item_number"}`, as `${input.item_number}`
in a template (`${input.item_number.<path>}` inside a JSON value), as an
`input` condition in a choice or catch, and as `input.item_number` in a
script. An input holds at most what a variable may; a larger value, or
a source that cannot be read, fails the Call step with `input_error`.
An input the Call step did not pass reads as missing. A called
pipeline sees only the inputs its own caller passed, never those of the
pipeline that called its caller. That includes [path
parameters](#path-templates): a called pipeline reads none of its
caller's, so the caller passes one on as an input (`"value":
"${path.id}"`).

In the editor, once a pipeline is chosen, **Edit** beside it opens that
pipeline's editor (unsaved changes here wait in the draft; in the
Workbench, split it beside this one and this pipeline's preview runs its
[unsaved draft](#previewing-against-the-recorded-exchange)), and the Call
step lists the inputs that pipeline reads, one field each, for a template; for a pipeline that
[declares its parameters](#declared-parameters), the parameters it
declares, the required ones first.

The **result** is what the called pipeline's
[Return](#the-return-plugin) step names or, without one, the output of
its last step that produced one: a Request's body, a Script's or
Transform's result. It is the Call step's `body`
[output](#step-outputs), so later steps read it as `${steps.<id>.body}`,
and its To rows (`targets`) write it where they say; with no rows it is
only kept. Among an Implementation's own steps a row to the response
body makes the result the response:

```json
"targets": [{"output": "body", "to": {"in": "response_body"}}]
```

An endpoint can therefore be one Call step, and the After of the
pipelines around it runs on that response. A result that is JSON (a
Script's table, a Request's JSON body) written as the whole response
body gives the response `Content-Type: application/json`, unless it
already names a JSON type; a text result leaves the Content-Type as it
is.

Each call starts with no step outputs: the called pipeline does not see
the caller's, nor those of an earlier call to it, and the caller does not
see the called pipeline's. The save of a called pipeline that declares
nothing warns about an input that no Call step calling it passes.

A Script without a To list (no `targets`) writes its side's whole body,
so it waits for that body, and a request with none (a `GET`) never runs
it. A Script meant to give a called pipeline its result takes an empty
To list (`"targets": []`): it then writes nothing, runs on the head, and
what it returns is still the pipeline's result.

### Declared parameters

A pipeline can say what it takes, the way a function signature does:
its **parameters** (`parameters`), each with a name, required or
optional, a type, a kind, a default for an optional one and a
description. The kind says who fills it: `input` (the default, **From
the caller** in the editor) is passed by a caller,
`inner` (**From the inner pipelines**) is written by the pipelines
inside a wrapper (see [Inner parameters](#inner-parameters)). Both kinds
are read the same way, as `input.<name>`. This section is about input
parameters. A kind is named for who fills it; `call` and `wrapper`, the
names these kinds had before, are refused when a pipeline is saved or
imported.

```json
"parameters": [
  {"name": "name", "required": true, "description": "the name to greet"},
  {"name": "lang", "default": "en", "description": "sv, de or en"},
  {"name": "limit", "type": "number", "default": 10}
]
```

The type is `text` (the default), `number`, `boolean` or `json`. A
value is converted to it before the pipeline runs:

| Type | Takes | Fails on |
|------|-------|----------|
| text | any value; one that is not text becomes its JSON text | nothing |
| number | a number, or a text that reads as one (`"20"`) | anything else |
| boolean | `true`, `false` or their text | anything else |
| json | any value; a text is parsed | a text that does not parse |

A pipeline declares at most 32 parameters, each name once whatever its
kind. A required one has no default
(a default makes it optional), and a default must convert to its type
and hold at most 64 KiB; saving any other is refused. A default or a
converted value holds at most what a variable may, as a passed input
does. A pipeline with no parameters declares
nothing and takes any input, as described above.

When a pipeline declares its parameters:

- **Before any of its steps runs**, each call is checked. An omitted
  optional parameter gets its default, each value is converted, and a
  missing required one, a value that does not convert or a name it does
  not declare fails the Call step with `input_error`, naming the
  parameter and the pipeline. A Try around the Call catches it, as any
  failure of the call. The same holds for
  [`pipeline.call`](#calling-another-pipeline-from-a-script) in a script.
- **Only an omitted input is missing.** An empty text is a value and
  replaces the default. To give a default its turn when the value is
  empty, as with `?lang=`, tick **Leave out when empty** on the Call's
  input (`"omit_empty": true`): an empty value then passes nothing. A
  `from` source that reads nothing is always left out.
- **Its save** refuses a step that reads an input it does not declare,
  so `${input.nmae}` is caught when it is written, and warns about a
  parameter no step reads and about the Call steps of other pipelines
  that omit a required parameter or pass one it does not declare.
- **A caller's save** refuses a Call step that passes a name the
  pipeline does not declare, or one of its inner parameters, and warns
  about one that omits a required parameter. Neither save waits on the other: a pipeline can make a
  parameter required before its callers pass it, and the warnings say
  which calls still fail. A script's `pipeline.call` table is checked
  only when it runs. An import is checked neither way: not against the
  pipeline's callers, nor its own Call steps against the pipelines they
  call, since either may land later in the same import. An imported Call
  that passes a name the pipeline does not declare is kept, and fails
  with `input_error` when it runs; the editor marks the input until it
  is cleared.

In the editor, the **Parameters** panel, below Labels, holds the
declaration, one row per parameter with its **Kind** (the default is
hidden while a row is required); **Declare from the steps** adds every
input the steps read as an optional text parameter, of kind From the
inner pipelines on a wrapper when only After, On error or a catch around
the Continue reads
it, and a line names the inputs the steps read that are not declared
yet. A Call step's input gets its **Leave out when
empty** box once it has a value. The MCP tools take and return
`parameters` as well, and `get_pipeline` lists each caller's Call steps
and what they pass.

## The Return plugin

A **Return** step ends a called pipeline's steps with a result:

```json
{"plugin": "return", "settings": {"from": {"in": "steps", "id": "canonical", "output": "body"}}}
{"plugin": "return", "settings": {"value": "part ${input.item_number}"}}
```

`from` reads a [source](#sources-targets-and-variables), `value` is a
template; a step has one of the two. The value is the result of the
[Call pipeline](#inputs-and-the-result) step that ran the pipeline, and
no step after the Return runs: not the rest of its section, nor the
sections after it.

In a pipeline that no other pipeline calls, a Return only ends the steps
of its side: in Before the Continue or Upstream still runs, and among an
Implementation's own steps the response is what the steps before it
wrote (nothing written fails with `no_response`). Its value is not used
there, and saving such a pipeline warns about it; use
[Respond](#the-respond-plugin) to answer.

## The Request plugin

A **Request** step calls an HTTP or HTTPS service and writes its
response into the exchange:

```json
{"plugin": "request", "settings": {
  "method": "POST",
  "url": "https://api.example.com/v2/translate?lang=${var.lang}",
  "headers": [{"name": "Accept", "value": "application/json"}],
  "source": {"in": "request_body"},
  "targets": [
    {"output": "body", "to": {"in": "vars", "name": "translation"}},
    {"output": "status", "to": {"in": "vars", "name": "translation_status"}},
    {"output": "headers", "key": "content-language",
     "to": {"in": "vars", "name": "translation_language"}}
  ],
  "proxy_user_id": "0192f0c4-…"}}
```

The URL's scheme, host and port are fixed in the step; its path and
query may hold templates (`${var.lang}`, `${path}`, `${path.id}`) and
[tenant variables](#tenant-variables-and-secrets) (`{{VERSION}}`,
`{{secret.API_KEY}}`), and so may header values. A template's value in the path or query is percent-encoded, all
but `/`: a `#`, `?`, `&`, `=` or space in a variable is sent as data and
cannot end the path or add a query parameter. A
[path template](#path-templates) value (`${path.id}`) has its `/`
encoded too. A value with a `.` or
`..` segment (`../admin`) fails the step with `invalid_request`, so it
cannot reach another path of the service. **From** (`source`) is the body sent, chosen like a Transform
step's [From](#from-and-to); a value that is not text, a JSON object in
a variable say, is sent as JSON. Without one the call has no body. A
From that is a whole body the pipeline holds on disk (over the
[spool threshold](#body-size)) is sent from there, so a large body costs
the step no memory; a From with a JSON path reads the body, at most
16 MiB, and fails the step with `invalid_source` above that.
**To** (`targets`) is a list: each row takes one thing the call
returned and says where it goes. **Add target** adds a row; the first
select offers what a Request step returns:

| Output        | What it is | Where it may go |
|---------------|------------|-----------------|
| Response body | the body as it came to a whole body, as JSON (when it is JSON) to a JSON path or a variable | anywhere a Transform To may write, a path inside a variable too; one row at most |
| Status        | the status of the final response, after redirects and retries | a variable or a path inside one, or the response status |
| Headers       | with a **key**, one header by name (any case); without one, all of them as an object of lower-case names | one header: a whole variable or a header of the step's side; all of them: a whole variable |

A header sent twice reads as its values joined with `, `, and a header
the response lacks writes nothing, so the variable stays unset. No two
rows may write the same variable or header, except into different
[paths](#sources-targets-and-variables) of one variable, and at most
one row writes a whole body. The key field suggests the header names the call
returned when the step has run in the preview. A step stored with a
single `target` reads as one **Response body** row, and the editor saves
it as a list. The step's section bounds every row, as for Transform. A
step whose From or To is its side's body runs in the body phase, so it
runs only while the tenant has
[body transformations](#body-transformations) on and the body is within
the cap; otherwise it is skipped, as a Transform step is. A step that
runs in the response body phase cannot write the response status any
more: save refuses a Status row to the response status there; write the
status to a variable instead.

A variable a Headers row writes is treated as that header wherever it
is recorded or shown: the tenant's header
[redaction](recording.md#redaction) and
[masking](recording.md#masking) apply to its value, key by key for all
the headers, as well as the rules for the variable's own name.
A step that only reads the status or the headers still runs the call;
without a Response body row the body is read and dropped.

The response may be up to 16 MiB (a larger one fails the step with
`connection`). A whole-body To takes up to the pipeline's
[body limit](#body-size) instead when that is larger, with no limit for
0; a JSON path or a variable To stays at 16 MiB, since its response is
read into memory. One whose body is over the tenant's
[spool threshold](#body-size) is written to disk as it arrives, like a
held body. A whole-body To takes it from there, so the exchange then
carries the call's body without the proxy reading it into memory; a
JSON path or a variable To reads it whole, and the file is removed.
If the response cannot be written to disk, the step fails with
`unavailable`.

### The call goes through the forward side

The call is made as a **proxy user** of the tenant, and goes through the
forward side as that user's own traffic would: the forward-side
pipelines matched on the service's host and that user run on it, mocks
and spies apply, the tenant's outbound protocols and the SSRF guard
apply, and the call is recorded as an exchange of its own, with
**Auth method** `pipeline`. So the step needs no credential value for
the service: either a forward-side pipeline matched on the service's
host and the proxy user adds it, with a Rewrite step that sets the header
the service reads from a secret variable (`Bearer {{secret.API_KEY}}`),
or the step's own header names the secret. Either way the call's own
exchange records the reference, not the value. The call does not leave
the proxy to reach the forward side, so it takes no client connection of
the tenant.

The proxy user must be one a tenant admin has granted to pipelines with
**Pipelines may act as this user** ([proxy users](members-and-proxy-users.md));
saving a step that names another one, or a user of another tenant or an
inactive one, is refused. A grant removed later fails the step with
`not_found`.

A call's exchange links to the exchange whose pipeline made it, and back:
in the [HTTP](app:/monitor?monitor_tab=http) tab the call shows **Called
by**, and the exchange that made calls shows **N calls**
([recording](recording.md)). The step's execution lists each call with
its exchange, method, URL, status, time and attempt.

### Authorizing the call with an auth profile

**Authorize with the auth profile for this URL** (`"authorize": true`,
absent when off) sends the call with the token of the tenant's
[auth profile](variables-and-auth-profiles.md#auth-profiles) for the
call's URL, in its `Authorization` header: the profile a
[replay](replay.md) to that URL uses, chosen as
[Which profile applies](variables-and-auth-profiles.md#which-profile-applies)
says (`https`, or `http` when the profile allows it, on the profile's
port; the exact host before the longest `*.suffix`). The token is fetched
once and reused until it is about to expire; a profile's `{{VARS}}`
resolve from global variables. A header the step names `Authorization`
keeps its case and only its value is replaced.

The service may revoke a token before it expires, so a `401` gets one
more call with a new token, with the step's retry policy of its own; a
`401` to that call is the step's `http_status` failure, as any status
outside **Success statuses** is. Calls that get a `401` at the same time
share one new token. When
no enabled profile applies to the URL, or its token cannot be fetched,
nothing is sent and the step fails with `auth_failed`, naming the
profile or the URL, never the credentials.

The proxy fetches a profile's token through itself, so with the token
endpoint on the service's host its token request meets that host's
pipelines. A call with **Authorize** made on that token request, for the
same profile, would need the very token being fetched: the step fails
at once with `auth_failed`, saying the exchange is the profile's own
token request, rather than wait until its timeout. The step's **On
failure** decides what the token request gets; by default it fails, and
so does the request that needed the token. Give such a pipeline a
condition that leaves the **Token URL** out, or run the call without
**Authorize**.

Only the call that goes out holds the token. The call's own exchange is
recorded with its credentials redacted, whatever the tenant's redaction
says: the `Authorization` and `Proxy-Authorization` headers read
`[REDACTED]` and credential fields in its bodies (`access_token`,
`client_secret`, `password` and the like) are redacted. The step's
saved output, its execution and its error show the call as the step
built it, without the header. Auth profiles are gated by licensing: the
setting needs the `auth_profiles` feature, and without it the step fails
with `auth_failed` saying so.

To add a profile's token to your clients' own traffic rather than to a
call a pipeline makes, use the
[Authorize plugin](#the-authorize-plugin) instead; it renews the token on a
`401` too ([When the service answers 401](#when-the-service-answers-401)).
When a call the step makes with **Authorize** reaches a pipeline with an
Authorize step for the same service, the proxy renews there, and the
step does not renew a second time.

### Statuses, errors and retries

A status in **Success statuses** (`success_statuses`, default `2xx`;
entries are `2xx`, `201` or `200-204`) writes To. Any other status fails
the step with `http_status`, the status in `${error.status}`. The step
then writes none of its To rows, but what its Status and Headers rows
selected from that response goes with the error, under the variable the
row would have written: `${error.outputs.order_etag}` in a template, an
**Error** condition on **outputs** with that name in a branch or catch.
A row that writes no variable is named after its output (`status`,
`headers.etag`). The call and the response, its headers and body
included, go with the error as `${error.request.…}` and
`${error.response.…}` ([the error's details](#the-errors-details)), so
an On error elsewhere can answer with what the service said. A failed
call keeps its type: `blocked` (an address or protocol the tenant does
not allow), `connection`, `tls`, `timeout`, `unavailable`,
`forward_pipeline_failed` (a forward-side pipeline failed the call),
`not_found` (the grant is gone), `depth_exceeded`, `invalid_request`
(a header value resolved to text with a line break, or a URL value with a
`.` or `..` segment, so a value read from the exchange can neither add
header lines to the call nor move it to another path) and `auth_failed`
(with **Authorize**, no profile or no token). Each reaches the
step's On failure, a catch and On error like any step's error, with
`${error.status}` the status the proxy would have answered (`403` for
`blocked`, `504` for `timeout`, `503` for `unavailable`, `502` for
`connection`, `tls` and `forward_pipeline_failed`). `not_found`,
`depth_exceeded`, `invalid_request` and `auth_failed` have no status: `${error.status}`
is empty for them, so an On error that answers them names its own.

A redirect is a status like any other, unless **Follow redirects** is on:
then at most five redirects to the same scheme, host and port are
followed, each a call of its own. A `303`, and a `301` or `302` after a
`POST`, is followed with a `GET` without a body.

**Retry** re-sends the call: at most **Max attempts** (1 to 5), with
**Delay** (0 to 10,000 ms) between attempts, growing by **Backoff**
(`none`, `linear`, `exponential`), on the outcomes **Retry on** lists
(`5xx`, `4xx`, `connection`, `timeout`, `unavailable`, `tls`). Every
attempt and every delay counts against the step's **Timeout**; the
forward side does not retry the call again. A retry sends the call again
as it was, body and method included, whatever the method: retry a `POST`
only when the service tolerates receiving it twice (a `timeout` may mean
the first one arrived).

**Send traceparent** decides whether the call carries the exchange's
trace ([traces](recording.md#traces)) as a W3C `traceparent` header:
**As the tenant's setting** (the default) follows **Send a traceparent on
pipeline calls** in the tenant's settings, **Always** sends it, **Never**
does not. The call is in the exchange's trace either way; this decides
only whether the service hears of it. When the header is sent, the proxy
writes `traceparent`, and `tracestate` when the client sent one; a value
the step's own headers give them is replaced. With **Never** a
`traceparent` header the step writes goes as written.

### As the response

A Request step with no To row makes its call and writes nothing, in
every section: its body, status and headers are kept as its
[outputs](#step-outputs) for the steps after it. A check whose answer
only a later step reads (a health check, say) therefore needs no row.
Among the Implementation's [own steps](#an-implementation-of-its-own),
To rows make the call's response the response the pipeline makes:

```json
"targets": [
  {"output": "body", "to": {"in": "response_body"}},
  {"output": "status", "to": {"in": "response_status"}},
  {"output": "headers", "key": "content-type", "to": {"in": "response_headers", "name": "Content-Type"}}
]
```

Copy only the headers you mean to: `Server`, `Alt-Svc` and the like
belong to the service, not to your API.

A status outside **Success statuses** is still an `http_status` error, so
the pipeline's [On error](#on-error) and those of the pipelines outside it
see a failed call, not a response; to pass every status through as the
response (a health check, say), set **Success statuses** to `100-599`.

A service may compress its answer although the step asks for none. A
`gzip` or `deflate` body is decoded before anything reads it, and its
`Content-Encoding` dropped; any other coding fails the step with
`unsupported_encoding`, as does a body that does not decode, or one that
decodes to more than the step can hold.

### When the step runs

The step waits on the network, so the proxy stops it when its timeout
runs out instead of waiting for it, and the call is abandoned. While it
waits, an HTTP/2 client's other streams on the same connection wait too.

On the request side, when the tenant matches pipelines on request bodies
([body conditions](#body-conditions)), the proxy first runs the
request's pipelines on its head to decide whether to read the body. A
Request step sends nothing in that first pass: the body is read, and
the step runs once, in the pass that decides. A Request step in Before
therefore always costs reading the body on such a tenant.

A call carries its depth to the forward side: a Request step whose call
comes back to the proxy (a reverse site of the proxy, say) runs that
exchange's pipelines one level deeper, and calls nest at most 8 deep, as
pipeline calls do; the exchange that would go deeper fails with
`depth_exceeded` before any of its steps.

The [preview](#previewing-against-the-recorded-exchange) sends no call
on its own: it shows the step as **would call** the method and URL **as**
the proxy user. To preview the steps after it, [run the
step](#running-a-step-that-reaches-outside): its call is sent once and
its output kept for later previews.

## How pipelines nest

Pipelines are sorted by **Priority**, lowest number first; pipelines with
the same priority run in name order. Every pipeline that matches the
request, as the pipelines before it left it, runs inside the one before
it, like layers:

- Before runs outer to inner: the first matched pipeline's Before, then
  the next one's, and so on, as long as each one's Implementation is a
  Continue;
- a pipeline whose Implementation is an Upstream, or its own steps, ends
  the matched pipelines: the ones after it are not applied;
- behind the innermost Continue is the upstream (or the proxy's 404 on a
  site with no upstream); an Upstream calls the upstream itself, and an
  [implementation of its own](#an-implementation-of-its-own) makes the
  response;
- After then runs inner to outer: the innermost pipeline's After first,
  the outermost's last. An outer pipeline's After steps therefore see
  what the inner ones made of the response.

A step in Before that answers (a Respond) ends the request sides there;
that pipeline's After is skipped, and the After steps of the pipelines
outside it still run on its answer. A step in After that answers
replaces the response, and the outer After steps run on the answer. Every pipeline that matched is
listed on the exchange.

```mermaid
flowchart TB
  R[Request] --> A1[Outer pipeline: Before, then Continue]
  A1 --> B1[Inner pipeline: Before]
  B1 --> U[Inner Implementation: Upstream, Continue to the upstream or the proxy's 404, or its own steps]
  U --> B2[Inner pipeline: After]
  B2 --> A2[Outer pipeline: After]
  A2 --> C[Client]
```

### Inner parameters

A wrapper, a pipeline whose Implementation is a Continue, often builds
one answer from what each endpoint inside it found: a shared health
answer, a timing header, an audit record. Variables can carry such a
value, but nothing then says which endpoint owes which value, and a
typo in a name passes silently. Instead the wrapper declares an
**inner parameter**, a [parameter](#declared-parameters) of kind
`inner` (**From the inner pipelines**), and the endpoint fills it:

```json
"parameters": [
  {"name": "health", "kind": "inner", "required": true, "type": "json",
   "description": "the dependency checks this API made"},
  {"name": "path", "kind": "inner", "default": "/"}
]
```

An inner parameter has a name, required or optional, a type, a default
for an optional one and a description, as an input parameter does. Only
a pipeline whose Implementation is a Continue has inner parameters. The
pipeline inside writes one with a To row to the target **Outer pipeline
parameter**, named for where the value goes:

```json
"targets": [{"output": "body", "to": {"in": "outer", "name": "health"}}]
```

The target was called `wrapper` (**Wrapper parameter**) before; that
name is refused when a pipeline is saved or imported.

The target is write only and takes no path. The wrapper reads the value
once the pipelines inside have answered (in After, On error, or a catch
of a Try around the Continue) as it reads any parameter: the source `{"in": "input", "name":
"health"}`, `${input.health}` in a template, an `input` condition, and
`input.health` in a script. It reads the value converted to its type, or
the default when no pipeline inside wrote it. An inner parameter is not
a variable: `vars.health` is another value.

The save checks both sides against the tenant's other pipelines. It
compares the wrapper's match with each later pipeline's: hosts,
methods, and a literal path against the wrapper's path conditions are
decided. A template with parameters is read with ordinary values in
them (a number, a plain word): when none reaches the wrapper it does not
match (`/parts/{id}` is not inside a `/health$` wrapper, though an id
spelt `health` would be), and otherwise it **may match**. Two regexes, a
header or query condition, or a pipeline with no path condition inside a
wrapper that has one (a catch-all, such as a not-found pipeline) **may
match** too.

- The wrapper's save refuses inner parameters on a pipeline without a
  Continue, reading a name it does not declare (`input.helth`) and
  reading an inner parameter before its Continue, and warns about each
  endpoint that matches it and does not fill a required one. Endpoints
  that may match are not warned about.
- An inner pipeline's save refuses writing an Outer pipeline parameter
  that no wrapper which matches or may match it declares, and writing it
  from an After step that works on the response body, or one after such
  a step: by then the response head has reached the wrapper. It warns
  when a wrapper that matches it has a required inner parameter it does
  not fill, and when two wrappers declare one name as different types.
- A caller's save refuses a Call step that passes an inner parameter.
  A Call skips the called pipeline's Continue, so a called wrapper reads
  each inner parameter's default, or nothing when it has none.

At run time the check happens when the response comes back through the
wrapper's Continue from an endpoint that fills any of its inner
parameters: a required one missing (a Choice skipped the step that
writes it) or a value that does not convert to its type fails the
Continue with `input_error`, naming the parameter and the endpoint,
before the wrapper's After runs. A Try around the Continue catches it;
otherwise the wrapper's On error handles it. An endpoint that fills none
of them, a catch-all answering 404, is not checked: its answer passes
and the wrapper reads its defaults. So is an answer from the upstream
behind a Continue, or from a step before a pivot, and a failure inside.
Writing `""` gives a value; a script returning `nil` writes nothing.

In the editor, a Parameters row's **Kind** offers **From the inner
pipelines** when the Implementation is a Continue. Below the panel a
wrapper lists the endpoints that can run inside it, each marked
**matches** or **may match** with whether it fills each inner parameter,
and every pipeline lists the wrappers around it and their inner
parameters. The **Outer pipeline parameter** place in a To row writes
one. In the preview's
[Inputs from other pipelines](#inputs-from-other-pipelines), **From the
inner pipelines** lists what the pipelines inside wrote as
`outer.<name>`.

The [match tester](#the-match-tester)'s MCP tool says, for a sample
request, which wrapper has which inner parameter and whether the
endpoint the request reaches fills it (`inner_parameters`);
`get_pipeline` lists a wrapper's endpoints and an endpoint's wrappers
with their inner parameters and what each fills.

### Context

Inner parameters carry a value outward, from the pipelines inside to
their wrapper. **Context** carries one inward: a value a wrapper
establishes for the request, such as a request id or the time the
request arrived, that the pipelines inside it and the pipelines they
call read without each passing it on. The pipeline that owns a name
declares it (`context`), one entry per name with a type and a
description:

```json
"context": [
  {"name": "request_id", "type": "text",
   "description": "X-Correlation-ID, else the proxy's request id"}
]
```

The name follows the rule for a parameter's, the type is `text` (the
default), `number`, `boolean` or `json`, and a pipeline declares at most
32 names. There is no `required` and no default: a value the owner did
not write reads as missing. A name is a parameter or context, not both.

The owner writes a value once, with a To row (or a step's target) to
the place **Context**, from a Before step that works on the request
head:

```json
"targets": [{"output": "body", "to": {"in": "context", "name": "request_id"}}]
```

The value is converted to the declared type and holds at most what a
variable may. A write takes no path. A second write of a name already
set fails the step, and the first value stays. The step's outcome in
the execution lists what it wrote, redacted as a variable is.

Every pipeline entered after the owner in the cascade reads the value,
however deep, and so do the pipelines they call and the owner's own
later steps, After included: the source `{"in": "context", "name":
"request_id"}` (with an optional `path` inside a JSON value),
`${context.request_id}` in a template, a `context` condition with the
operators of a variable, and `context.request_id` in a script. A script
reads a copy: changing it changes nothing for the next reader. A
pipeline entered before the owner, one outside it, reads it as missing.
Context is not a variable: `vars.request_id` is another value.

The save checks:

- **The owner's save** refuses writing a name it does not declare,
  writing from anywhere but Before (Implementation, After, On error, or
  a catch around the Continue), writing from a Before step that reads
  the request body (it runs once the pipelines inside have started), and
  two steps writing one name; two branches of one Choice may each write
  it, as only one runs.
- **Against the tenant's other pipelines**, a read of a name no pipeline
  declares is refused, so `${context.reqid}` is caught when it is
  written, and so is declaring a name that a pipeline around this one,
  or inside it, declares too: one pipeline owns a name. A read of a name
  that no pipeline around this one, nor around a pipeline that calls it,
  declares warns: it reads as missing. A wrapper that may match is
  enough to keep the warning away.
- **An import** checks the reads against the declarations of the
  pipelines it brings and those of the tenant, together, and refuses a
  pipeline that reads a name neither declares; the warning is not
  given on an import.

Export and import keep `context`. The MCP tools take and return it as
the other fields of a pipeline.

In the editor, the **Context** panel under **Parameters** declares the
names: a row each with its name, type and description, **Add** and a
row's remove. A line under it names any context a step writes that the
panel does not declare. In a step's From and To pickers, **Context** is
a source everywhere, a name and an optional path inside the value; it is
a To place only while the pipeline declares a name, which the name field
then suggests, and a write takes no path. A Choice branch or a catch has
a **Context** condition with the operators of a variable. In the nesting
lists, a wrapper's row shows the context it declares, with the names
this pipeline reads marked, and on a wrapper each endpoint's row shows
the context names it reads. The step outcomes list what a step wrote as
`context.<name>`, beside its variables. The preview's **Context** group
holds the values the pipelines around this one would have written: it
starts from the names those wrappers declare and the names this
pipeline's steps read (less the ones it declares itself), with the value
an outer pipeline recorded on the previewed exchange when it is shown
unmasked, else empty. Change a value, add or remove a row; an empty
value passes nothing.

### Restoring an earlier version of a pipeline

Every save records a version of the pipeline, and so does clicking the
Enabled/Disabled toggle in the [list](app:/pipelines?pipelines_tab=pipelines).
With the `version_history` feature licensed, the editor shows a
**History** button for an existing pipeline. It opens the **Pipeline
History** as a Workbench tab after the editor (with the Workbench
switched off, as a panel below the editor); the tab's **Edit** goes back
to the editor. The history lists one row per version with its action, the number of fields it
changed since the version before it and its time; expanding a row
shows those fields with their new values. Every version holds the whole
pipeline as that save left it, with its revision (see
[A pipeline as it ran](#a-pipeline-as-it-ran)), so **Restore this
version** puts the pipeline back as it was then and records the restore
as a new version, with a revision of its own. Each of the three sections counts as one field. Tick two rows to **Compare Selected**; **Load more...** fetches
twenty more. Compiled versions are versioned separately — see
[Compilation status](#compilation-status).

## The pipelines list

The [**Pipelines**](app:/pipelines?pipelines_tab=pipelines) tab of the
[Pipelines page](app:/pipelines) lists the tenant's pipelines.
[**New Pipeline**](app:/pipelines/new) opens the editor as a
[Workbench](getting-started.md#the-workbench) tab, **Export**
downloads `pipelines-export.zip` with one YAML file per pipeline and
**Import** leads to the [import page](import-export.md#importing). The
filter panel, which collapses to a bar showing how many filters are
active, narrows the list by **Name/Description** (a substring of either),
**Pattern** (a substring of the host pattern), **Status** and
**Continue**. **Clear** resets those four; label chips have their own
**Clear all**.

**Run all tests** runs every pipeline's tests and stores the run; each
pipeline then shows how its tests fared. See
[Stored runs](#stored-runs).

### Grouping and filtering the list

**Tree** is the default view. It groups pipelines by a key you pick: the
synthetic keys `host` (the host pattern, the default) and `name`, plus
every label key your pipelines carry. The pipelines **Default Organize
By** on the tenant's [**Tree views**](tenant-settings.md#tree-views)
card replaces the `host` default, keeping only keys your pipelines
carry. **+ Add level** nests another key
below; pipelines without the key gather under **(no key)**. With more
than one key, drag a pill to change the nesting order. **Collapse
all** folds the tree, and Alt-clicking a chevron folds or opens a whole
branch. Each group has **Enable all**, **Disable all** and **Delete all**
buttons; the delete asks for confirmation, and a toast reports the
outcome. A leaf shows the priority as `P100`, a green or grey status dot,
the name, the host pattern, a **Continue** badge when set, and inline
buttons: pause or play to toggle it, a beaker to open the
[match tester](#the-match-tester), a pencil to edit and a bin to
delete. The tree always shows every matching pipeline.

Clicking a label in a pipeline's expanded details, in either view, adds a
`key: value` chip under **Labels:** that narrows the list to pipelines
carrying it; each further label narrows it more. × on a chip removes that
one and **Clear all** removes them all.

**Table** shows twenty pipelines per page with **Name / Description**,
**Pattern**, **Priority**, **Status** — **Enabled** or **Disabled**,
click to toggle — and **Pivot** (**Continue**, **Upstream** or **No
pivot**; the filter panel filters by it too). Under
the name, one badge per step names the step id and the plugin in step
order, such as **rewrite-1 · Rewrite**; hovering it shows the plugin's
one-line description of the step's settings, such as "1 request
transformation" or "retry_policy safe, timeout_ms 30000", and the step's
description when it has one. A
step that is not applied is grey and says why: **(disabled)**,
**(not licensed)** or **(not installed)**; the expanded row's step box
of a disabled step is greyed and its label ends in **(disabled)**. Every column header sorts; the default order is
priority ascending.

While **Allow body transformations** is off for the tenant, a pipeline
with a step that works on a body carries a badge beside its name, in
the table and in the tree: **Body steps fail** when its
[**Over the limit**](#body-size) is **Refuse** (its body steps fail with
`body_unavailable`), **Body steps skipped** when it is **Bypass** (the
body goes on unchanged). Pointing at the badge says why. A pipeline
with head steps only has none.

Expanding a row shows the pipeline's **ID** with a copy button, its
description, a **Settings:** line with priority, its pivot (Continue,
Upstream or Own steps) and Enabled or Disabled, its [connected exchange and last
match](#connected-exchange-and-last-match), its labels, **Match Conditions** (the host pattern
first, then one line per condition, `NOT` in front of a negated one), one
box per node, in walk order, headed with its section (Before,
Implementation, After, On error), its step id and its
plugin (**Before · rewrite-1 · Rewrite**; a container **choice-1:
choice**), with the step's description under the heading — a Rewrite or
Transform step lists its transformations, a Configuration step its
overrides, a step with **On failure: Go on** or a timeout says so, a
choice lists its branches and a try its catches — and its created and
updated times in UTC. A header or parameter whose
name looks like a credential — it contains `auth`, `token`, `secret`,
`passw`, `api-key`/`api_key` or `cookie` — is shown as `•••` here. The
expanded row also has the **Actions** menu: **Enable**/**Disable**,
**Match tester**, **Pipeline** (its [flow](#the-flow-view), where it is
edited), **Delete**.

### Enabling, disabling and deleting pipelines

One pipeline: the pause or play button on a tree leaf, a click on the
**Status** badge in the table, or **Enable**/**Disable** and **Delete**
in the expanded row's **Actions** menu. Many pipelines: **Enable all**,
**Disable all** and **Delete all** on a tree group, the last after a
confirmation. Creating, changing and deleting pipelines needs the
`tenant_admin` role, in the application, over the JSON:API and through
the MCP tools. Other members read: they see the list and the
executions, **Match tester** and **Export** work, the row's action is
**View** and opens the pipeline with every field disabled, and **New
Pipeline**, **Import** and the enable, disable and delete controls are
not shown. Deleting a pipeline deletes its rows on the
[Executions](app:/pipelines?pipelines_tab=executions) tab with it. A
pipeline another pipeline [calls](#the-call-pipeline-plugin) is not
deleted: the refusal names the callers; disable it instead, or remove
the calls first.

The view, grouping, expanded rows, filters, label chips, sort order and
table page are kept in the URL, so a bookmarked or shared link opens the
list the same way, and closing the editor returns to it; a page past the
end opens the last one. A disabled
pipeline is skipped by the interpreted engine at once; a compiled
version keeps it until recompiled.

## The match tester

**Match tester** checks whether a pipeline matches a request, without
sending anything. It opens a modal with a request to run through the engine:
**Protocol** (HTTP or HTTPS), **Method** (GET, POST, PUT, PATCH or
DELETE), **Host** (pre-filled with the host pattern), **Path** (the
pipeline's first path condition, or `/test`), **Query Parameters** and
**Headers**, one `Name: value` per line, pre-filled with the Host header.
The client address is always `127.0.0.1`. **Check match** uses every enabled
pipeline of the tenant in the tenant's current mode, so an active
compiled version answers for its compiled pipelines, not for an edit you
have not recompiled. Nothing is sent upstream, and nothing is sent by a
step either: the pipelines run as in the
[preview](#previewing-against-the-recorded-exchange), so a
[Request](#the-request-plugin) step, in a called pipeline too, says
what it would call instead of calling, and the steps after it run
without its response.

The result starts with **✓ Pipeline matched and applied** when the
engine applied the pipeline under test — its host pattern and conditions
held — whether or not it changed anything, or **⚠ Pipeline did not
match**. Below are the **Original Request** and the **Transformed
Request** after every matching pipeline, **Request Changes** (the URL
change and the headers added, changed or removed, or "The request was
not changed"), and **Matching Pipelines**: every pipeline that matched,
in evaluation order, the one under test marked **(this pipeline)**, each
with its steps' outcomes as on the [Executions](#executions) tab.
**Allowed Methods** lists what `${allowed_methods}` reads for the request
([Answering 405](#answering-405-when-the-path-takes-another-method)), or
says there are none. The MCP
tool `match_test_pipelines` and the API route `POST
/tenants/:tenant_id/pipelines/match-test` run the same check.

## The pipeline editor

[**New Pipeline**](app:/pipelines/new) opens the editor at
`/pipelines/new`, and `/pipelines/<id>/edit` a pipeline's; the editor is
also the flow's **Parallel** layout (see [the flow
view](#the-flow-view)), where a pipeline's **Pipeline** links lead. On the left: **Linked
Exchange** (see [below](#connecting-an-exchange)), **Name**
(unique within the tenant, up to 255 characters), **Description
(Optional)** (up to 1000), then one row of three numbers, each with
its help text behind the ⓘ beside its label: **Priority** from 1 to
1000 (default 100; lower runs first), **Deadline
(ms)** (1 to 600000, default 10000;
[timeouts and the deadline](#timeouts-and-the-deadline)), **Body limit
(bytes)** (empty for the tenant's cap, 0 for no limit), then **Over the
limit** ([body size](#body-size); **Bypass** only up to 16,777,216),
**Labels**
(key, value, **Add**; a blank key is ignored, the bin removes a label;
while a new pipeline has no `path` label and its match conditions hold a
path condition with **equals**, **template** or **starts with**, a
**Suggested:** chip offers `path:` and that path as written, an exact one
before a prefix, and a click adds it; nothing is added unless you click,
and a saved pipeline, an import or the API never gets one)
and **Match Conditions**: first the **Host Pattern** (**Any host** or a
pattern of up to 255 characters, [above](#conditions)), then the
conditions, added from **Add condition...**. The **Enabled**
switch sits in the heading beside the title, in view however far the
editor scrolls, and saves with the rest of the form. Off, it reads
**Disabled · matches no traffic** and the heading's bottom edge turns
amber. On the right:
the four [sections](#the-sections) top to bottom, **Before**,
**Implementation**, **After** and **On error**
([steps](#steps)).

Where the columns sit side by side (**Details**, the fields above;
**Pipeline**, the steps; and **Preview**, the
[preview](#previewing-against-the-recorded-exchange)), the double chevron
in a column's header collapses it to a narrow strip with its name, giving
the others its room; clicking the strip opens it again. The last open
column cannot be collapsed. A collapsed column's fields are still saved,
and your browser remembers which columns you collapsed. Where columns
stack (**Details** above **Pipeline** on a narrow screen and beside an
open **Preview** on a medium one, **Preview** under the form below a
wide screen), the control is named, **Hide Details**, **Hide
Pipeline** or **Hide Preview**, and collapses its column to a bar
across the page with its name; clicking the bar opens it again.
**Hide Preview** is named beside the form on a medium screen too. The editor's heading,
each column's header row (with **Preview against:**) and each section's
header (with its **Add step...** picker) stay in view while the content
under them scrolls.

### Starting from a recorded exchange

**Create Pipeline** in an exchange's **Actions** menu, on the
[HTTP](app:/monitor?monitor_tab=http) tab and in [Search](app:/search),
opens the editor on a pipeline that matches requests like that one: the
request's host as the **Host Pattern** (an exact match, with the port
when it is not the scheme's default), a method and a
path condition (the query string is left out), the method and URL as
the **Name**, and no steps beyond the Implementation's default for the
door the exchange came in by: add the ones it should run; nothing is created
until you save, and **Close** goes back to where you came from. These
come from the request as the client sent it: when a pipeline changed the
host, path or method on the way out, the pipeline is seeded from the
request before that change, which is what pipelines match on. A
pipeline works on the request, so an exchange without a response is as
good a starting point as a finished one. The item is offered to members
with the `tenant_admin` role only.

The JSON:API (`POST /api/tenants/<tenant>/pipelines/from-exchange`) and
the MCP tool `create_pipeline_from_exchange` build the same pipeline from
an exchange id and create it at once; `name`, `enabled` and `priority`
replace the suggested ones when given.

A pipeline made this way is connected to its exchange (`source_exchange_id`).
The connection is not exported, and retention may delete the exchange while
the pipeline stays; the pipeline keeps a [copy of
it](#the-copy-of-the-connected-exchange) for that case.

### Connecting an exchange

The **Connected Exchange** box at the top of the editor's left column shows
the exchange the pipeline is connected to, with a button that copies its id
and **Show**, which opens the exchange as a
[Workbench](getting-started.md#the-workbench) tab, or **No exchange
connected**. It works as the box in the
[test editor](tests.md#the-test-editor) does:

- Paste an exchange id into **Paste Exchange ID** and press **Update**, or
  Enter, to connect it (Enter in that box does not save the pipeline). The id
  must name an exchange recorded in this tenant that you can read;
  otherwise a notification says so and the connection stays as it was.
- **Connect last match** connects the exchange the pipeline [last
  matched](#connected-exchange-and-last-match) in the last day, the same
  one the preview offers. It is greyed out, with **No match in the last
  hour** as its tooltip, when there is none, and a new pipeline does not
  have it.
- **Clear** removes the connection, after a confirmation.
- **Opened from exchange `<id>` · Link it**, under the box, when you
  opened the pipeline through **Pipeline** or **View pipeline** on an
  execution or an exchange, or through a Call step or the nesting panel of
  another pipeline's editor (which pass on the exchange that editor
  previews, so the called pipeline previews the same request), and that
  exchange is not the connected one: **Connect it** connects it,
  as **Update** does with its id. The line goes once it is the linked
  exchange.

Each takes effect in the editor at once (the
[preview](#previewing-against-the-recorded-exchange) and the step
editors' suggestions follow) and is written when you save; **Close**
leaves the stored connection as it was.

#### The copy of the connected exchange

Whenever a pipeline is saved with a new connected exchange, from the editor,
the JSON:API or the MCP tools, it keeps a copy of that exchange: its
request and response heads, the request as the client sent it when a
pipeline changed it, the bodies stored as text, each up to 64 KB, every
execution recorded on it (each pipeline's, with its steps' variables) and
the outputs of the calls its steps made.
Clearing the connection removes the copy. Once retention has removed the
exchange, or its executions, the preview, the step editors' suggestions
and a new Transform step's starting side use the copy, so the diagram still
shows what each step did and a preview still starts from the recorded
variables and calls. A body over 64 KB, or one
stored as binary or in a file, is not in the copy in full, so the
preview reports it as skipped rather than run on part of it. The copy
holds values as they were recorded and is masked for you as the exchange
is. Pipelines connected before copies existed got one when the update was
installed if their exchange was still stored.

### Connected exchange and last match

A saved pipeline's expanded row in the
[list](app:/pipelines?pipelines_tab=pipelines) and the editor, under its
heading, show two lines linking it to recorded traffic:

- **Connected exchange · View exchange** for a pipeline connected to an
  exchange; **View exchange** opens it on the
  [Search](app:/search) page. Once retention has removed it, the line
  reads **Connected exchange no longer stored · preview uses the copy from
  <time>**, the time the pipeline [copied
  it](#the-copy-of-the-connected-exchange), in your timezone (only **Connected
  exchange no longer stored** for a pipeline that has no copy). A pipeline
  without a connected exchange has no such line.
- **Last matched 12 min ago · View exchange**: the newest recorded
  execution of this pipeline in the last day, with the exchange it ran
  on. Hovering the time shows it in full in your timezone. When that
  exchange is no longer stored the line ends in **exchange no longer
  stored**; with no execution in the last day it reads **No match in the
  last day**. It is based on the recorded
  [executions](app:/pipelines?pipelines_tab=executions), so traffic the
  tenant does not record is not counted.

Both are read when the row is expanded or the editor opens, not for
every row of the list. In the editor, **Last matched** is the same match
the preview's **Last match** and **Connect last match** use, kept while
you edit. The refresh button after the line (also there when it reads
**No match in the last day**) looks it up again: the line, **Last
match** in **Preview against:** and **Connect last match** move to the
newer match, and a preview on **Last match** runs again against it; a
preview on another exchange stays where it is. A new pipeline has no
such button.

### Previewing against the recorded exchange

A pipeline with a connected exchange or a match in the last day shows
**Preview against the recorded exchange** in the editor's **Preview**
column, beside the form (below it on a narrow screen), with **View Exchange** (the exchange as a
[Workbench](getting-started.md#the-workbench) tab) and **Refresh**.
The MCP tool `preview_pipeline` and the API route `POST
/tenants/:tenant_id/pipelines/preview` run the same preview against any
exchange you name, or the connected one (its copy once it is gone); they
take `inputs`, the [parameters](#declared-parameters) a caller passes a
pipeline another calls, and `outer_values`, what the pipelines inside
a wrapper write to its [inner parameters](#inner-parameters). For a
saved pipeline nested among others they also run the pipelines outside
it on that exchange, as the editor does: their
[On error](#on-the-way-out) takes an error this pipeline's own leaves
unanswered, and their response side runs [on the way
out](#on-the-way-out). They also start from what those pipelines set on
the exchange, as the editor's [inputs](#inputs-from-other-pipelines)
do: the variables, the values written to inner parameters and the
context. A value you pass in `outer_values` or `context_values`
replaces the recorded one of the same name.
Above it, **Preview against:** names the exchange it runs on and offers
the ones there are. Only the active one shows its time; the others have it
as a tooltip:

- **Linked exchange · <time>**: the exchange you opened the pipeline from
  through **Pipeline** or **View pipeline** on an execution or an exchange, with the time
  it was recorded in your timezone. It is for the preview only: choosing
  it never changes the link (**Connect it** in the
  [Connected Exchange box](#connecting-an-exchange) does). It is not offered
  when it is the connected exchange, which is then already there. When it is
  not recorded in this tenant or you cannot read it, it is not offered
  and the **Preview** column says, in a line, that the exchange you
  opened the editor from is not available.
- **Connected exchange · <time>**: the [connected
  exchange](#connecting-an-exchange), with the time it was recorded in your
  timezone. Once the exchange is no longer stored the preview runs
  against the pipeline's [copy of it](#the-copy-of-the-connected-exchange)
  and this reads **Connected exchange · copy from <time>**, the time the copy
  was taken; the panel says so in place of **View Exchange**. It is
  listed for a saved pipeline with no connected exchange too, greyed out and
  not clickable, as **Connected exchange · none**; its tooltip says to link
  one in the [Connected Exchange box](#connecting-an-exchange). A
  `preview=source` in the address then starts where it would without a
  choice.
- **Last match · 12 min ago**: the exchange of the pipeline's newest
  recorded execution in the last day; hovering shows the time in full.

It starts on the exchange you opened the editor from when there is
one, else on the connected exchange, else on the last match. With none of
them, the **Preview** column says so: connect an exchange in
**Details**, or send a request the pipeline matches, and a match from
the last day is used automatically (a new pipeline asks you to link an
exchange). Your choice is kept in
the page address (`preview=opened`, `preview=source` or `preview=last`),
with the exchange you opened the editor from as `exchange=<id>`, so a
reload keeps both; closing the editor drops them. The last match is
looked up once, when the editor opens, and kept while you edit, so the
preview does not move to a newer match under you; **Refresh** with
**Last match** selected looks it up again, and so does the refresh button
in the editor's header ([Connected exchange and last
match](#connected-exchange-and-last-match)). A new pipeline
previews against the exchange it was made from, if any.

The preview runs when the editor opens and again after every change to
the form, the conditions or the steps, on the pipeline as it stands in
the editor, saved or not. It uses the same code live traffic uses and
sends, records and saves nothing, unless you [run a
step](#running-a-step-that-reaches-outside). It runs the phases in the order
traffic does (the request head, the request body, the response head, the
response body) and carries the exchange's
[variables](#sources-targets-and-variables) from one to the next, so a
variable set on the request shows its effect on the response and a
header a body step writes shows in the head after it. The exchange is
read once; **Refresh** reads it again. The exchange it runs on also gives the step editors
their suggestions (JSON paths, header and query parameter names) and a
new Rewrite or Transform step its starting side.

A [Call](#the-call-pipeline-plugin) runs the called pipeline as saved,
except while that pipeline is open beside this one in the
[Workbench](getting-started.md#the-workbench) with unsaved changes: the
preview then runs its draft, and says so in a line under the panel's
heading, **Calls the unsaved draft of «tax»**. A change in the called
pipeline's editor runs this preview again about a second after you stop
typing, in every caller open in the Workbench. Calls nest: when
checkout calls cart and cart calls tax, and cart and tax are both open,
checkout's preview runs both drafts; with only tax open, the saved cart
calls tax's draft. Once the called pipeline's tab closes, or another tab
takes its place in its pane, the preview runs the saved version again.
Only the editors open in the same browser tab's Workbench count; on the
Pipelines page, in someone else's browser and on traffic the saved
pipeline runs. The draft is used for the preview only and stays a draft.

The same goes for the pipelines [around this one](#on-the-way-out): a
wrapper open beside it with unsaved changes runs as its draft on the way
out and in its On error, and the preview says **Runs the unsaved draft of
«request context» around this one**. Which pipelines wrap this one is
still what the recorded exchange says, so a draft that changes a
wrapper's host or conditions does not add it or take it away here. A
wrapper's own preview does not run the pipelines inside it (it starts
from what they [recorded](#inputs-from-other-pipelines)), so their
drafts do not change it.

Against a body over 256 KB the preview runs in the background, so the
editor stays responsive while you type: **Updating…** shows beside
**Refresh** and the last result is dimmed until the new one is ready,
and only your latest change is previewed. A step added with **Add
step…** shows **Adding step…** while it is added. For a JSON body that
large, **Response body**'s diff compares the start of each body (its
first 4999 lines, pretty-printed) and says so, and **Show full bodies**
shows the start of each.

When the response the preview runs on is over 64 KB (a recording that
kept only part of the body does not count: the preview runs no body
step on it until **Call upstream now** gets it whole), a checkbox at the top of the
preview's **Response body**, **The response is over 64 KB: preview it
on a sample**,
keeps editing fast: while it is on (it is, until you turn it off), a
JSON response body is previewed with every array cut to its first 10
items, at every depth. When that still leaves more than 512 KB (a body
of a few large items, or one with no long array), the sample is cut
further to its first 512 KB: it keeps its start in order and drops the
rest, and stays valid JSON, so a step that decodes it still can. A
response that is not JSON is never sampled: cut short, XML or CSV would
reach the steps malformed. Both numbers, **Items
kept of each array** and **then cut to at most (KB)**, can be changed
there; the settings last until you close the editor. A response of
64 KB or less is always previewed whole, and the checkbox is not shown
for it. A sampled body says so in an amber box in **Response body**,
with what was kept, and its section's summary reads **on a sample**
while it is closed: counts, totals and anything past the cut differ
from what live traffic does, which always runs on the whole body.
**Run on the full body** in that box previews once on all of it (**Ran
on the full body** shows above); your next change previews on the
sample again. The bodies shown are the sample, whole (up to 64 KB),
marked **(sample)**, and a body no step runs on is shown as its sample
too. The step editors follow it: **Generate from step input** builds
from the sample, and the JSON field suggestions list the sample's
fields. Only the response is sampled: the request body is what **Call
upstream now** sends. A body over the tenant's cap or the pipeline's
**Body limit** is judged on its
whole size, as on traffic, and is not sampled into the steps.

The preview starts from the request as the client sent it. The monitor
records a request's method and headers as they were forwarded, after the
pipelines, and its URL and `Host` as the client sent them, with where a
Rewrite step sent it in **Forwarded To** and **Forwarded Host**
([exchange detail](recording.md#exchange-detail)); when a
pipeline changed the request, the exchange also keeps the original, and the
preview runs on that, so a pipeline that already applied to the exchange
is not previewed on top of its own effect. This matters most for the
last match: the pipeline you are editing already changed that exchange,
and the preview shows its effect once, not twice. An exchange recorded before
this was kept starts from the request as forwarded.

**Match**, **Request**, **Directives**, **Request steps** and
**Response** each open and close from their title, and so does each
body, inside its side's section; your browser remembers which you
closed. A closed section sums up in its title what happened inside: what
the steps changed (`URL changed · 2 headers changed · body changed`) and
how many steps ended in each outcome (`2 applied`, `1 failed`), in the
outcome colours. The headers are listed as on an exchange,
one line per value, in a box that scrolls; the copy button beside them
copies the headers after the steps, as shown.

- **Match**: whether the pipeline matches, and the host pattern and each
  condition with a tick or a cross, so a pipeline that does not match
  shows which condition fails. Body conditions see the recorded request
  body.
- **Request**: the method, URL and headers before and after the steps,
  each header that is not unchanged marked added, removed, changed or set
  with a coloured edge, its value before struck through. The steps run even when
  the pipeline does not match, so their effect shows while you write it.
- **Directives**: what Configuration steps would set, such as a timeout.
- **Request steps**: each step's outcome, its time and its reductions, as
  on an [execution](#step-outcomes).
- **Response**: the recorded status and headers before and after the
  response steps, or that the exchange has no response. When a step
  answered the request (a Respond, an Implementation of own steps, or On error),
  the response is that answer, its status, headers and body, as on
  traffic; the upstream's recorded response plays no part.
  When a step failed and nothing answered, it is the 502 the exchange
  would fail with, and no response step runs. When a response step
  answers (a Respond in After, or in **On error** answering a
  failure there), or a response step fails and nothing answers, the
  status and headers after the steps are the answer's, or the 502's, in
  place of the upstream's, and no later response step runs: the answer
  replaces the upstream's response, as on traffic. The banner above the
  sections says which step answered and with what.
- **Request body** and **Response body**, inside **Request** and
  **Response**: for a side a body step works on, a line diff of the
  body (the recorded one, or the answer's) before and after the steps, as the
  [staleness review](staleness.md#body-drift) shows one: JSON pretty-printed first,
  removed lines in red, added lines in blue, three lines of context around
  each change, and a size and hash summary for a binary body. **Unchanged**
  when the steps left it as it was; **Show full bodies** opens both in
  full, and **Show raw diff** compares a JSON or XML body as it was sent,
  without pretty-printing. These follow the tenant's [**Allow body
  transformations**](#body-transformations) and its cap as live traffic
  does, and the pipeline's [**Body limit**](#body-size) as it stands in
  the editor. A body that live traffic would not hold
  ([When the body cannot be held](#when-the-body-cannot-be-held): body
  transformations off, over the cap or the limit, a `206`, an event
  stream, a coding the proxy cannot decode) reads **Not held** with the
  reason: with **Over the limit** set to **Refuse**, the body step fails
  with `body_too_large` or `body_unavailable` and the preview shows the
  413 or 502 the client would get, or the answer of an On error that
  catches it; with **Bypass** the body steps are skipped. A body the
  recording does not have in full (stored compressed, not stored, cut)
  says so instead and fails nothing, since live traffic would have it.
  The preview holds the recorded body in memory, so with a limit of 0 it
  runs the body steps on a body up to 16 MiB and shows a larger one as
  not previewed, never as refused. The body of an answer (a Respond, On error, the 502 of
  a failure), given on the request or on the response, shows in
  **Response body**, marked **answer**, even when no response step works on
  it: in full and open, as there is no body before it to compare with,
  or it replaces the upstream's whole; the outcomes of the body steps
  that ran before a response-side answer are listed under it. A body no
  body step works on goes through unchanged and is marked **no body
  step**: **Show body** opens it, the recorded one or that of a call made
  from the editor, and a body that cannot be shown whole (recorded only in
  part, stored compressed) says why.

  Under a body the recording kept only in part, a note says how to get
  all of it. For the response, **Call upstream now** gets the whole
  answer for the preview straight away. For the next recording, add the
  host to the tenant's
  [**Large Payload File Storage**](app:/tenants/{tenant}?tenants_tab=settings)
  domains, or, where [the Configuration plugin](#the-configuration-plugin)
  is available, add a Configuration step in Before with **Large
  bodies** set to **Record in full to a file**, so only this pipeline's
  exchanges are recorded whole. Then send the request again.

Values are redacted and masked by the tenant's settings, before and
after, in the URL's query, the headers, the bodies and the steps'
summaries: a header or query parameter a step writes under a masked name
is masked too, and a masked value a step replaced still shows as changed.
Members who may see unmasked values (tenant admins, and members granted
it) see the values in clear; redacted values stay redacted for everyone.
Members who may only read a pipeline can preview it too, and switch between the linked
exchange and the last match. When retention has removed the exchange and
the pipeline has no copy of it (the last match, or a link changed in the
editor and not saved yet), the panel says it is no longer stored.

#### Running a step that reaches outside

A step whose plugin reaches outside the proxy, a
[Request](#the-request-plugin) step today, is marked with a small globe
beside its plugin's name on its card and in the preview, and with ↗ in
the list you add steps from. The preview never runs such a step on its
own. When the exchange you preview against went through the pipeline on
live traffic and the step made its call then, the preview uses the
response that call got, read from the recording: nothing is sent and
nothing is kept. The same holds for the steps of a pipeline a
[Call](#the-call-pipeline-plugin) step runs, so a called pipeline answers
in the preview as it did on that exchange. Otherwise a step after it
that reads what it wrote (`${var.response}`, a Transform, a Validate, a
Respond) sees nothing.

Such a step's card has a strip under its header, shown while the card
is folded too. **Run** there runs that one step for real, with the
inputs the preview has at that point: the request as the earlier steps
left it, and the outputs of earlier steps you ran. The call goes out
as on live traffic: as the step's proxy user, through the forward side
and its pipelines, with the step's retries and redirects, and it is
recorded as an exchange of its own, with the previewed exchange as its
parent. Every other step still runs dry.

What the step wrote is then kept on the pipeline, and every later
preview writes it in place of the step's dry run, so the steps after it
can be previewed. Its [outputs](#step-outputs) come back too, from the
response the call got: a Script after a Request with no To row reads
`steps["id"].body` in the preview as on live traffic. A response body
that was cut at 64 KB or is not text gives no `body` output, and the
step's row says so. It is kept as the [recording](recording.md) would store
it: a variable, header or query parameter whose name the tenant redacts
is kept as the redaction marker, and so is a part of a body the tenant's
body patterns match, so a later preview sees the marker there. Kept
outputs are stored with the pipeline in the database, and backups of it
hold them too. A badge on the card and on the step's row in the
preview says what the preview uses for the step:

- **Dry run · writes nothing**: no output is kept; the step only says
  what it would call.
- **Using output of a run**: the output of the last **Run**.
- **Using recorded call**: the output of the call the step made on live
  traffic (**Use the recorded call**, below), or, with nothing kept, of
  the call it made on the exchange you preview against.
- **… · stale**, in amber: the output was made by another call than the
  step makes now (below). It is still used.
- **Output too large to keep**: the step wrote a value over 64 KB, which
  is not kept; the steps after it see nothing from it, as without a run.

A row that uses a kept output has a coloured edge in the preview, blue,
or amber when stale, so the steps that run on a real response stand out.
Under the badge: the call's status, when the output was made (**ran**
or **from live traffic**), **View exchange**, and on the preview's row
**The call as saved**, a copy of the request as the step built it and of
the response as it came, headers and bodies (cut at 64 KB), redacted and
masked as the exchange is. The request is the step's own: headers a
forward-side pipeline adds show in the response only when the service
echoes them. **Forget**, on the card, drops the output.

The output belongs to the call that made it: the method, the URL, the
headers, the body and the proxy user, as the step resolves them. When
you change the step, or an earlier step changes what it sends, the
output is stale, and the card and the row say what changed: "The step
now calls GET …?v=2; this output came from GET …", or that its headers,
body or proxy user changed. Once an output exists the button reads
**Run again**.

**Use the recorded call** appears on the card when the previewed
exchange went through the pipeline on live traffic and the step made its
call then: it keeps that call's response as the step's output, without
sending anything. A called pipeline the exchange reached through another
pipeline's Call step counts too: opened with **Pipeline** on that Call step,
its preview takes the calls its steps made inside the call, as the
caller's preview does.

**Run**, **Use the recorded call** and **Forget** need the right to edit
the pipeline, and a saved pipeline to keep the output on; the step
itself may be edited and not saved yet. Members who may only read the
pipeline see the badge, the outputs and previews with them, and no
buttons. The outputs are not part of the pipeline's definition: they
are not in its versions and not in an export.

#### The upstream call

The **Implementation** section says where the response comes from. It is
a list like Before and After, with its own **Add step...** picker. While
it is empty, the picker offers, first, under **Where the response comes
from**:

- **Continue**: the inner pipelines, then the upstream (or the proxy's
  404 on a site with no upstream), with the request as Before leaves it,
  its method and URL taken from the last preview;
- **Upstream**: the site's upstream, now; left out when the host reaches
  only a site with no upstream;

and then the other plugins and the containers, for a pipeline that makes
the response itself
([an implementation of its own](#an-implementation-of-its-own)). Once
the section holds its own steps, the picker no longer offers Continue or
Upstream, and the preview shows the answer the steps make. Once it holds
Continue or Upstream, the section has no picker: the step stands alone.
To change one for the other, or for own steps, delete its card and add
again. An empty Implementation shows a warning that nothing makes the
response yet; own steps of which none can make a response show a warning
too, since the proxy then fails such a request with `no_response`.

To catch the failures of Continue or Upstream, add a **Try** to the
empty Implementation first: while the try's steps are empty, its picker
offers Continue and Upstream, and the step then stands alone in it. The
try's catches take steps as any catch does.

A **Continue** card holds **Inner pipelines, then the upstream**, with
"After runs on what comes back". The editor cannot run that chain on its
own: the card shows the response the connected exchange came back with,
which After runs on in the preview, and nothing to call. The request as Before leaves it
always differs from the one the chain finally sent, so this response is
never marked stale.

An **Upstream** card holds the upstream call, with **Call upstream now**
and **Use the recording again**; the call shows alone, since the card's
title already says Upstream. The preview shows the same node between the
request and the response. One sentence on it says what the response side
of the preview runs on:

- **The response side runs on the recorded response**: the response the exchange
  got, with its status, when it was recorded and **View exchange**. When
  the upstream did not send it, the line says who did instead of "from
  the upstream": the proxy (the pipeline error answer to a failure, a
  mock, a refusal), a pipeline's answer, a pipeline's answer in place of
  the upstream's, or the response cache. When
  the recording kept only the first part of its body, an amber box under
  it says how much of how much, and that the preview runs no body step
  on it. The box has its own **Call upstream now** button, which gets
  the whole answer, and it says
  how to have it recorded whole next time, as the note under a cut body
  does (above).
- **The response side runs on the response from your call**: a response you got with
  **Call upstream now** (below), with its status and when you called.
- **No upstream call: a step answered locally**: a Respond step, or On
  error, answered the request; live traffic would not call the upstream
  either.
- **This site has no upstream: live traffic gets the proxy's 404 Not
  Found, and On send does not run**: the exchange came through a
  [reverse site with no upstream](reverse-proxy.md#a-site-with-no-upstream)
  and no step answered it or moved it to another host. The node's call
  reads **no upstream**, it cannot be called, and the response shown is
  that `404`.
- **…, but the request has changed**, in an amber box: the request the
  pipeline sends now differs from the one that got the response, in its
  method, URL, headers or body, and the box says which. For the recorded
  response this means the request side was edited since the exchange
  went through, so the response side previews against an answer the upstream gave
  another request. Headers the proxy owns on the way out (`Host`,
  `Content-Length`, `Connection` and the other hop-by-hop ones) are not
  compared, nor is the scheme's default port in the URL.

**Call upstream now** sends the request as the request side leaves it to the
upstream once, and the response side of every later preview runs on the
answer: its status, headers and body. The body is kept whole up to
16 MiB, the most the preview holds; over 64 KB it is kept in a file in
the body storage directory, beside the tenant's mock bodies, rather than
with the pipeline, and removed when you call again with a smaller
answer, use the recording again or delete the pipeline. A body over
16 MiB is kept cut at 64 KB and reported as not previewed. A compressed
answer (`gzip`, `deflate`, `br` or `zstd`) is decoded first, as live
traffic decodes a body for the body steps: the steps and **Show body**
see the decoded body, and the headers show the `Content-Encoding` the
upstream sent. `deflate` is taken both zlib-wrapped and raw, since
servers send either. An answer saved before decoding was added is
decoded when a preview reads it. An answer in another coding, in several, or one that does
not decode is reported as not previewed, with the reason. Call upstream
now works on a pipeline you have not saved yet, such as one you are
creating from an exchange: the editor holds the answer while you edit,
and **Save** keeps it with the new pipeline. Closing the
editor without creating it discards the answer. The call goes straight to the upstream, as **Direct to
upstream** in [Replay](replay.md) does: the checks against internal
addresses and the tenant's TLS verification apply, but no pipeline runs
on it and it is not recorded, so the node has no **View exchange**; **The
call as saved** in the preview is its only copy; it shows the first 64 KB
of a larger body, and for one kept in a file only its size, while the
preview runs on all of it. It waits as long as a
[Configuration](#the-configuration-plugin) step's timeout allows, else 10
seconds. A `POST`, `PUT`, `PATCH` or `DELETE` asks before it is sent, since
it repeats a write on the upstream. **Call again** sends it anew, **Use
the recording again** goes back to the recorded response.

Only an exchange that came through the forward proxy can call its
upstream from the preview. A reverse-proxy exchange's upstream is the one
its [site](reverse-proxy.md) names, not the request's URL, so its node
shows the sentence and a greyed-out **Call upstream now**. The same rights apply as for a step, and
the called response is kept with the pipeline's other outputs, outside
its versions and exports.

The MCP tools `run_pipeline_step`, `forget_pipeline_step_output` and
`use_recorded_pipeline_call`, and the API routes `POST
/tenants/:tenant_id/pipelines/run-step`, `forget-step-output` and
`use-recorded-call`, do the same; `preview_pipeline` and the preview
route use the saved outputs too, and a step outcome's `saved_output`
carries the same state (`stale?`, `changed`, `call_then`, `call_now`).
`run_pipeline_step` with `step_id` `__upstream__` calls the upstream,
`forget_pipeline_step_output` with it forgets the called response,
and the preview's `upstream` describes the node.

### Inputs from other pipelines

The preview runs this pipeline alone. A pipeline nested among others reads
what they set: the outer pipelines' Before steps run first (a request id,
a time stamp), and the pipelines inside its Continue run before its
After, so its After steps see what those set too (a dependency's health,
say). On the previewed exchange those values were recorded, and the
preview runs with them. **Inputs from other pipelines**, at the top of
the preview, lists them:

- **At the start**: what the pipelines outside this one had set when it
  began. The steps start with these.
- **From the inner pipelines**: what the pipelines inside its Continue
  added or changed. They are put in after the Continue, before After
  runs, so a change to this pipeline's own Before steps still shows. An
  Upstream, or an answer a step gives before the Continue, never reaches
  the inner pipelines, and these are left out then. What the inner
  pipelines wrote to [inner parameters](#inner-parameters) is listed
  here too, each as `outer.<name>`.
- **Parameters**: for a pipeline another calls, one field per
  [declared input parameter](#declared-parameters) (or, when it declares none,
  per input its steps read), started from what a recorded call to it on
  the exchange passed, else the parameter's default. With **Run as a
  call** on (the default for a pipeline that declares parameters) the
  preview runs the pipeline as a Call runs it: defaults fill empty
  fields, values are converted to their types, a missing required one or
  a value that does not convert stops the run with `input_error`, and
  the preview's response is what the caller gets back: the
  [Return](#the-return-plugin) step's value, else the last producing
  step's output. An empty field passes nothing. A recorded value the
  recording cut short or redacted is marked and not used, so the field
  starts empty and the default applies. For a pipeline that declares
  nothing every field is text and passes text: a script's
  `pipeline.call` may pass a number instead, so declare the parameter
  with its type to preview it as a call passes it.

Each value names the pipeline that set it (**set by**), the one whose
recorded step it ended with. The box heading counts the values and the
pipelines that set them. Like the [Outputs](#outputs) box, the box holds
**Values** (the groups above) and, when pipelines ran outside this one,
**On the way in**: one folded row per pipeline, outermost first, with its
request side's steps as they ran on the recorded exchange (the versions
of then, not today's), and **Open its editor**. Both collapse, and stay
as you left them. The values come from the exchange's [pipeline
executions](recording.md#the-pipeline-executions), where each step that
writes a variable records the variables as they stood after it, and a
Call step records the inputs it passed, after the defaults were filled. On an
exchange this pipeline did not run on (the one it was made from), it is
placed among the others by its priority.

You can type over a value to see what the pipeline does with another
one: a text value as it is, anything else as JSON. Text that is not JSON
is marked, and the recorded value is used. Changes apply to this preview
only and are not saved; **Reset to the recorded values** drops them. A
value masked for you runs as recorded and cannot be typed over. A value
the recording redacted or cut short is listed and not used.

### Outputs

**Outputs to other pipelines**, at the bottom of the preview, is the
other end of the Inputs box, drawn the same way: what this pipeline hands
to the pipelines around it, then what they make of it
[on the way out](#on-the-way-out). Its **Values** list what the exchange
ends with once this pipeline, and the pipelines outside it on the way
out, have run: **Inner
parameters**, each as `outer.<name>`, the values the wrapper around
this pipeline reads after its Continue, and **Variables**, what the
pipelines after this one start with. A row this pipeline's own steps set
or changed is marked **set here**; the others came in with the
[inputs](#inputs-from-other-pipelines) and went through unchanged. Values
are masked as a step's variables are.

Beside each value, **Recorded** is what the exchange ended with when it
went through: the last variables any pipeline recorded on it, every
pipeline as it stood then, this one included. A value that is not the
same on both sides, or that only one side has, is marked **differs**: a
change in this draft that alters what the wrapper or the later pipelines
get shows there. A recorded value the recording cut short or redacted is
named and not compared. Values collapses, and stays as you left it.

### On the way out

A pipeline nested among others does not have the last word on the
response: on its way back to the client, the pipelines outside it run
their response side on it, a wrapper's After reading the
[inner parameters](#inner-parameters) this pipeline wrote, say.
**On the way out**, in the Outputs to other pipelines box, runs them as they are
saved, from the innermost outward, on what this pipeline sends back, as
traffic does: an answer this pipeline gives goes out through their After
too, a failure looks for a catch and On error in them, and a wrapper
checks its parameters at its Continue. Their body steps get the body as
live traffic would give it to them ([When the body cannot be
held](#when-the-body-cannot-be-held)): with body transformations off, a
recorded `206`, an event stream, a coding the proxy cannot decode, or a
body over the cap or a limit, an outer pipeline set to **Refuse** fails
its body step with `body_too_large` or `body_unavailable`, and **What the
client gets** shows the 502, or the answer of its On error; one
set to **Bypass** lists its body steps skipped. Each pipeline is one folded row,
its name, how its steps ended and their names; unfold it for the steps,
and **Open its editor**. A Continue there is only its line, since what it
hands over is the response itself, and a step's variables are only those
it changed. Their steps that reach outside run dry. **What the client
gets** compares the response this pipeline
sends back with the one that leaves the last of them: status, headers
and body.

The pipelines are the ones that ran outside this one on the previewed
exchange, placed by priority as for the
[inputs](#inputs-from-other-pipelines); one disabled since is left out.
Each runs with its own variables as its request side left them on the
exchange, so a wrapper's After reads what its Before wrote there (the
preview does not run their request side again); a value the recording
cut or redacted is left out. The [Values](#outputs) show this pipeline's
own variables after them. A preview run as
a call has no way out: the caller gets the result.

An error no try caught on the request goes to [On error](#on-error) as
on traffic: this pipeline's own first, then that of the pipelines
outside it that wrap it, inner to outer, so an API's own error branch
and a shared error answer further out show in the preview as they
answer live. **On error of the pipelines outside** lists what each of
them did, and the request's answer names the one that answered. On the
way out only the pipelines outside that one run their response side.

### Steps

The editor shows four sections top to bottom, **Before**,
**Implementation**, **After** and **On error**, each with a heading, a
one-line explanation and its own **Add step...** picker of the plugins
this installation may use (Configuration in Before and among the
Implementation's own steps only; Continue and Upstream only in an empty
Implementation, or in the empty steps of a try that is its only node,
see [the upstream call](#the-upstream-call)) and, under **Containers**,
**Choice** and **Try**. The Implementation has no picker while it holds
Continue or Upstream. Each list inside a
choice or a try has the same picker under its steps. A new node goes at
the end of its list. The chevron in a list's header, or a click on its
title, folds the list to its header, which then shows how many steps
it holds. A list with
no steps starts folded; adding a step to a folded list unfolds it. A new
pipeline's Implementation starts with the default for where its requests
come in:
a single **Upstream** for a host the forward proxy serves, so the first
matching pipeline answers for the request and a broader one does not
join it; a single **Continue** for a host of a reverse site with an
upstream, so it takes its place among the site's layered pipelines; and
empty own steps for a host of a site with no upstream, whose steps make
the response. While the Implementation is still that default and the
other sections are empty, it changes with the **Host Pattern** you
type; once you edit them, it stays. A pipeline created from an exchange
starts with the default for the door the exchange came in by, and one
created through the API or MCP without an `implementation` with the
default for its host. A new Script step starts with a
script that returns the body as it is ([generated from its
input](#the-script-plugin) when it has one), a Respond step with status
200 and the preview exchange's response content type, a Transform step
with its side's ([Content type](#content-type)), a
[Request](#the-request-plugin) step with a `GET` to `https://`
whose response goes to the variable `response`. An empty list says "No
steps."

Each node is a card headed with its position in its list, its [step
id](#step-ids) and its plugin name, or **Choice** or **Try**
(**1. transform-1 · Transform**); a step whose **On failure** is
**Go on** is badged **on failure: go on**. The header has a drag
handle, up and down arrows that move the node within its list, an
**Enabled** switch that [disables it](#disabling-a-step) (the card turns
grey and reads **Disabled**; a disabled choice or try runs nothing in
it) and a bin. Drag a card by its handle to any place of any list, into
or out of a choice or a try, between Before, the Implementation's own
steps, After and On error: moving a Rewrite, Transform or Script step
from Before to After makes it work on the response. A Continue or
Upstream cannot be moved out of the Implementation. A container cannot be dropped into itself. The chevron before the
title, or a click on the title, collapses the card to its header (a
branch or a catch inside a choice or try folds the same way, its row
then saying how many conditions and steps it holds); the card keeps it while you move
it, a card with an error stays open, and nothing of it is saved.

The **⋮** menu beside a section's picker folds a whole section's cards
at once, those inside a choice, try or cache too: **Collapse steps** and
**Expand steps** fold or open the cards (and open the section, if it was
folded); **Collapse branches & catches** and **Expand branches &
catches** fold or open every branch, catch and **Otherwise** in it; and
**Collapse Id & description**, **Collapse configuration** and
**Collapse advanced**, each with its **Expand**, fold or open that part
of every card and leave the cards open. The menu offers only what the
section's cards have. Your browser remembers, for each pipeline and by
step id, the cards, branches, catches, Otherwise lists and parts of a
card you folded or opened, with the menu or one at a time, and puts them
back the next time you open the editor. A step whose id you change
starts again as drawn, a pipeline not saved yet keeps nothing, and a
folded section is not remembered.

A step that works on a body is marked **streams** when its settings let
it change the body as it passes, without holding it
([streaming](#streaming-the-body)). When a section has such a step, each
of its other body steps is marked **holds the body**, and pointing at the
mark says why (for example "regex_replace needs the whole body"). A
section with no streaming step shows neither mark. A script step that
reads and writes no body is marked **runs on the head**: it runs before
the body arrives and holds nothing. The preview's step rows carry the
same marks, though the preview itself always holds the body.

Above the sections, **Reads variables** lists the variables the steps
read: `vars.name` and `vars["name"]` in a script (not in a comment),
`${var.name}` in a template, a variable as a From and a Variable
condition. A name no step of this pipeline writes is marked **not
written here**, and the save refuses it: a pipeline's variables are its
own. A name built while the script runs (`vars[k]`) is not found. Beside it, **Reads step outputs**
lists the [step outputs](#step-outputs) the steps read, as `id.output`,
and **any step** when a script picks the step while it runs.

Below the header, **Id & description** opens the node's id and
description fields; they are closed until you open them, and open on
their own while one of them has an error. A node you add shows its
[default step id](#step-ids) as the placeholder of **Id**, a saved node
its own. A step id that is not valid, or that another node of the
pipeline has, is flagged under the field as you type; so is a
description that is not valid. The preview shows each step's description
under the step in its step lists.

A plugin step then shows its plugin's own form under **Configuration**,
open at first; its chevron folds the form to that line while you work on
the rest of the card. The form is the [Rewrite or
Transform](#the-rewrite-and-transform-plugins) list, the
[Script](#the-script-plugin) source, the
[Configuration](#the-configuration-plugin) fields, or the
[Respond](#the-respond-plugin) (**Status**, **Headers**, **Body**, **Body
from**, **Content type**), [Fail](#the-fail-plugin) (**Error type**,
**Message**, **Status**), [Validate](#the-validate-plugin) (**JSON
Schema**, a problem parsing it shown under the field), [Request](#the-request-plugin)
(**Method**, **URL**, **Headers**, **Send a body** with **From**, **To**,
**Proxy user**, **Success statuses**, **Follow redirects**,
**Authorize with the auth profile for this URL** and a
**Retry** group) or [Call pipeline](#the-call-pipeline-plugin)
fields. An [Authorize](#the-authorize-plugin) step has no form: it says
what it does and links to the tenant's
[**Authorization**](app:/tenants/{tenant}?tenants_tab=authorization)
tab. **Pipeline** in a Call pipeline step lists the tenant's other
pipelines by name, and the step says so when the pipeline it calls calls
this one back ("Calls back into this pipeline …"). No step has a
direction field: its side sets it.

Under the form, an **Advanced** toggle that opens like **Id &
description** holds **On failure**, **Fail** (the default) or
**on failure: go on** ([when a step fails](#when-a-step-fails)), and, on a Script,
Call pipeline or Request step, **Timeout (ms)**; the card's header says
**on failure: go on** whenever that is set, so the policy is visible
with the toggle closed.

A **choice** card holds its branches, **Branch 1**, **Branch 2** and so
on, each with its **When** conditions, edited like the match conditions
(no body conditions, and no response status or response header in **On
receive**), and its
steps; **Add branch** adds one, **Add otherwise** adds the **Otherwise**
list, which can be removed again. A **try** card holds its **Try** list
and its catches, **Catch 1** and on, each with **Errors** (error types
separated by commas or spaces; empty takes any), **When** conditions,
its steps and **Then**, **Continue** or **Propagate**; **Add catch** adds
one.

In a Rewrite step's form, header and query manipulations are rows of a
name and a value (a name only for **Remove**), described under
[the Rewrite and Transform plugins](#the-rewrite-and-transform-plugins).

### Steps whose plugin is not available

A stored step whose plugin is gated and not licensed shows its plugin's
one-line description and a note that it is not applied; it is kept as it
is when the pipeline is saved, can be moved or removed, and cannot be
edited. Saving refuses a new or changed step of such a plugin with "the
Configuration plugin needs the configuration_plugin licence feature".
A step naming a plugin that is not installed says so and must be removed
before the pipeline can be saved.

### Stored entries a step no longer takes

A step saved by an older release can hold an entry the plugin refuses
today: a Rewrite of a type it no longer takes, a header name that is not
a valid one, a Configuration value it cannot read. Traffic skips only
that entry and applies the step's others; a step with no usable entry
left is not applied at all. The editor names the skipped entries under
the step, for example "1 entry is not applied: request rewrite 2:
"prefix" is not a rewrite on the request (it takes …)". The pipeline can
still be saved with the step as it is; changing the step means fixing or
removing the entry, since a new or changed step is checked in full. Each
execution records the skipped entries under the step as
`skipped_entries`, and the step lists of the Pipeline Executions window
and of the **Executions** tab show them under the step with their
reasons. An expanded exchange, which lists no steps, says how many step
entries were not applied; **Show** opens the list.

### Saving

**Save** validates the pipeline — a
duplicate name, a condition without a type, a step its plugin refuses, a
choice without a branch, a call to a pipeline that does not exist — and
shows the problem without saving: a node's problem under that node (a
branch's or a catch's under its container), anything else above the
form. A save can also go through with **warnings**: something that is
allowed but likely a mistake, such as a parameter no step reads, a Call
that omits a required parameter, or an endpoint that does not fill a
required inner parameter of a wrapper around it. **Save** then lists
them in a "Saved with … warnings" box above the Save buttons, until the
next save; **Save and close** shows them in a notice on the page it
returns to. The MCP tools return them with the saved pipeline. A
successful save clears the tenant's pipeline cache. The MCP
tool `validate_pipeline` and the API route `POST
/tenants/:tenant_id/pipelines/validate` run the same checks without
saving.

## The flow view

The flow view is a pipeline's own place: it draws the steps as a
diagram you can read at a glance, previews them on an exchange, runs
their tests and edits them. **Pipeline** opens it as a tab of the
Workbench: in a pipeline's row on the [**Pipelines**](app:/pipelines)
list (the actions menu in the table, the row's icon in the tree, and
**View pipeline** in an expanded row), on each pipeline of an exchange's
executions and on a Call step's called pipeline there, previewing that
exchange, and **View pipeline** at the foot of the Pipeline Executions
window does the same; **Flow** in the editor's heading opens it too. It shows the saved pipeline, or your draft
while you have one open, and every member of the tenant can open it; a
member who may write pipelines can also change it there (see *Editing in
the flow* below). The flow is also a page of its own at
`/pipelines/<id>/flow`, an address you can share.

The request comes in on the left and the response goes out on the right:
**Before**, **Implementation** and **After** in the order they run, each
a dashed area with its steps joined by arrows. **On error** sits in its
own area below, because it runs only when a step fails. Each step shows
its plugin, its step id and a one-line summary of its settings; a Call
step names the pipeline it calls as a link to that pipeline's flow. The
step in Implementation that says where the response comes from (Continue or
Upstream, or the Try or cache around it) has a blue border. A disabled
step, or one whose plugin is not installed or not licensed, is dashed and
faded, with a note saying why.

A choice, a try and a cache are boxes with a lane for each list of steps
they hold: a choice has one lane per branch, labelled with the branch's
description or its When, then **Otherwise**; a try has its body, then
one lane per catch; a cache has the steps it runs on a miss. Hover a
lane's label to read a long condition in full.

Click a step or a container's heading to open its details beside the
diagram: its section, its description and summary, the pipeline a Call
step runs (a link to that pipeline's flow), a step's error policy and
timeout, and a choice's branches with their whole When. The close
button closes the details.

### Editing in the flow

**New as flow**, beside **New Pipeline** on the
[**Pipelines**](app:/pipelines) list, starts a new pipeline in the flow
(as a Workbench tab, or the page `/pipelines/new/flow`): a blank one
with the forward proxy's Upstream, in edit mode, its own draft. Give it
a name in the Pipeline card's settings and a host in **Match**, add its
steps, and **Create** saves it; until then a row under the toolbar names
what is missing. Once created the flow is the new pipeline's. A new
pipeline has no preview, **Tests**, wrappers or last match until it
is created.

Above the flow a card shows the pipeline's own settings: its name,
whether it is enabled, its priority and deadline, the exchange it
links, and its labels. Click
it to see them all beside the diagram: also its description, body
limit, what happens over the limit and how failures are logged, its
parameters and its context. Between **Request**
and **Before** a **Match** box shows what a request must meet for the
pipeline to take it: its host, and its conditions in one line. Click it
for the whole list.

**Configuration** is always in edit mode for a member who may write
pipelines: there is nothing to press first. **Save** and **Discard** stand
in the bar at the foot of the flow (the Workbench tab's foot, or the
page's), and turn on once there are unsaved changes. A link from an
exchange or an execution opens the pipeline's **Executions** instead, with
that execution picked, to be looked at; **Configuration** is one click
away. Your changes go into the pipeline's
draft, the same one the editor works on: an editor open on the pipeline
shows them as they are made, and the flow shows the editor's. A row
under the toolbar says how many unsaved changes the draft holds and any
problem that would stop a save. **Save** saves the draft as the
pipeline; **Discard** drops its unsaved changes, for everyone editing
it. Another tab leaves edit mode and keeps the draft, and **Configuration**
takes it up again.

Closing the Workbench tab with unsaved changes asks first, as the pipeline
editor's tab does: **Keep editing**, **Discard and close**, **Close and keep
the draft** or **Save and close**. A new pipeline offers **Keep editing** and
**Discard and close**. On the flow page the browser asks before you leave.

The pipeline's settings start with what the editor's Details column
starts with: the pipeline's source exchange and last match, and its
**Connected exchange**, with **Show** to open it. In edit mode paste an
exchange id and **Update** to connect it, **Connect last match**,
**Clear** the connection, or **Connect it** to connect the exchange the
flow was opened with. The connection goes into the draft, and **Preview
against**'s **Connected exchange** follows it.

In edit mode the details are open for changes. The pipeline's settings
are fields, and labels can be added, changed and removed; a new
pipeline is offered the editor's **Suggested:** `path` label from its
path condition. The match's host offers **Any host** or **Specific
hosts**, as the editor's does ([above](#conditions)), and its conditions
are the editor's: add one with **Add condition...**, change it in place,
remove it with its bin. A step's
settings are its plugin's form, as in the editor; every change goes
into the draft as you make it, and a field that takes a JSON path
offers the paths of the preview exchange's body as you type. The
**Enabled** switch beside the step's section turns the step (or a
choice, try or cache with all it holds) off and on; the step the
response comes from has none. Outside edit mode they are only shown.
The pipeline's settings also hold its **Parameters** and **Context**, the
editor's own panels (add, change and remove a row, **Declare from the
steps**); the host and conditions are in the **Match** box, which the
settings link to. The steps of the pipelines that wrap this one, or that
its Call steps run, are edited in their own flows. A flow at an earlier
revision, or of a deleted pipeline, is read-only, as it is for a member who
may not write pipelines.

In edit mode the diagram shows a **+** at every place a step can go:
before, between and after the steps of each section and of each lane
of a choice, try or cache. Click one to pick what to add there: the
plugins that can run on that side, which a filter narrows by name or
description, or a Choice, Try or Cache. The new step opens in the
details, ready for its settings.
Drag a step (or a container by its heading) onto a **+** to move it
there, into another section or lane too; Escape, or letting go
anywhere else, leaves it where it was. A step's details also offer
**Move earlier**, **Move later** and **Remove**. A choice runs the
first branch whose conditions hold, so the order of its branches
matters: in edit mode each branch's label has a handle to drag it onto
another branch of the same choice, which it then takes the place of, and
arrows that move it one place earlier or later. **Otherwise** always
comes last. The step the response
comes from (Continue or Upstream) stays where it is, and nothing is
added beside it: change it in the editor. The pipelines that wrap this
one, and those its Call steps run, are changed in their own flows.

### A pipeline as it ran

A pipeline has a **revision**: 1 when it is created, and one more with
every save that changes it (the editor's Update, the Enabled/Disabled
toggle, an import, a version restore, a save through the MCP tools or
the JSON:API). Every exchange records the revision of each pipeline that
ran on it, the ones its Call steps ran included, and every execution the
revision of its pipeline, so an old exchange's pipeline is shown as it
ran, not as it has been saved since.

**Show** beside a pipeline of an [expanded exchange](recording.md)
opens the flow at that revision (its **Pipeline** opens the pipeline as
it is now). A note above
the diagram says which revision it is and when it was saved, and links
to the pipeline as it is now. The flow at an earlier revision is read
only: the step details offer no changes, no draft is drawn, and a save
does not redraw it. The pipelines wrapped around it and those its Call
steps run are drawn at the revisions the exchange recorded for them
when it ran them, the others as they are now. Configuration previews
that revision on the exchange. At the pipeline's current revision the flow
is the ordinary one. A pipeline deleted since is drawn from its
versions, marked as deleted.

Exchanges and executions recorded before revisions existed have none,
and open the pipeline as it is now. A pipeline's versions are kept for
as long as the tenant exists, deleted pipelines' too; a revision no
version holds draws the pipeline as it is now, with a note saying so.

### Configuration

**Configuration**, **Tests**, **Executions** and **History** are the flow's tabs.
Configuration shows the steps as they are set and, at the same time,
what they did on an exchange: it previews the pipeline live.

The preview runs the pipeline on an exchange without sending anything,
as the editor's preview does and with the same inputs: a dry run of the
pipeline as you have it, your draft when you have it open in the editor
(it runs again as you change the draft), else the saved one. The steps
that reach outside (a Request, a called pipeline's) use what they
recorded on the exchange, and the upstream's response is the one
recorded; the pipelines wrapped around it show what they recorded. A row
under the toolbar says which exchange, as the editor's **Preview
against** does: **Linked exchange** (the one the editor was previewing
when you pressed **Flow**, or the exchange whose executions you came
from), **Connected exchange** (or *none*) and **Last match** in the day;
the first offered is chosen, and a click picks another. The Pipeline
card above the flow says which exchange the pipeline is connected to; its
settings show the last match, or **No match in the last day**, with a
button that looks again. A step's details show its outcome in each phase, its
time, the calls it used and its outputs, masked values masked; **Open
exchange** opens the exchange itself. Under **What it changed** it shows
what that step did to the exchange: the request or response head's
method, URL, status and headers before and after, a body's line diff
with the full bodies behind **Show**, and the answer a step gave; a step
that changed nothing says so. The step the response comes from
(Upstream or Continue) shows the upstream call instead: what was sent to
the upstream (method, URL, headers and body) and the body that came
back, before the After steps (its status and headers are the step's
outputs, beside its outcome). A step of another pipeline (a wrapper's,
a called pipeline's) shows what the exchange recorded of it instead, as
the dry run is this pipeline's alone. The **Response** end
shows what the whole pipeline changed, as the editor's preview shows it:
the match, the request and the response before and after, every body,
and each step's outcome, with **Refresh** to run it again.

In Configuration, every step that ran shows its time in
microseconds beside its outcome, all its phases summed. The steps that
call out also show, in purple, how long the outside took as the exchange
recorded it (a dry run calls nothing): the Upstream step the exchange's
response time, a Request step its calls' (every attempt and redirect).
**Request**, the first box, shows the method the client sent, and over
it a caption says who made the request
(the proxy user, else the client's address) and how long ago, with the
time itself on hover. **Response**, the last box, shows the status the
client gets (the dry run's, else the one recorded), and its caption the
exchange's response time (in purple) and this pipeline's time in the
dry run. Their details end with **Timing**: a
Request step's lists its calls; the Upstream step's and **Response**'s
list this
pipeline's time in the dry run and every time the exchange recorded,
from the request body's arrival and the pipelines' matching, request and
response phases to the **time to first byte** (when the proxy had the
response head: the upstream's, a mock's or a step's answer, not when it
sent anything) and the response time. The
**Match** box says at its top whether the exchange matched (**matched**
or **not matched**) and how long matching took: the host pattern, then every condition, as the
proxy checks them. Its details list, under **On this exchange**, which
of them held. The editor's preview shows the same time beside its
**Match** badge.

The diagram marks every step with what it did (**applied**,
**responded**, **failed**, …; a choice says which branch it took,
**branch 1**, **otherwise**, or **no branch held** when none matched),
and the steps that did not run fade. A step that did not run says so.
The Upstream or Continue step is not run by a dry run and never fades:
**Response** shows what came back. A called pipeline drawn inside its
Call step (**Called pipelines**) shows what the Call ran of it; opened
on its own, from the Call step's link, which carries the exchange along
(so does a wrapper's name), it is dry-run as that call runs it, with the
inputs the recorded Call step passed it (as the editor's **Run as a
call**), not as a pipeline of its own. With no exchange at all there is
nothing to preview, and the **Request** end says how to get one.

In **Configuration**, a step's details hold the same form the editor
shows for that plugin: locked, and open for changes in edit mode (see
*Editing in the flow*). In edit mode a step's (or a choice's, try's or
cache's) **Id** and **Description** are fields above it too: the
description changes as you type, the id when you leave the field, and an
id another step already has is refused with a note saying so. A step's
**Policy** is fields too: **On error** (fail, or continue) and
**Timeout** in milliseconds, empty for the default; a timeout that is
not a whole number over 0 is refused with a note.

A choice's, try's or cache's details hold its own settings in edit mode:

- **Choice**: each branch's **Id**, **Description** and **When**
  conditions (the condition editor, as the match's), a bin to remove a
  branch (not the last one), **Add branch**, and **Add Otherwise** /
  **Remove Otherwise**. Reorder the branches by dragging them on the
  diagram.
- **Try**: each catch's **Errors** (comma-separated, empty for any),
  **Then** (go on after the try, or propagate the error), its **When**
  conditions, a bin (not the last catch), and **Add catch**.
- **Cache**: **Key**, **Store**, **TTL**, **Wait** and the limits,
  **Skip the lookup when** and **Keep only when**, and, around the
  Upstream step, the response rules (the statuses kept and the three
  yes/no rules).

The steps inside are the diagram's: add, move and remove them there.

A step that reaches outside the proxy (a Request or Call step) shows,
in its details, what the editor's step card shows of its call: whether
the dry run uses a kept output, **Run** (or **Run again**) to send its
call for real and keep its output on the pipeline for later previews,
**Use the recorded call** when the preview's exchange recorded one, and
**Forget** to drop the kept output. The Upstream step offers **Call
upstream now** (**Call again**), sending the request as the steps before
it leave it and running the steps after on its response, and **Use the
recording again**. They need a saved pipeline you may change and an
exchange that is still stored (not a connected exchange's copy); you need
not be in edit mode, as they change no setting.

**Configuration** previews too, whenever there is an exchange to preview
against (**Preview against** is shown above the diagram in both): the
diagram marks every step with what it did on that exchange. While
**Inline diff**, on the **Preview against** row, is on (it is unless you switch it off),
the step you select, in edit mode or not, has a card under it on the
diagram (beside it in the vertical orientation) showing what it changed: the lines of a body (removed in red,
added in blue, up to 40 and how many more), the headers it set or
removed, the answer it gave, or its error. The card is as big as what
it shows, up to a largest size; drag its corner to set that size, which
stays as it updates, for the next step's card, and next time in the
same browser. It scrolls inside, and dragging in it does not move
the diagram. Under a
step's form **On this exchange** shows what the preview did with that
step: the exchange it ran on, its outcome in each phase with its time
and its work (the BEAM's reductions), its error when it failed, and
what it changed. It runs again a moment after every change
to the draft, here or in the editor, without holding up your typing:
while a newer run is on its way the last result stays, dimmed, with
**Updating…**. Edit a script and watch its output follow.

- When you have the pipeline open in the editor, the flow draws your
  draft, unsaved changes included, and says so above the diagram; a
  change in the flow's edit mode goes into that draft, and the editor
  shows it as one of your own unsaved edits. A flow tab in the
  Workbench shows the draft as it is each time you switch back to it.
- A Script step added in the flow starts from the body it gets: once
  the dry run reaches it, its default script is replaced by the one
  **Generate from** would build from its step input. **Generate from**
  works as in the editor, from the flow's dry run.

Click **Request** or **Response**, the two ends of the flow, to see what
the exchange the preview uses received and sent: its details as the
monitor shows them, masked values masked, opened on the request or on
the response and the rest folded. **Request** first
lists what goes **into the pipeline** besides the request, as the dry run
takes it, in the editor's **Inputs from other pipelines** block: the
**parameters** a call passes (with where each value came from, and
**Run as a call**), the **context** the wrappers would have written (the
names the wrappers declare, the names the steps read and those an outer
pipeline wrote on the exchange) and the **variables** it begins with.
Change any of them as in the editor: type over a value, switch **Run as
a call**, **Add** or remove a context row; the dry run runs again, and
**Reset to the recorded values** takes them back. A masked value is
shown masked and runs as recorded. The changes are for the preview
only, and go when the Preview switches to another exchange.
**Response** first lists what the dry run wrote **out of the
pipeline**: the variables it set. Its **What the pipeline changed**
has the editor's sampling of a large response body, and **Run on the
full body** for one run on all of it; the sampling settings stay while
the flow is open.

### Executions in the flow

**Executions**, between **Tests** and **History** in the flow's toolbar,
lists the pipeline's executions in a time range, newest first and 20 to a
page, each with its time, method and path, status, duration and the
revision it ran at. The time range is the same control as the monitor's,
**Today** by default, with **‹ ›** and **Custom**; the range and the page
are the app's shared time range, kept in the address, so a reload or a
shared link shows the same window. One execution is always picked: the
exchange you came from, else the newest. An exchange you came from that
the range does not hold is pinned on top, as is a connected exchange that
is older or no longer stored. A
click previews that exchange in the diagram, as **Configuration** does, and
the preview stays on it when you go back to **Configuration**. **Preview
against** names it **Selected execution**, beside the **Linked exchange** you
came from and the **Connected exchange**. This is
*linking*: the pipeline is opened on an exchange for as long as you look at
it, and nothing is stored.

With a step selected on the diagram, the panel on the right has two tabs,
**Execution** and the step's details; picking a row shows **Execution**.

**Connect pipeline to this exchange**, in the panel on the right, stores
the bond at once, with no save and no new revision, and keeps a [copy of
the exchange](#the-copy-of-the-connected-exchange), so the preview outlives
the traffic. With a draft open it goes into the draft instead, and
**Save** writes it. Only a member who may write has the button. A new
pipeline, or one opened at an earlier revision, has no Executions.

### History in the flow

**History**, beside **Tests** in the flow's toolbar, lists the
pipeline's versions in a column left of the diagram, newest first: each
save's revision, whether it created or updated the pipeline, when, and
how many fields it changed, 20 to a page. The current revision is marked
**current**, and the one drawn is highlighted. What you ticked stays
ticked when you change page, so two versions on different pages compare.

- **Click a version** to draw the pipeline as it was at that revision,
  read only. Its details list the fields that save changed, and
  **Restore revision** saves it as the pipeline again (for a member who
  may write pipelines): the restore is a new revision, so nothing is
  lost.
- **Tick two versions** to compare them. The diagram draws the newer
  one and marks what changed since the older: a step **added**,
  **changed** (its settings, description, enabled state, error policy or
  timeout; a choice's branches) or **moved** to another section or lane,
  each with a coloured border and its mark in words. A bar above the
  diagram names the steps that were removed, and the Pipeline and Match
  boxes say **changed** when their settings or conditions did. Steps are
  told apart by their ids.
- **Text** shows the two revisions as the export writes them (without
  the tests, which are not part of a version) in a line diff instead of
  the diagram (or, in Parallel, the editor); **UI** goes back, **Clear**
  drops the comparison. In the Text layout the comparison is always
  the line diff.

Click a step (or **Request**, **Match**, the Pipeline card) for its
details: the column on the right then has two tabs, the revision's
panel and the step's details, and a click on another step opens its
tab again. Closing the details leaves the revision's panel. A step
picked stays picked as you draw another revision, found by its step id
wherever it sits there (nothing is picked when that revision does not
hold it). History stays on while it draws an earlier revision, and
edits nothing: opening it leaves edit mode (the draft and its changes
stay), and **Configuration** takes it up again.
Leaving History draws the flow as you opened it again. A new pipeline
has no History, and neither does an installation whose licensing leaves
out version history, as the editor's does.

### Tests in the flow

**Tests**, beside **Configuration**, lists the
pipeline's tests left of the diagram and runs them as the editor's
**Run all** does: against your draft when the flow draws one, else
against the saved pipeline, sending nothing and storing nothing. Each
test shows the result of that run, in words (**Passed**, **Failed**,
**Error**, …) and colour, and the result of its latest stored run
(**Saved:**), 20 tests to a page, oldest first; the counts cover every
test. A failure count shows on **Tests** itself, from the moment the
pipeline opens: until the tests run it counts what their latest stored run
failed. The tests run when you open **Tests**, and again whenever the draft changes while it
is open, here or in the editor; **Run again** runs them anyway.

Pick a test to see its run through the flow: the diagram marks every
step with what it did and fades those that did not run, as Configuration
does for an exchange, and **Response** shows how the test ended. Its
details open on the right, and stay while you change page: the test's
request, its outcome, the expectations a failure did not hold (masked for
a member who sees recorded values masked), and its **History**, **Check
staleness** and **Edit** (**View** if you may not change tests). Click a step and its details take a tab of their
own beside **Test**. Pick the test again, or close its details, to let go.
In Parallel and Text the details sit under the list.

While there are tests, one is always picked: the one you picked last, else
the first on the page; deleting it picks the next. Changing page leaves the
pick alone.

The picked test shows on the flow itself. At the bottom of a step stand the
test's facts, from its run: on the **Upstream** `Mocked 200`, on a Request
step its mocked statuses, on any step its Called assertion
(`Called 1 of 1 times`) and how many of its other assertions passed or
failed. The **Request** end shows the test's method and the **Response** end
how the run ended, as they show the exchange elsewhere in the flow. Each says
its outcome in words.

A click on a node shows what the test has of it in the column on the right,
read-only and exactly as it looks when edited. A step's own details are not
shown here; the **Configuration** tab has them.

- **Request**: the test's method, URL, headers and body.
- **Upstream**: its mocked answer, a Called assertion, and assertions on
  the request as it was sent.
- **A Request step**: its mocked answers, one per call in order, a Called
  assertion and assertions.
- **Any other step**: a Called assertion and assertions.
- **Response**: the whole test's expectations, each with its latest result.
- **No node** (close the node): the test's name, labels, whether it is
  enabled, its **Store seed** and **Ignore** tabs, the **Last run**,
  **History** and **Check staleness**.

**Edit**, in the footer, edits the test. The Tests tab never edits the
pipeline: going to it stops the pipeline's editing, keeping its draft, and in
Parallel and Text the pipeline's editor can be read but not changed. If you
may not change tests, or there are none, there is no **Edit**: the column
already shows everything. A draft of the pipeline stays drawn, and the tests
run on it. A bar under the toolbar names the test and holds **Run**, **Take result as
expectations**, **Discard**, **Save** and **Done**, and the column's fields
can be changed. The node stays picked through **Run**, **Save** and **Done**.

The sidebar lists a test's assertions one line each, with what they check
and how the latest run went: open a line to see or edit the whole row. One
that failed starts open.

A step's **Spy** watches it without changing the run, where a **Mock**
replaces it (Request steps and the Upstream can be mocked). It holds three
kinds of row, and the step's node sums them up, as `Spy: 3 passed`.

**Input** and **Output** check what went into the step and what came out of
it: choose the side and part (the request's method, URL, a header, the body
or the JSON body; the response's status, a header, the body or the JSON
body). **Body** is the whole body, checked as in a test's body assertion:
equals (with **Ignore fields** and **Normalize JSON**), contains, a regular
expression, a JSONPath, a JSON Schema, empty or not empty. **JSON body** is one
key or field of it at a JSON path, and the other parts are checked the same
way, with **equals**, **contains**, **exists** or **matches** (a regular
expression). Each row shows what the latest run
**Recorded** there, and a new one starts filled in with it. An equality that
fails shows the **Diff** of expected against recorded, here and in **Review
failures**, with **Ignore** for each field of a whole body that differs. In
the test's edit mode **Accept recorded value** takes the recorded value, and
**Accept new result** in the review does so for every such row of the test;
a **contains**, a pattern or a schema stays as written. The **Response**
node shows the same **Diff** and the same buttons for a status, a response
header or a response body that failed its equality. A step that did
not run fails its Input and Output, and says so. What can be seen depends on
the step's phase:

- A step on a head (a Rewrite on headers, a Condition) sees the method, URL or
  status and the headers; there is no body at that point.
- A step on a body (a Script, a Transform) sees the body, and not the status
  or headers. Only the first 64 KB of a body is kept for this, and one that is
  not text is not kept.
- A step that answers has the answer as its Output.
- A Request step's Input and Output are the message it passed through. The
  call it made, and its answer, are in its **Mock** and its **Step result**.
- The Upstream has no Input or Output: what it received is what **Assertions
  on the request sent** checks, and what it answered is its **Mock**.

A **Called** row says how many times the step ran: **exactly** a
count, **at least** a count, or **never**. A step counts once each time it
runs; a retry inside a step is still that one run, and a step run in both
the request and the response phase counts the larger of the two. A step
that was not reached, was skipped or is disabled counts 0.

Under **Other assertions**, a **Step result** checks something the step
recorded beyond its message, such as a store's key: choose it from what the
latest run recorded, shown with the value it had. Timings are left out, since
no later run repeats them. Before a first run you can type the field's name
instead, and a step that recorded nothing else offers no Step result. An
**Outcome** can no longer be added, Called saying whether a step ran; one
already saved keeps working, and shows there with its delete. A step in a
called pipeline can be asserted on where
the flow draws it. A step without an id cannot be named, so it holds no
assertions; give it an id in the pipeline.

While you edit, **Suggested** offers assertions for the step or the
Response, a step's Output and Input first and what the step changed before
what it left alone, filled in from the test's latest run, else its recording,
else the exchange the flow previews; each says which in its tooltip, and one
the test already has is left out. A new row starts with the recorded value for its
field, so it passes on the next **Run**, and changing the field fills it
again unless you changed the value. Header names, JSON paths and values
complete from the same data. Values that are masked or `[REDACTED]`, and
credential headers' values, are never suggested or filled in; if you see
recorded values masked, nothing is.

The **Tests** tab shows tests, never the pipeline: a click on a step shows
that step's part of the test, not the step's settings, and **Parallel** and
**Text** show the test. Opening the tab from the pipeline's Parallel or Text
shows the test the same way.

**Parallel** shows the picked test in columns beside the list: the test (name,
labels, **Enabled**, store seed, ignores, last run), its request and answers,
and its expectations. Under **All expectations**, **Steps** lists the flow's
steps with what the test has of each; click one to open its Spy and other
assertions, as a click on the diagram does. Each step's mock is under
**Answers**. Until you press **Edit** it is read-only; while the test is being
edited it works on the same draft as the diagram.

**Text** shows the picked test as YAML in the diagram's place: its name,
request, answers, store seed, expectations and ignores. Until you press
**Edit** it is read-only. While the test is being edited it works on the same
draft as the diagram: what you type goes into the draft, **Save** saves it, and
**Horizontal** or **Vertical** go back to the diagram without asking. Text that
cannot be read changes nothing, and says why on its line. A reload goes back to
the diagram.

A run uses the same draft of the pipeline the Tests tab runs against, and
nothing here changes the pipeline: its own **Edit** and **Save** are gone
until you click **Done**. Saving keeps the test and the node open, updates
the list and runs the tests again.

With unsaved changes, **Done**, another test, another tab or layout, and
closing the Workbench tab ask first: **Keep editing**, or **Discard and
close**. Your browser asks too before the page is left or reloaded. If
someone saved the test while you were editing it, here or in a Workbench
tab, your save is refused and says so; your changes stay on screen.

The panel does what the editor's **Tests** panel does:

- **Run and save** runs the tests on the pipeline as saved and stores
  the results; **History**, in the test's column, lists its stored runs.
- **Save as test** makes a test from the exchange the preview runs on
  (not a connected exchange's copy), and **New test** writes one by hand,
  on the flow as **Edit** does; saved, it joins the list.
- **Accept new result**, on a test whose run here failed, makes that
  run's result the test's expectations, and runs the tests again.
- **Delete** removes a test.
- **Schedule** sets, changes or removes when the pipeline's tests run on
  their own.
- **Check staleness**, in the test's column, checks its stubs against newer recorded
  traffic (where licensing includes it); a test with updates says how
  many, and **Review updates** opens their review on the Pipelines page,
  as **Review failures** does for the tests whose latest stored run
  failed.

Every action but the runs and History needs a member who may write
tests.

When the pipeline has a draft with unsaved changes that the flow does
not draw (someone else is editing it, or you left it), a note above the
diagram says so: the flow and its tests show the saved pipeline until
you open **Configuration**.

### Wrappers

A pipeline earlier in the order whose Implementation is Continue runs
around the pipelines after it ([How pipelines nest](#how-pipelines-nest)).
**Wrappers**, on the **Preview against** row, draws them: each wrapper is a frame with its own Before,
Implementation and After, and the next pipeline sits inside it right
after its Continue step, the pipeline you opened innermost with a blue
outline. That is the order a request takes through them. A wrapper marked
**wraps** takes every request this pipeline takes; **may wrap** means it
takes some of them, depending on a header, a query parameter or a
pattern, so which of these actually run is decided per request. A
wrapper's name opens its own flow. When no pipeline wraps this one, the
toolbar says so instead of offering the switch.

### Called pipelines

When the pipeline has Call steps, **Called pipelines** draws each called
pipeline inside its Call step: the step heads a box holding the called
pipeline's own Before, Implementation and After, marked **called** (its
host, conditions and priority do not apply there). A called pipeline's
own Call steps open the same way, a few levels deep; one that calls back
into a pipeline already on the way down is not drawn again. Its steps
open their details like any other, and on the Preview they show what
the Call step recorded of them. The called pipeline's name opens its own
flow.

To open just one, click the outward arrows on its Call step; the inward
arrows at the left of an open Call step's header close it again, with
every pipeline drawn inside it. The switch stays on only while every Call step is open:
when some are, it opens all of them, and when all are, it closes all of
them.

On the Preview, a Call step's details list the **Inputs** it gave the
called pipeline, each as `input.<name>` with the value it resolved to on
the exchange, masked as a variable of that name is. The pipeline
executions show them on the Call step the same way.

### Moving around the flow

- **Horizontal** and **Vertical** turn the flow left to right or top to
  bottom; in vertical, a container's lanes sit side by side. Your browser
  remembers the choice.
- **Parallel** shows the pipeline in [the editor](#the-pipeline-editor)
  instead of the diagram, with its Save at the foot; the step you had
  selected is brought into view. The flow's tabs stand for the editor's
  own Flow, History and Tests buttons, and the diagram's switches
  (wrappers, called pipelines, **Inline diff**) are not offered. In
  **Tests** and **History** the list is the first column, left of the
  editor: Tests takes the place of the editor's details, and History
  folds away its preview. On **Executions** and **History** the editor is
  read-only, in **Text** too, with no Save; **Configuration** opens it for
  changes again. The last step card you click or type into is
  the step selected when **Horizontal** or **Vertical** brings the
  diagram back. Comparing two versions marks the editor's step
  cards as on the diagram (**added**, **changed**, **moved**, in words
  and colour) and rings the sections that hold one; the steps removed are
  listed above. **Text** shows the comparison in the editor's place. **Horizontal** or **Vertical**
  brings the diagram back, with the editor's changes in it. A new
  pipeline, and the flow of an earlier revision, have no Parallel.
- **Text** (the layout, beside **Parallel**) shows the pipeline as YAML,
  the way an export writes it but without the tests, with
  the preview beside it. A Script step's source is coloured as Lua. As
  you type a key, the editor offers the keys that fit where you are: the
  pipeline's fields, a step's, a container's, a branch's or a catch's,
  and in a step's `configuration` its plugin's settings. After a key it
  offers the values the field takes (a plugin for `plugin:`, a pipeline
  for a Call step's `pipeline_name:`, an error type in a catch's
  `errors`); **Ctrl**+**Space** opens the list anywhere. A new list
  item (a `-` and a space) offers whole entries too: a parameter, a step
  of each plugin the section takes, a choice, try or cache, a branch, a
  catch, a condition of each type; **Tab** moves through the parts to
  fill in. Point at a key or a plugin to read what it does. Inside a
  Script step's source you get the Lua editor's own completions and help.
  Where the [assistant](assistant.md) runs on an API backend for you and
  neither the tenant nor you switched it off,
  **Suggest** (or **Alt**+**\\**) asks it for the text at the cursor: it
  shows dimmed until **Tab** takes it, and **Esc** or another keystroke
  drops it. A
  change goes into the draft as you type, and the preview runs again,
  as a change on the cards does; the steps you add without an `id` get
  one. Text that cannot be read (broken YAML, a field a pipeline does not
  have, a step whose plugin does not exist) changes nothing: a red dot in
  the margin marks its line, and the reason is written at the line's end.
  A bracket or a quote left open is marked where it opened. The checks
  Save makes (a step's settings, a script that does not compile) mark
  their lines too, but do not hold the change back; Save refuses what
  they refuse. A script's error is marked on the line of the script it
  names. Comments and
  the order you wrote the keys in are not kept: when someone else in the
  draft changes the pipeline, the text is written out again. In
  **History**, comparing two versions shows the line diff in the text's
  place. Like Parallel, Text is not offered for a new pipeline or an
  earlier revision.
- The layout you pick is part of the address (`?pipeline_layout=horizontal`,
  `vertical`, `parallel` or `text`), on the flow page and under a
  Workbench tab, and goes along as you move around the app: a reload, a
  link you share, the next pipeline you open and the way back all open
  the same one.
- The tab you open is part of the address too (`?pipeline_tab=tests`,
  `executions` or `history`), on the flow page and under a Workbench tab,
  and goes along like the layout: a reload, a shared link and the next
  pipeline open it. A tab that pipeline does not offer opens Configuration,
  and so does a flow opened on an exchange or an earlier revision.
- Drag the canvas to move it. Hold **Ctrl** (**Cmd** on a Mac) and use
  the wheel, or pinch on a trackpad, to zoom where the pointer is.
- **+** and **−** zoom, the percentage between them goes back to 100%,
  and **Fit** scales the whole flow into view.
- **Fullscreen** fills the screen with the flow; **Esc** leaves.
- With the canvas focused, the keys **+**, **-**, **0** (100%), **F**
  (fit) and the arrow keys do the same.

The page redraws when someone saves the pipeline, one of its wrappers
or a pipeline it calls while it is open. With the pipeline open in your
editor, the flow follows your draft as you work: a step you add, remove
or change there shows at once, on the page and in a Workbench flow tab
while it is shown (a tab shown again reads everything afresh).

## Pipeline tests

A **pipeline test** keeps one recorded request with everything the
pipelines needed to answer it: the request as the client sent it, the
upstream's answer as the upstream sent it, and the answer of every call a
Request step made. It also keeps what the pipelines did with them: what
went upstream, what the client got, which pipeline answered or forwarded,
and the store writes. Those are its expectations. Running the test replays
the request through the pipelines in the proxy itself, with the recorded
answers standing in for the upstream and the calls, and compares what
happens with the expectations. Nothing is sent and nothing is recorded,
and the tenant's stores are left as they were.

### Saving a test

Open an exchange a pipeline ran on, on the monitor's
[**HTTP**](app:/monitor?monitor_tab=http) tab or on
[**Search**](app:/search?search_type=http), and pick **Save as pipeline
test** in its **Actions** menu. The item is offered to tenant admins and
test admins, and only on an exchange at least one pipeline applied to.
The test belongs to a pipeline. When one pipeline ran on the exchange it
is saved at once; when several did (a wrapper and the endpoint inside it,
say), a dialog lists them and the innermost, the one that made the
response, is preselected. A notice names the pipeline and links to its
editor.

The editor's preview offers the same button in its header, beside
**View Exchange**: the test then belongs to the pipeline being edited.

Saving runs the test once, on the saved pipelines, and takes that run as
the expectations rather than the live recording. Saving is refused, with
the reason, for an exchange that did not complete, one without a final
status, one whose upstream or call body was cut short, or one the saved
pipelines no longer apply to.

A header the recording stored as `[REDACTED]` stays that way in the
test. When a step reads it (a condition, a Script, any step whose outcome
changes with its value), the test shows a warning naming the header: the
test runs on the placeholder, not on the value the client sent.

### From live traffic

A client can save pipeline tests as it runs, with the test control
headers a mock is captured with ([Creating tests with
headers](tests.md#creating-tests-with-headers)):
`ALTERNERA-PROXY-TEST-CREATE: pipeline` beside a `ALTERNERA-PROXY-TEST-ID`,
alone or in a list with `mock` and `spy`. The
same proxy-user opt-in and tenant switches apply, and so do the
`-INCLUDE-URL`, `-EXCLUDE-URL` and `-MAX-DEPTH` filters.

The test is saved as **Save as pipeline test** saves one, with the
innermost pipeline that applied as its owner, the test id as its capture
id (not as a header of its input) and any other `ALTERNERA-PROXY-*` header
as a label. Only the request
that enters the pipelines needs the header: the calls its Request steps
make become the test's stubs. A request no pipeline applied to saves
nothing, and one that already has a test with the same owner, capture id
and input is not saved twice, so a run can be repeated.

When a pipeline answered the request itself, without the upstream, only
the pipeline test is saved: a `mock` or `spy` in the same header is left
alone, since no upstream answer was recorded to build one from.

`ALTERNERA-PROXY-TEST-UPDATE: pipeline` refreshes the tests saved with
that test id for the same request (the same owner, and the same method,
URL, headers and body): their recorded answers become the new
exchange's, and the new outcome becomes their expectations, at once. A
request that has changed matches none of them and updates nothing; send
it with CREATE to save it as a new test. `ALTERNERA-PROXY-TEST-DELETE: pipeline` removes
every pipeline test saved with that test id.

### Running tests in the editor

The **Tests** button in the editor's heading, beside **History**, opens
the **Tests** panel under the editor. It lists the pipeline's tests by
name, with the method and path of the request. **Run all** runs every
enabled test, and a test's **Run** runs that one. Both test the pipeline
as it stands in the editor, saved or not, among the tenant's other
pipelines as saved; a run of the draft is not stored.

Each test shows its outcome in words:

- **Passed**: every expectation held.
- **Failed**: at least one did not. A table lists each one that failed,
  with what the test expected, what the run produced and why they differ.
  For a JSON body it also names the paths at which the two differ.
- **Stopped matching**: the request no longer matches the pipeline, so it
  never ran. The panel names the condition that does not hold, or the
  host pattern.
- **Answered by another pipeline**: a pipeline earlier in the cascade
  answered before this one ran. The panel names it and the step.
- **Pipeline disabled**: the test did not run. This counts as neither a
  pass nor a failure.
- **Error**: the run could not complete, for instance because a step
  made a call the test has no recorded answer for.

A pass is blue and a failure orange, and each pill also says its outcome.

### Auto-test

The **Auto-test** switch in the panel's heading runs every enabled test
on the draft again after each change, half a second after the last one,
so a run waits while you type. Turning it on runs them at once. While it
is on, the **Tests** button in the editor's heading carries a badge, even
with the panel closed: the number of passing tests with a tick, the
number failing, or **running…**. Like **Run all**, auto-test tests the
draft and stores nothing. The switch is off whenever the editor opens.

### Accept new result

When a test fails because the pipeline was changed on purpose, **Accept
new result** makes the run's result the test's expectations, and the
test runs again. The result is that of the pipeline as it stands in the
editor, saved or not: accept it from a draft you then discard, and the
test fails against the saved pipeline. A test the panel has not run yet
has no result to accept. Tenant admins and test admins can accept a result and
delete a test (the trash button); every member who can open the editor
can run them.

### Editing and writing tests

With the [Workbench](getting-started.md#the-workbench) on, a test's
fields can be edited, and a test written by hand, in a Workbench tab of
their own. In the **Tests** panel, the pencil on a test's row opens it,
and **New test** beside **Run all** opens a new test of the pipeline: a
GET of the pipeline's host, an upstream answer of 200 and an answer for
each call its Request steps make. Both are offered to tenant admins and
test admins.

The tab's heading holds the test's name, the pipeline it belongs to
(which opens that pipeline's editor as a tab), the **Enabled** switch
and the labels, each a chip with its × and **+ label** to add one. The
tabs below hold the rest of the test:

- **Request**: the method, URL, headers and body the test sends.
- **Answers**: the upstream's answer and each call's: status, headers and
  body. A call answer names its step, which call of that step it answers,
  and the method and URL the step calls. **+ Add call answer** adds one
  for a Request step of the pipeline, as its next call; an answer
  recorded as binary or into a file is kept as recorded and cannot be
  edited here.
- **Store seed**: the store entries the run starts with: the store, the
  key, the value as JSON, how long ago it was written and its TTL.
- **Expectations**: the assertions, as the Tests page's editor builds
  them. A step's assertions (Called, Outcome, Step result) are written
  on the flow, in [Tests in the flow](#tests-in-the-flow); here they are
  listed and kept on save.
- **Ignore**: the header names and the JSON body paths every comparison
  leaves out.

**Run** runs the test as it stands in the tab, unsaved, against the
saved pipelines; when the pipeline's own editor is open beside it in the
Workbench with unsaved changes, against that draft instead. The **Last
run** panel says which, gives the outcome in words with how many
assertions held, and lists each one that failed with what was expected
and what came. On a failing header, **Ignore this header** adds it to the
**Ignore** tab; on a failing JSON body, **Ignore** adds the path at which
the two differ. **Take result as expectations** makes what the last run
did the test's expectations.

**Save** stores the test. A test needs expectations to be saved: run it,
then take its result. When someone else saved the test after the tab
read it, Save is refused, and the tab keeps your changes. **Discard**
goes back to the test as it was read, and closing a tab with unsaved
changes asks first.

A member who may not change tests, or who sees recorded values masked,
sees the test read-only, its recorded values masked, without **Run** or
**Save**. Changes in the tab are not kept across a reload of the page.

### Reviewing failures

**Review failures** walks the failing tests one by one, as the Tests
page's failure review does. It starts from the **Tests** panel (this
pipeline's tests), from beside **Run all tests** on the Pipelines page
(every test), or from a tree node's actions (the tests under that node).
It takes the tests whose latest stored run failed, and it is offered to
tenant admins and test admins.

Opening the review first runs the tests in its scope on the saved pipelines
and stores the run, so it finds what fails now, up to 50 tests; above that
it goes by the latest stored run. Closing it from a flow returns to that flow.
It is laid out as the Tests page's **Review Changes**, one page per step that
failed and the response on the last: **Next** and **Previous** go through a
test's pages before moving to another test. A page shows **Headers Changed**,
**Body Changed** and whatever else failed, a spy under the name of its step
(**Output of transform-1 · Transform changed**). **Review N failures** sits
right after the flow's tabs on any tab, unless the draft has unsaved changes,
and closing the review brings you back to that tab. As on the Tests page, what you
handled stays on the page, greyed out and marked **Updated** or **Covered by
ignore rules**. **Accept** on a header,
**Update test headers**, **Update test body** and a section's own **Accept**
take the new value for those expectations only; **Update test with all
changes** takes the test's whole new result.
Each test is run again as it opens, and the review shows that run: its outcome and the expectations that failed, with
the **Diff** of expected against actual. A test that passes now says so. For a
test that still fails:

- **Accept new result** makes this run's result the test's expectations.
- **Ignore this field** leaves one field out of the comparison from now
  on: a header, or a field of a JSON body. A header or a body field can
  be ignored in this test; a tenant admin can also ignore a body field in
  every test of the tenant, mocks included, as the Tests page's failure
  review does.
- **Next** leaves it failing.

After a verdict the pipeline's tests run again and the run is stored, so
the badges on the Pipelines page follow. A field ignored in every test
changes other pipelines' tests too; their badges follow at their next
run. When someone else changed the
test after it opened, the verdict is refused with their name, and the
test opens again as it now stands. When the test's pipeline was saved
after the run you are looking at, **Accept new result** is refused too:
that result is not what the pipeline does now, so the test runs again on
the saved pipeline and you decide on that run. A verdict in the review
open in another tab, yours or someone else's, opens the test again in
this one. Others in the same review show as chips in its heading, with
the test each one is on.

### Stale answers

A test's recorded answers, the upstream's and those of the calls its
Request steps made, age as the upstream changes. **Check staleness** on a
test in the **Tests** panel compares them with the traffic recorded
since, the way a mock is checked ([Test staleness](staleness.md)): the
same request (method, host, path, query and, for POST, PUT and PATCH, the
body), from the last day by default. The upstream's answer is compared as
the upstream sent it, before the pipelines' response steps changed it.
Where staleness scanning is licensed, the scheduled scan checks the tests
on its own as well.

A test with a changed answer gets an **Update** badge in the panel, and
its pipeline and tree group show how many tests have one. **Review N
updates** (in the panel, beside **Review failures** on the Pipelines page,
or in a tree node's actions) walks them one by one, with the change in
the status, the headers and the body:

- **Update the saved answer** makes the new answer the test's recorded
  one, and the test runs again. When its outcome changed, it shows in
  **Review failures**, where **Accept new result** takes it.
- **Ignore this field** leaves a header or a field of a JSON body out
  from now on, in this test or (a body field) in every test of the
  tenant; the update goes away when the rule covers all of it.
- **Dismiss** leaves the answer as it is.

### Stored runs

A run of the saved pipelines is stored: when it ran, who started it, what
it covered, and per test the outcome and the version of the owning
pipeline it ran against. Three buttons start one, and every member who
can open the editor can press them, since a run changes nothing but its
own record:

- **Run all tests**, at the top of the [Pipelines page](app:/pipelines),
  runs the enabled tests of every pipeline.
- **Run tests**, the badge-shaped button among a group's buttons in the
  list's [tree](#grouping-and-filtering-the-list), runs the tests of the
  pipelines in that group: every pipeline carrying the group's key and
  value, and those of the groups above it, and of the page's label chips.
  A group gathered under **(no key)** stands for the pipelines without
  that key. A pipeline under several groups runs once per run.
- **Run and save**, in the editor's **Tests** panel, runs the tests of
  the pipeline being edited.

All three test the pipelines as saved, never the editor's draft. A toast
reports the outcome when the run is done. Stored runs are removed after
the tenant's retention for test executions.

Each pipeline in the list, in the tree and the table, shows how its
enabled tests fared in their latest stored run: **3 passed** in blue,
**1 failed** in orange (a test that stopped matching or was answered by
another pipeline counts as failed), **1 error**, and **2 not run** for
tests no stored run has covered yet. A pipeline without enabled tests
shows nothing. A disabled pipeline's tests show as **pipeline disabled**
and count as neither a pass nor a failure. A tree group shows how many
tests fail in the pipelines under it, as **2 failing**; errors count
among them. The list follows every stored run as it finishes, wherever it
was started.

In the editor's **Tests** panel each test shows its latest stored result
under **saved**, beside the draft's result under **draft**, and a line
above the tests sums both up: **Saved: 3 passing · Draft: 1 failing**.

On the flow's **Tests** tab a test shows the run on screen; **Last stored run**
appears only until a run has finished there. **Review failures** appears while
a test fails, there or, before any run there, in its latest stored run.

Saving a pipeline runs and stores its enabled tests, up to 50 of them. When one
fails the **Tests** tab counts it, as **1 failing**, and **Review failures**
turns red and says how many, here and on the Pipelines page.

### A test's history

A test's **History** in the **Tests** panel lists its last 20 stored
results, newest first: when the run happened, its outcome, and the
version of the pipeline it ran against, as **version 13, saved** with
the time that version was saved. Reading down the list shows where a test
went from passing to failing, and with which saved change. A run of a
pipeline that had no saved version yet reads **unsaved version**. Runs
of the draft are not in the history.

Where version history is licensed, a row also names who saved that
version, and **Changes** opens it in the editor's **History** panel with
its changes unfolded. Only a version among the panel's loaded pages
unfolds; the panel shows the 20 latest, and **Load more...** reaches
older ones.

### Schedules [pro]

A schedule runs a pipeline's tests, or those of a tree group, unattended,
as a stored run. It is a cron expression read in UTC (minute, hour, day
of month, month, day of week): `0 * * * *` runs hourly, `*/15 * * * *`
every 15 minutes, `0 6 * * 1-5` at 06:00 on weekdays. The proxy checks
the schedules once a minute and starts each one whose expression matches
that minute. A scheduled run is stored like any other, with the schedule
as what started it, and the list and the editor follow it as they follow
a run started by hand.

- In the editor's **Tests** panel, **Set schedule** gives the pipeline
  being edited a schedule; the panel then shows its expression, whether
  it is enabled or paused, and when it last ran, with **Edit schedule**
  and **Remove**. A pipeline must be saved before it can take one.
- On the [Pipelines page](app:/pipelines), **Schedule tests…**, the clock
  among a group's buttons in the list's
  [tree](#grouping-and-filtering-the-list), opens the group's schedule. It
  runs what that group's **Run tests** runs, without the page's label
  chips: the schedule belongs to the group, whatever the page filters
  on. A group with a schedule shows a clock beside its count, grey while
  the schedule is paused; pointing at it shows the expression.

The **Enabled** switch in the form pauses a schedule without removing
it. An expression the proxy cannot read is refused with the reason, and
nothing is saved. Tenant admins and test admins set, change and remove
schedules; every other member sees them read-only.

Scheduled runs are gated by licensing. Without it a schedule can still be
set and is kept, and the form says so, but the proxy does not run it
until licensing covers scheduled pipeline tests. Running tests by hand
stays free.

### Over the API and MCP

Everything above works from a program as well, under
`/tenants/:tenant_id/pipeline-tests` on the [API](api.md) and as MCP
tools ([Using MCP](mcp.md)): list and read tests, save one from an
exchange, change or delete one, run tests on the saved pipelines (the run
is stored, started by the API; the answer waits for it, so a run takes at
most 100 tests: run a pipeline or a label at a time) or on a draft given
in the request (not stored), read the stored runs under `…/pipeline-test-runs` and a test's
history, and take the review's actions: accept a new result, ignore a
field, check for stale answers and update, ignore or dismiss what that
finds. Schedules are under `…/pipeline-test-schedules`. The roles are the
editor's, and recorded values come back masked as the monitor shows them
to you. Each MCP tool's description names the route it equals; both are
listed in the [MCP tools](reference-mcp-tools.md) and [JSON:API
routes](reference-json-api.md) reference.

## Executions

The [**Executions**](app:/pipelines?pipelines_tab=executions) tab lists
one row per pipeline that matched a request, with the outcome of each of
its steps. In interpreted mode every match is recorded, written in the
background after the request has gone on; a compiled version records
them only when compiled with **Record pipeline executions**.

### Checking that a pipeline fired

Find the request on the monitor's
[HTTP](app:/monitor?monitor_tab=http) tab: its badge in the
**Pipelines** column says whether pipelines acted on it and opens its
executions in a [Workbench](getting-started.md#the-workbench) tab, one per pipeline in the order they ran; here,
**Exchange ID** filters to the same rows.
No row for a request you
expected to match means the host pattern or a condition did not hold,
the pipeline is disabled, or — on a compiled tenant — the active version
predates the pipeline or was compiled without **Record pipeline
executions**.

| Column      | Meaning                                                      |
|-------------|--------------------------------------------------------------|
| Timestamp, Host, Method, Path | From the original request                  |
| Pipeline    | Its name; a pipeline deleted since shows the name it last had, marked **(deleted)** |
| Status      | **Success**, or **Failed** with the error in the tooltip     |
| Mode        | Interpreted, or compiled with the version number             |
| Engine time | The whole evaluation's time, repeated on every row of a cascade |
| Reductions  | The work this pipeline's own steps did, every phase's ([step outcomes](#step-outcomes)) |

Filters: **Pipeline Name** (a substring of the pipeline's current name),
**Host** and **Path** (both a substring of the full original URL),
**Exchange ID** (exact), **Status** (All, Success, Error) and **Time
Range**, from **Last 5 minutes** to **Last 7 days** plus **Custom
Range**; the default is **Last 1 hour**. In the three text filters a `|`
separates alternatives. Rows arrive live, twenty per page; **Pause**
freezes the window and counts what arrives as **N pending**, **Resume**
reloads. A banner offers **Go to Page 1** when new rows land while you
are on a later page. The filters, time range, expanded rows and page are
kept in the URL; a page past the end opens the last one, and a filter
change returns to page 1. With text filters set, the scan is capped to
the most recent rows and a notice names the cap and points to
[Search](app:/search) for older history; a query that takes longer than
five seconds is abandoned with a message.

An expanded row shows one pipeline's execution. On the left are the pipeline's **Steps** with each step's
outcome, then the match **Status** (**Conditions Matched** or **No
Match**), **Result**, when it ran, the method, the **Evaluation Mode**
badge, **Total Pipeline Engine Time** against **Pipeline Evaluation
Time**, **Step Reductions** (the reductions of the pipeline's steps, every
phase's), the execution, exchange and request IDs with copy buttons, the
pipeline's priority, name and description, and any **Execution Error**.
On the right, **Changes on this exchange** shows the request and the
response before and after the pipelines, as recorded and masked, for
every pipeline that ran on the exchange
([what the pipelines changed](recording.md#what-the-pipelines-changed));
on narrower screens it sits below. It is read when the row opens; an
exchange that retention has removed says so, and an execution recorded
without an exchange shows no changes. **View Exchange** opens the
exchange in [search](search.md#simple-search) and **View pipeline** opens
the pipeline's flow on that exchange ([**Linked exchange**](#previewing-against-the-recorded-exchange)
in the preview).
A pipeline that has since been deleted shows as `Pipeline 1234abcd...`.
The same details open from the monitor's
[HTTP](app:/monitor?monitor_tab=http) tab and from Search.

### Step outcomes

**Steps** lists each step with its side, its [step id](#step-ids),
its plugin and its outcome, nested as the steps are in choices and
tries, the `summary.steps` the execution recorded; an execution recorded before steps
had ids, or by a compiled version compiled before then, shows the
plugin alone. An execution does not record step descriptions. The
outcomes:

| Outcome       | Meaning |
|---------------|---------|
| `applied`     | The plugin ran. Below it, what it recorded: a Rewrite step its **transformations**, a Configuration step its **overrides** |
| `unlicensed`  | The plugin's gate is not licensed; the step did not run |
| `unavailable` | The plugin is not installed, or the stored settings could not be prepared; the error is shown |
| `failed`      | The step failed; its error type and message are shown. Under **On failure: Go on** the exchange carried on without it, otherwise [the error was handled or the exchange failed closed](#when-a-step-fails) |
| `branched`    | A choice; the branch it took (its number, `otherwise`, or none) |
| `caught`      | A try's catch ran for a failure in it |
| `called`      | A Call pipeline step; the called pipeline's step outcomes are listed under it |
| `responded`   | A Respond step answered the exchange |
| `skipped`     | The step had nothing to do in that phase, or a body phase skipped the body, with the reason |
| `streamed`    | The step changed the body as it passed, without holding it ([streaming](#streaming-the-body)); it shows the bytes it took and gave |
| `disabled`    | The step is [disabled](#disabling-a-step); it did not run |

Each step that ran shows the time it took in each phase it ran in. The
pipelines a step called are not in its time: a Call step shows none,
and the steps it called show theirs. A streamed step's time is what it
spent on the body as it passed, not the time the body took to arrive.

Beside its time each step shows its **reductions** (`12.3k red`; the
tooltip has the exact count): how much work the proxy did for it, as the
Erlang VM counts it. Unlike a time, the count does not grow when the
machine is busy with other work, so it is the figure to compare when
you change a step or the proxy. It is counted the way the time is: a
Call step shows none, a streamed step counts its work on the whole body,
and a Script step includes the separate process its script runs in.
Executions recorded before the count existed show none.

A step that also changed the response head shows that outcome on a
**Response** line beneath it; a failed response step marks the execution
as failed with its error, unless the request already did. A step that
wrote [variables](#sources-targets-and-variables) lists them on a
**Variables** line, as they stood after its last phase, masked as headers
of those names are; one the tenant redacts was recorded redacted.

A long value shows its first 300 characters and **Show more**. A JSON or
XML value, also one the record cut, folds under its name, kind and size
and opens in the body viewer the monitor uses, formatted and coloured; a
cut one says how much the record kept. A set of headers (a Request
step's `headers` output, a variable written from response headers)
opens as a header list, masked as the tenant masks headers. A Request
step lists each call it made on a line of its own: method, URL, status,
time and a link to the call's exchange. A Call pipeline step names the
pipeline it called, with **Pipeline** to open it while it still exists.

For a pipeline with body transformations, the list also says per side
whether they were **applied**, **streamed**, left the body **unchanged**
or were **skipped** (with the reason), and names any action that was
skipped. A
body step's own line shows what its plugin recorded: a skipped step its
reason (`not_json`, `no_result`).
The bodies themselves, as sent and after the pipelines, are under
**Changes on this exchange**.

When a pipeline answered the exchange or an error stopped it, the
execution says so above the steps: **Answered by** with the pipeline and
the step that answered, the **Error** with its type, message and the
step it came from, and **Handled by** with the pipeline whose On error
ran.

## A pipeline as the engine sees it

In the default *interpreted* mode the engine keeps each tenant's enabled
pipelines in an in-memory cache, with every step's settings prepared by
its plugin once, and walks them in priority order for every request
whose host matches at least one host pattern; a [Call pipeline](#the-call-pipeline-plugin)
step finds the pipeline it calls in the same cache. Saving, enabling,
disabling or deleting a pipeline clears the cache, so a change applies
to the next request without a restart.

Compiling pipelines and activating a version are gated by the
`compiled_pipelines` licensing feature; without it the compile controls
are not shown and a tenant runs on the interpreted matcher, which is the
default and needs no configuration. A version that was active when a
licence lapsed keeps serving, and the
[compilation bar](#after-a-licence-lapse) stays for as long as that
version is active, reduced to switching back to interpreted. The rest of
this section describes what compilation adds.

With compiled pipelines the same pipelines become one Elixir module per
version, named `AlterneraProxy.CompiledPipelines.Tenant<id>_v<N>` (the
tenant id without hyphens). Each pipeline is a function clause whose head
carries what can be proved before any code runs — an exact host, an
explicit port, a path equality or prefix, a single method, and header or
query equality with a concrete value — and the runtime turns those heads
into a decision tree, so matching costs about the same whether the first
pipeline or the last one fires. Everything else — wildcard and regex
hosts, Contains and Regex operators, client IP, protocol, a header or
parameter presence check, a negated condition — is checked in the clause
body by the same code the interpreted matcher runs, so both modes agree
by construction. Each step's prepared settings are written into the
module, and its plugin runs them as it does when interpreted. A
**Continue** cascade is compiled too: a matched pipeline's steps run and
the remaining pipelines are matched against the transformed request. A
pipeline a compiled pipeline calls runs interpreted, from the cache,
which a call fills when it is empty.

## Compilation status [pro]

With the `compiled_pipelines` feature licensed, a tenant admin or super
admin sees a compilation bar above the
[list](app:/pipelines?pipelines_tab=pipelines); other members do not see
it at all. **Compile Pipelines** is disabled while a compile is running
or while the tenant has no enabled pipeline. It opens **Compilation
Options**: **Version Name** (optional), **Record pipeline executions**
(on by default; write Executions rows), **Record HTTP exchanges** (on by
default; shown as the **Recording** badge, while the streaming forwarders
record according to the tenant's recording settings regardless) and
**Enable debug mode** (off by default; it adds two log lines and nothing
else).

### Compiling a version

Compiling takes the tenant's enabled pipelines and stores a new version
with its bytecode and source. Nothing changes for live traffic yet: a
fresh version is inert until it is activated, so compiling is always safe
to do on a running tenant. A compile is given sixty seconds, and one
tenant compiles one version at a time ("Compilation already in
progress").

### Selecting a version

The version picker lists the newest versions up to the tenant's
`compiled_versions_to_keep` (200 by default), always including the active
one, plus **None (Use Interpreted)**, which returns the tenant to the
interpreted matcher. Selecting one does not switch to it — **Activate**
does. **Source** downloads the generated Elixir for the selected version
as `pipelines_<tenant>_v<N>.ex` (the first eight characters of the
tenant id), and the bin deletes it; deleting the active version switches
the tenant to interpreted first. The cleanup worker prunes versions
beyond the retention count but never the active one or one pinned to a
proxy user. Activating is how you roll back too: pick the previous
version and activate it.

Through MCP, `compile_pipelines` compiles, `activate_compiled_pipelines`
with a version activates it and with a null version returns to
interpreted, `deactivate_compiled_pipelines` returns to interpreted, and
`get_pipelines_compilation_status` lists the versions.

### After a licence lapse

Nothing on the proxy path checks the licence, so a version that was
active keeps serving. While a version is active the bar stays, with a
notice in place of **Compile Pipelines**, **Source** and the bin:
**Activate** appears only with **None (Use Interpreted)** selected. Once
None is active the bar is gone; stored versions are kept for when the
licence comes back. Activating or deleting a version is refused with
"Compiled pipelines are not covered by the current licence. Only None
(Use Interpreted) can be activated." The MCP tools follow the same rule:
`deactivate_compiled_pipelines` and `activate_compiled_pipelines` with a
null version stay open, `compile_pipelines` and
`activate_compiled_pipelines` with a version number do not.

Badges describe the selected version: **Active**, **Metrics** (pipeline
executions recorded), **Recording**, **Debug** or **No Recording**. Two
warnings show whichever version is selected: **Last compile failed**
(hover for the error; the **Last compiled** time keeps showing the last
success) and **Pipelines changed**, meaning a pipeline was saved or
deleted after the active version was compiled — that version keeps
serving the old pipelines until you recompile. Without an active version
the badge does not appear: interpreted matching uses every pipeline as
soon as it is saved, so there is nothing to recompile. The badge appears
as soon as a pipeline changes, including a change made in another
browser tab, over the API or through an import, without reloading the
page. On a multi-instance installation another node picks up an
activation within five minutes, through its own cache, rather than at
once.

**Recompile needed** appears beside them when the active version was
compiled under an older version of the matching rules, which an upgrade
can bring. The proxy does not run such a version: requests are matched
interpreted, under the current rules, until you compile and activate a
new version. Hover the badge for the two rule versions.

Which version a given client gets can also be pinned per proxy user — see
[Pinning a version to one proxy user](members-and-proxy-users.md#pinning-a-version-to-one-proxy-user).
