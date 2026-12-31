---
title: Specs
section: Tenant administration
order: 39
summary: Keep a living specification of what happens today for each thing that flows between your systems, as plain sentences under features, and see which of them pipeline tests prove.
verified: "0.9.0"
---

A **spec** is the living specification of what something does today: a
name, a summary of a sentence or two, and its **scenarios**, each one
plain sentence about one thing it does. **Features** hold the scenarios
that belong together, such as **Create a quotation**. A
scenario is linked to the pipeline tests that prove it, so the spec also
says how much of it is shown to hold right now.

[**Specs**](app:/specs) in the sidebar (**G W**) opens the list.
The section has three tabs: **Specs**, [**Requests**](app:/work) and
[**Tasks**](app:/work?list=tasks), each with a count (see
[Requests](requests.md) and [Building a request and tasks](work.md)).
Specs are part of every installation.

A spec is written and kept up to date by hand, or by the
[assistant](assistant.md) and the [MCP tools](mcp.md). A
[request](requests.md) that names a spec writes what it changed in the
landscape, and the scenarios it adds, rewords and removes, into the spec
when it is built; until then the spec lists it
under [Open requests](#open-requests).

## Naming a spec

A spec is named for what flows, never for the systems: **Sales
quotations**, **Customer master data**, **Text translation**. Systems
join and leave over the years, and the name should still be right when
they do. The systems that take part are linked to the spec instead, each
with its role. Two specs of a tenant cannot have the same name, whatever
its upper and lower case.

## The list

Each spec in the list shows its name, its summary, the systems that take
part with their roles, how many scenarios it has, how many of them are
**proven** and how many are **not proven**, and how many pipelines carry
it out. Hover over **not proven** to see what stands behind the number:
scenarios that are failing, not run, without a test or with a question.

**Search** finds a spec by the words of its name, its summary, its
systems and their roles, and the sentences of its scenarios; a spec is
kept when it holds every word typed. The search stays in the page's
address.

The sidebar has quick filters under the section's tabs: **All specs**,
**Failing** (a scenario's test fails) and **Not proven** (a scenario is
not proven, for whatever reason, so the failing ones too). Each says how
many specs it leaves of those the search finds, and is kept in the
address. One with nothing to show is dimmed.

**New spec** asks for the name, the summary and the features, one on each
line. Features can be added later. The new spec opens on **Features** in
Edit mode, ready for its scenarios; its systems are added on
**Landscape**.

## A spec's page

A spec's page is laid out as a [request's page](requests.md) is. Under
the name and the summary, the sidebar holds the page's sections:
**Landscape**, **Features**, **Open requests**, **Migrations** when the
tenant has them, and **History**. The section itself fills the middle, and
a column on the right holds the facts about the spec. On a narrow window
the column moves under the section. The page's
address keeps the section, so a link or a reload opens the same one.

The column on the right is the same in every section, and nothing in it
is changed there. On **Landscape**, what you select in the picture is
shown above it (see [Landscape](#landscape)).

- **Changes on the way** shows only while a request that changes the
  spec is not built yet: how many there are, each by its title, linked
  to the request, with its status and what it does to the scenarios
  ("Adds 4 scenarios, rewords 1"), and **See them all**, which opens
  [Open requests](#open-requests).
- **Proof** says how many scenarios are proven, as a number and as a
  bar. When some are not, it says how many, counts them by reason
  (**Failing**, **Test not run**, **No test yet**, **Has a question**),
  and the **Show only those** switch opens **Features** with just them.
- **Takes part** lists the systems, each linked to the
  [system's page](systems.md) with its role under it. A system linked
  without a role says **Takes part**.
- **Built with** lists the pipelines and API definitions that carry the
  spec out, each a link.
- **Last changed** says when the spec itself was last changed.

Something that was linked and has since been deleted stays under the
name it had, marked **(removed)**, until it is unlinked.

## Landscape

The page opens on **Landscape**, counted by the systems that take part.
A spec also holds its landscape, as a [request](requests.md) does: the
flows between the systems it links to, each with where it starts, where
it goes, a system in between that it passes and the pipeline that runs
it, and the data that moves. A system takes part in one of six roles,
and the role is what places it in the picture.

**The picture** is drawn from that, never by hand. When the spec has
flows, the systems that send are on the left, the flows inside
Alternera, the systems they go to on the right, with the lines between
them. A flow that names no pipeline is drawn as a still, dashed
line, one that names a pipeline as a line that moves slowly; the table under the picture says how far each has come. When the spec has no flows yet, the systems are boxes, the
linked pipelines sit inside Alternera, and there are no lines, because
nothing says which systems a pipeline connects.

A click on a box or a flow in the picture selects it, as on a
[request](requests.md): what it connects to stays lit and the rest is
dimmed, and a panel at the top of the right-hand column says what it
is. For a system that is its role and the spec's flows it takes part
in, under **Sends**, **Receives** and **Passes through it**, with
**Open** to go to the system; for a flow, when it starts, its path and
its pipeline. A system that has since been deleted has no **Open**: the
panel says it has been removed. In the picture without flows a linked pipeline is selected
the same way, and the panel opens the pipeline. Click it again, press
Escape or close the panel to let go.

Under the picture, in a request's order:

- **Systems in this spec** has a card for each system: its name, linked
  to the [system's page](systems.md), its role, its kind and lifecycle,
  where it is reached and who owns it.
- **What happens, flow by flow** lists each flow: when it starts, its
  name with [how far it has come](#how-far-a-flow-has-come), its path in
  words and its pipeline. Click a flow's name to see each part of its path.
- **Data that moves** lists what moves, from where to where, how
  sensitive it is and a note.
- **Built with** is the table of the pipelines and API definitions.

When reading, the flows and the data show only when the spec has any.
All four are changed in Edit mode (see
[Editing a spec](#editing-a-spec)).

## Features

**Features**, counted by its scenarios, holds the features. While it
is open, the menu lists the features under it, each with how many of its
scenarios are proven, such as **3 of 4**; click one to jump to it.

Each feature is a heading that says the same count, over its scenarios as
lines. A proven scenario has a check before its sentence and nothing
more. One that is not proven has a mark of its own and says why after
the sentence: **Failing**, **Test not run**, **No test yet** or **Has a
question**. An open question shows under its line. Click a scenario to
open it in place:

- **Given**, **When** and **Then** are the precise form behind the
  sentence: what holds before, what happens, what must hold after. A
  second and later line of Given or Then reads **And**. All three are
  optional; the sentence alone is a scenario.
- **Open question** is what must be answered before the scenario can be
  built or trusted. A scenario has at most one.
- **Tests that prove it** lists the linked pipeline tests with their
  pipeline, the latest outcome and when it ran. A test whose outcome is
  **Cannot run** did not get to its end: the line under it says what is
  missing, such as a recorded answer for a call. A test's name opens it on
  its pipeline's **Tests** tab; see [Pipeline tests](pipeline-tests.md).

**History**, in the menu and beside the name, shows what changed on the
spec (see [History](#history)). **Request a change**, beside it when you
are not editing, starts a [request](requests.md) that names this spec,
for anyone who reads it: the request begins with the spec's landscape,
and what it changes there and in the scenarios (the request's
[Features](requests.md#features)) lands in the spec when it is built.

## How far a flow has come

Naming a pipeline on a flow does not say that it works, so a flow of a
spec or a [request](requests.md) says what has been shown:

| The flow says      | When                                                                                       |
| ------------------ | ------------------------------------------------------------------------------------------ |
| **Not built**      | It names no pipeline.                                                                      |
| **Pipeline named** | It names one, and nothing below holds. The line under it says how many of its tests pass.  |
| **Being built**    | A request that is open holds a draft of the pipeline. The line under it links the request. |
| **Built**          | The pipeline has enabled tests and they all pass, or a request for it was marked as built. |

A built pipeline that is being changed stays **Built**: what runs is what
was proven.

## Proof

A scenario's proof is worked out from its question and the latest stored
result of each test linked to it. It is never set by hand.

| The scenario says            | When                                                                 |
| ---------------------------- | -------------------------------------------------------------------- |
| **Has a question**           | The scenario has an open question. This wins over everything below.  |
| **Failing**                  | The latest result of a linked test is a failure.                     |
| **Test cannot run**          | None failed, but a linked test could not run, so nothing is known.   |
| A check, nothing more        | At least one linked test, and the latest result of each passed.      |
| **Test not run**             | Linked tests, none failed, and at least one has never run.           |
| **No test yet**              | No linked test that counts.                                          |

A test that cannot run says nothing about the pipeline. Put the test
right: open it and give it the answer it lacks.

A test can be linked from its own side too, under
[**Proves**](pipeline-tests.md#what-a-test-proves).

An opened scenario says the same in full, such as **Proven by 2 tests**.

Only enabled tests count. A disabled test stays in the list, marked
**Disabled**, and proves nothing and fails nothing.

## Editing a spec

Every member of the tenant reads specs. A tenant admin or a developer
edits them, the same two roles that write pipeline tests; a log viewer
has no **Edit** button.

**Edit**, beside the name, turns the page into its editing form, and
**Done** turns it back. The page's address keeps the mode, so a reload
stays where you were, in the same section. Only while editing are the name and the summary
changed where they stand (click them), and only then do the buttons
below show. Three things are at hand without it, on an opened scenario:
**Link a test**, **Ask a question** and **Edit** for that scenario.

- **Features.** In **Features**, **Add a feature** is under the last
  feature. The buttons
  beside a feature's name add a scenario to it, rename it, move it up or
  down and remove it. A feature is removed only when it has no scenarios:
  move or remove them first, and the page says so when you try. On a
  narrow page a feature's buttons fold into an **Actions** menu.
- **Scenarios.** **Add a scenario** and, on an open scenario, **Edit**
  show the whole scenario in one form: the sentence, the feature it sits
  in, **Given** and **Then** as lines of their own (**Add a line** adds
  one, the × beside a line removes it), **When**, and the open question.
  Only the sentence is needed. Picking another feature moves the scenario
  there, last; emptying the question clears it. The form is saved as a
  whole: when something in it is refused, nothing of it is saved. While
  editing, the buttons at the end of a scenario's line open that form,
  move the scenario up or down within its feature, and remove it.
- **Questions.** **Ask a question** on an open scenario is a shortcut to
  the same question, **Change the question** rewrites it, and **It is
  answered** clears it.
- **Systems.** While editing, **Add a system** under the cards of
  **Landscape** opens the form a request has for a system: type part of the name of
  one of the [systems](systems.md) the spec does not have yet and choose
  it from the suggestions, and pick its role,
  one of the six a request's systems have (**Sends**, **Receives**,
  **Sends and receives**, **Looked up**, **In between** or **Takes
  part**). The name is matched whole, in any case; when two systems
  share it the form says so and adds neither, so give one of them
  another name on [**Systems**](app:/systems) first. The pencil on a
  system's card opens the same form to change
  the role, and the bin takes the system off the spec, after a question
  that says which flows and data rows go with it. The column on the
  right stays as it is.
- **Pipelines and API definitions.** While editing, the **Built with**
  table gets its buttons. **Link a pipeline** and **Link an API
  definition** ask which: type part of the name and pick it from the
  suggestions; only what is not linked yet is offered. A pipeline can be
  linked to several specs.
- **Flows.** On **Landscape**, **Add a flow** under the flows and the
  pencil on a flow open the dialog a request has for a flow: its name, what sets it off,
  what it does, where it starts (a system, Alternera itself, or no known
  caller) and where it goes, a system in between that it comes through
  or goes through, and its pipeline, found by typing its name. A flow
  can name only systems the spec has, so add the system first. The
  bin removes the flow, after a question.
- **Data.** **Add a row** under the data and the pencil on a row open the dialog for a
  row of data that moves; the bin removes it, after a question.
- **Tests.** **Link a test** on an open scenario suggests the tests of
  the pipelines linked to the spec that are not on the scenario yet,
  each named as its pipeline and the test, so link the pipeline first.
- **Deleting.** **Delete this spec**, at the bottom of **Features**
  while editing, asks first. The spec
  goes with its features, scenarios and links; the systems, pipelines, API
  definitions and tests stay.

### Unlinking and removing

Nothing is unlinked or removed on the first click. The × beside a
pipeline, an API definition or a scenario's test, and the bin on a
system's card, a scenario or a feature, open a question that says what goes: **Unlink**
or **Remove** does it, **Cancel** changes nothing. The bin on a flow or a
data row asks the same way. What is unlinked is
itself never changed: the system, the pipeline, the API definition and
the test stay as they are. Removing a scenario removes its sentence,
what is written behind it and its links to tests.

Specs travel between tenants in an export: tick them on the
[**Export**](app:/export) page or take **Export all**, and
[Import](import-export.md#specs) matches each by its name and its
scenarios by their text.

### Unlinking a system

Unlinking a system also removes the flows that name it and the data rows
that come from it or go to it. The question lists them first, and
undoing the unlink in the [history](#history) puts them back.

### Unlinking a pipeline

Unlinking a pipeline also takes that pipeline's tests off the spec's
scenarios, since only a test of a linked pipeline can prove one. The
question then warns of it: it lists each scenario that has such a test,
says how many tests come off it, and marks the ones that then have no
test left with **Loses its proof**. **Unlink** does both in one step.

## Open requests

**Open requests**, counted by them, lists the
[requests](requests.md) that change this spec and are not built yet:
drafts and requests that are submitted, approved or in progress, newest
first. A request that is built has written its changes into the spec
and is in [History](#history); a declined one is not listed. You see
the requests you may read.

Each request has a card:

- its title, which opens the request, its status, and **Open the
  request**;
- the type of request, who asked, when it was started (a draft) or
  submitted, and its priority when it has one;
- its first two long answers, under the names the request's form gives
  them, such as **What should change** and **Why**. A long answer is cut
  after a few lines; the request has all of it;
- **In the Landscape**: what building the request would change in the
  spec's systems, flows and data as the spec is now, a line for each
  thing **Added**, **Changed** or **Removed**, or that it changes
  nothing there;
- **In the features**: the scenarios building the request would still
  write, counted ("Adds 4 scenarios, rewords 1") and then listed by
  their sentence, each **Added**, **Reworded** or **Removed**; after the
  first five, how many more there are. The request's
  [Features](requests.md#features) has all of them with their proof.

**Request a change** starts a new request for this spec, as the button
beside the name does.

The list is read when the page opens and when you move between its
sections. A request made or moved meanwhile shows after a reload.

## Migrations

When the tenant has [migrations](migrations.md), this part lists the
integrations moved here from another platform for this spec, those of its
requests too, with who answers in each environment. A migration is here once its
**Belongs to**, under **Edit**, names the spec or one of its requests. **Start a migration** makes
one for the spec.

## History

The **History** section, also opened by **History** beside the name,
lists every change to the spec, newest first: who made it, when, and what it was, with the wording
before and after where there is wording. It covers the name and the
summary, features added, renamed, removed and put in another order,
scenarios added, reworded, moved and removed, questions asked and
answered, and systems, pipelines and API definitions linked and
unlinked. What one save or one tool call changed is one entry. The
latest 100 entries are shown.

A change that came from building a request says so beside its time,
**from the request** and the request's name, which opens the request.

Which tests are linked to a scenario is not kept in the history, so
linking a test or taking one off does not show there.

**Undo this change**, for a tenant admin or a developer, asks first and
says what will be put back. It puts back only what that entry changed
and leaves later changes alone: a reworded scenario reads as before, a
removed scenario or feature comes back, an added one is removed, a link is
restored or removed. The undo is a change of its own, made by you, and
shows at the top of the history.

Two things do not come back, and the page says so when they apply: a
removed scenario returns without its links to tests, and a pipeline
linked again does not get back the tests its unlinking took off
scenarios. Link them again.

An undo is refused when it no longer fits, and nothing is changed: the
scenario was changed again since (undo the later change first), the
feature a scenario sat in is gone, or what a link pointed at no longer
exists. Creating the spec is not undone; delete the spec instead.
