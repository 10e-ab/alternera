---
title: The Workbench
section: Basics
order: 9
summary: Keep traces, exchanges, executions and editors open as tabs above any page, split them into panes, and save a set of tabs under a name.
verified: "0.9.0"
---

The **Workbench** is a set of tabs above the page you are on. What you
work on across pages opens there: a trace, an exchange, a test
execution, a pipeline, a test. The page behind stays as it was, so you
can look something up on [**Live**](app:/monitor) or
[**Search**](app:/search) and return to a half-written test without
losing either. This page covers opening and closing tabs, splitting them
into panes, what a reload or **Back** does, and keeping a set of tabs
under a name.

## Opening something in the Workbench

There is no separate step: opening a thing the Workbench shows, from the
monitor, [**Search**](app:/search), [**Tests**](app:/tests),
[**Pipelines**](app:/pipelines) or from another Workbench tab, opens it
as a tab.

- A new tab goes in after the current one and is selected.
- A thing that is open already is not opened twice: its tab is selected
  where it is.
- Either way a minimised Workbench comes back on screen.
- A link such as `/monitor?trace=<id>` opens its tab and leaves the page
  at its list.

To have these things open as pages of their own instead, choose
[No Workbench](#no-workbench).

The **Workbench** button in the sidebar shows how many tabs there
are, with the Workbench's name on a wide window. It opens the list of
your Workbenches ([named Workbenches](#named-workbenches)); click the
one you are on to bring its tabs back on screen.

## What opens as a tab

- A trace.
- An exchange ([exchange tabs](#exchange-tabs)).
- A test execution, and the test editor ([tests](tests.md)).
- A pipeline's flow, where the pipeline is edited, its executions and
  its version history, and a pipeline test ([pipelines](pipelines.md)).
- [Replay](replay.md).
- A recorded request, or many of them,
  [compared with a pipeline](flow-comparison.md).
- The editors a tenant's other pages open: a schema
  ([pipeline schemas](pipeline-schemas.md)), a reverse site
  ([reverse proxy](reverse-proxy.md)), a client
  ([members and clients](members-and-clients.md)), and an API
  definition, a trigger or a release comparison where the installation
  has them.

A tab that shows something and a tab that edits something behave the
same way, apart from [unsaved changes](#unsaved-changes) and
[where the frame sits](#where-the-frame-sits).

### Exchange tabs

An exchange tab is titled with its method and path (hover for the whole
URL) and shows the exchange as an expanded monitor row does, masked
values masked. It opens from:

- a test execution's **View Exchange**;
- a trace member's **Open**;
- the **Show** beside an editor's **Connected Exchange**;
- a pipeline execution's **Exchange ID**;
- the pipeline preview's **View Exchange**.

At its foot:

- **Show trace**, with the number of members, when the exchange belongs
  to a trace of two exchanges or more, opens the trace as a tab.
- **Show in Search** moves the page behind to [Search](app:/search) on
  the exchange and minimises the Workbench.
- **Replay** opens the [Replay](replay.md) tab.

### Search tabs

**Open in Workbench** above the results on [Search](app:/search) opens the
search as a tab, with the rows it found and without searching again. The
page stays as it is. The tab is titled after its filters
(**Search · 5xx orders**), and each click opens a tab of its own, so you can
keep several searches side by side.

- One line shows the filters, how many results there are and when they were
  found. **Change filters** opens the form of the page, and searching hides
  it. **Search again** runs the same filters now.
- Switch tabs and the search is as you left it: its rows, sorting, grouping
  and what you opened in it. The same comes along from the page. Filters you
  changed but have not searched yet stay changed, over the rows of the last
  search.
- Click a row for its details under it, as on the page. **Open** at its end
  opens an exchange as a tab, or a pipeline execution's exchange with its
  executions. The other traffic types have details only.
- With the Workbench [split](#splitting-into-panes), what you open goes to the
  other pane and the search stays in sight. The row then says **Shown**. A
  narrow pane leaves out the timeline and the **Method** and **Time**
  columns.
- **Show on Search page** moves the page behind to the same search.

A reload, and a named Workbench, keep a search tab's filters but not its
rows: the tab says **Not searched yet** until you click **Search**.

## An item as a page

What a tab shows has an address of its own, to bookmark or to send to
somebody who has access to the tenant:

| What | Address |
|---|---|
| An exchange | `/exchanges/<exchange id>` |
| Its trace | `/exchanges/<exchange id>/trace` |
| Its pipeline executions | `/exchanges/<exchange id>/pipelines` |
| It [compared with a pipeline](flow-comparison.md) | `/exchanges/<exchange id>/compare`, with `?pipeline=<pipeline id>` for one pipeline |
| Many requests compared with a pipeline | `/exchanges/<exchange id>/compare-many?pipeline=<pipeline id>` |
| A [test](tests.md#the-test-editor) | `/tests/<test id>/edit` |
| A test execution | `/tests/executions/<execution id>` |
| Two releases compared | `/pipelines/releases/compare?from=<side>&to=<side>`, a side a release's id, `live` or `saved` |
| A schema's history | `/pipelines/schemas/<schema id>/history` |
| An API definition's history | `/pipelines/apis/<definition id>/history` |
| An [API definition](api-definitions.md) | `/pipelines/apis/<definition id>` |
| A [schema](pipeline-schemas.md) | `/pipelines/schemas/<schema id>` |
| An example of an API | `/pipelines/examples/<example id>` |
| A [trigger](pipeline-triggers.md) | `/pipelines/triggers/<trigger id>` |
| A [pipeline test](pipeline-tests.md) | `/pipelines/tests/<test id>` |
| A [client](members-and-clients.md) | `/clients/<client id>` |
| A [reverse site](reverse-proxy.md) | `/reverse-sites/<site id>` |
| [Replay](replay.md) of an exchange | `/replay/<exchange id>`, with `?pipeline=<pipeline id>` to run a pipeline on it |
| An item a resource package adds | `/resources/items/<package>/<item>` |

A link to one of these, to a pipeline or to an API's docs
holds that address: open it in a new browser tab with Cmd-click or
Ctrl-click, or copy it. A plain click opens a Workbench tab, or the page
with [No Workbench](#no-workbench) chosen. An address opened by itself
always shows the page.

The page shows what the tab shows, with the same buttons, in the bar at
the top instead of at the foot. **Open in Workbench** opens the item as a
tab too; with No Workbench chosen it first asks which Workbench, or lets
you name a new one, and that one is then chosen. On a pipeline's page it is
the briefcase beside **Send request**. The page behind the tab then goes
back to where you came from, or to the item's list, so the item is open
once. Text with errors is not in the draft and would be lost, so you are
asked first. API docs open at the version you picked. What you open from the
page, such as an exchange's trace, opens as it does from any other page;
other sides of a release comparison take the page's
place. Add `?tenant_id=<tenant id>` to an address for a tenant
other than your current one.

### Editing on a page

The page of something you edit fills the window. **Save** and
**Discard** are in a bar at the foot, which says whether you have
unsaved changes; a pipeline test has them at its top. A new one takes its
own address once it is saved.

Leaving the page with unsaved changes, by a link or with **Back**, asks
first:

- **Stay** keeps you on the page.
- **Discard and leave** throws the changes away.
- **Save and leave** saves them and goes on. If they cannot be saved you
  stay on the page, which says why.

An API definition, a saved test and a saved pipeline do not ask: their
changes are kept in the draft, and are there when you come back. Reloading or closing the browser tab asks in
the browser's own words. What you change in Replay is not kept, and
leaving it does not ask, as closing its tab does not. **Open in
Workbench** waits until your changes are saved or discarded.

## No Workbench

**No Workbench**, first in the list the sidebar's **Workbench** button
opens, turns tabs off: a trace, a test, an execution or an editor you open
shows as [its own page](#an-item-as-a-page), and **Back** returns to where
you were. The button then says **No Workbench**.

- Your tabs are kept: Scratch's until the browser tab closes, a named
  Workbench's with its name. Click **Scratch** or a named Workbench in the
  list to bring them back and to open things as tabs again.
- When a tab has changes that would be lost, it is shown with its question
  instead. Save or discard them, then choose No Workbench again.
- The choice is this browser tab's and lasts over a reload. A new browser
  tab starts with No Workbench if that was your last choice.
- The command palette has it as **Switch Workbench: No Workbench**.

## Working with tabs

- Click a tab's title to switch to it. A tab you come back to opens
  where you left it, scrolled as it was.
- × on a tab closes it. **Close** closes the tab on screen. Either
  selects the neighbour: the tab to the right, or else the one to the
  left.
- Drag a title along its row to reorder the tabs.
- **Close all** closes every tab, stopping to ask at the first editor
  with unsaved changes; the tabs after that one stay open.
- A link inside a tab to another page (a test's **Edit** link when the
  test belongs to another page's dialog) moves the page behind and
  minimises the Workbench.

`G 1`–`G 9` switch the tabs inside a Workbench tab while the Workbench
is open ([keyboard shortcuts](getting-started.md#keyboard-shortcuts)),
and the command palette lists what the Workbench holds before the page
([the command palette](getting-started.md#the-command-palette)).

## Unsaved changes

An editor's **Save** and **Discard** stay in place, greyed out while
there is nothing to save; **Discard** asks first.

- Switching tabs never asks, and the draft stays.
- Closing an editor's tab with unsaved changes asks first: **Keep
  editing** or **Discard and close**. The test editor and the pipeline
  editor also offer **Close and keep the draft** and **Save and close**.
- Switching to another Workbench asks first where the changes would be
  lost ([opening and switching](#opening-and-switching)).
- Reloading or closing the browser tab asks first while a tab has
  unsaved changes that would be lost, also when that tab is minimised or
  behind another.
- While someone else is editing an API definition's draft alone, your
  changes to it stay in your tab. They join the draft when you come back
  to the tab after the other person has left it, unless that person
  changed the same field or the text too: a warning then says so, and
  you save or discard yours in the tab.
- What you typed into **Send request** is not kept as a draft: closing
  its tab, switching Workbench or tenant, or reloading drops it without
  asking.
- Moving to another page does not ask, since the Workbench and its tabs
  stay open.

## Minimising and bringing it back

**Minimise** or **Escape** hides the Workbench and keeps every tab. So
does the × at the frame's top right, which a Workbench split into panes
does not have. A click beside the frame does nothing.

Where the frame is narrow, the buttons at its top, the Workbench's name
among them, show only their icons. Point at one to see its name.

Minimised, the Workbench is one click away: the **Workbench** button in
the sidebar opens the list, and a click on the Workbench you are
on shows its tabs again. Opening a tab from a page brings it back too.

## Splitting into panes

**Split right** and **Split down** sit beside **Minimise** when the pane
has two tabs or more. They move the tab on screen into a new pane beside
or below, up to four panes, for example two by two. This puts a test
editor next to the pipeline it answers over, or two pipeline editors (a
pipeline and the one it calls) side by side, each with its own draft,
preview and **Save**.

- Each pane has its own tabs, **Close** and **Save**.
- A tab lives in one pane: opening it again selects it where it is.
- A new tab opens in the pane you last worked in, and **Close** and ×
  act there.
- Drag a title onto another pane to move the tab there.
- Drag the line between two panes to share the room; double-click it for
  half and half.
- A pane whose last tab goes is removed, and its neighbour takes the
  room.
- **Merge panes** puts every tab back in one pane.

A pipeline's preview runs the unsaved draft of a pipeline it calls, or
of one around it, that is open beside it
([previewing against the recorded exchange](pipelines.md#previewing-against-the-recorded-exchange)).

## Where the frame sits

- A lone tab that only shows something (a trace, an exchange, an
  execution, an executions list) sits in the middle of the page, as any
  dialog does.
- An editor, the pipeline flow included, and anything opened beside
  another tab, keeps the frame's top-left corner, so switching between
  tabs of different sizes never moves it. A tall tab grows down to the
  bottom of the window.

## Reloads, links, Back and Forward

The tabs belong to the browser tab.

- A reload brings them back in their panes.
- Following a link or typing an address shows that page with the tabs
  minimised.
- Signing out closes them. So does switching tenant, unless the
  Workbench has a name ([named Workbenches](#named-workbenches)). Tabs
  with unsaved changes that would be lost are set aside instead: the
  browser asks before you switch, and they are back, minimised, when you
  return to the tenant. They last as long as the browser tab.

**Back** goes to what you were looking at before you switched or opened
a tab: the previous tab, or the page with the Workbench minimised. Back
to a page shows it as you left it: minimised there, the Workbench stays
minimised. **Forward** returns. Neither opens or closes a tab, and a tab
closed since is skipped.

## Named Workbenches

Give the Workbench a name, such as `erp` or `google`, to keep its tabs
and come back to them later, much as you keep a terminal session for
each thing you work on. Your named Workbenches are your own: no other
member sees them.

The list of your Workbenches in the tenant you are in opens from the
**Workbench** button in the sidebar, and from the name button at
the left of the Workbench's own tab row. The command palette's **Switch
Workbench: <name>** opens another of them, or **Scratch**, from
anywhere.

### Scratch and naming it

Unnamed, the Workbench is **Scratch**: everything above applies, and its
tabs last as long as the browser tab.

- **Save these tabs as…** gives Scratch a name, with the tabs it has.
  The list offers it while those tabs are on screen.
- **New Workbench…** with no tab open does the same. With tabs open it
  starts another Workbench with no tab and keeps Scratch's tabs aside.

From then on every change is kept: the tabs, the panes and how they are
split. Nothing in a tab is kept with it but what it shows: a tab opens
again from the pipeline, test or exchange it shows, and the
unsaved changes of a saved pipeline, test or API definition stay its
draft. A tab that no longer opens (its pipeline
deleted, its exchange past the retention) is left out, and you are told
how many were.

### Opening and switching

- Click a Workbench in the list to open it, the one you are on too when
  it is minimised. Its tabs replace the ones on screen. A Workbench
  with no tab opens empty, ready for the next thing you open.
- A saved pipeline, test or API definition with unsaved changes keeps
  them as its draft, so nothing asks. Any other editor with unsaved
  changes (a client, a reverse site, a trigger, a schema, an example, a
  pipeline test, a pipeline or test not saved yet, or an API definition
  whose draft someone else is editing alone) comes to the front
  and asks: **Keep editing**, or discard them and close. No other tab
  closes and you stay on the Workbench you were on; switch again once
  the changes are saved or discarded. **New Workbench…** asks the same
  way.
- The ring at the left of a row makes that Workbench the active one
  without opening it: minimised, it stays minimised, and the next
  pipeline, test or exchange you open goes into it. The active one has a
  check.
- Scratch's tabs are kept aside while a named Workbench shows, so
  switching back to **Scratch** brings them back.

### Renaming, adding and deleting

With a named Workbench on screen, the list also offers:

- **Rename <name>…**;
- **New Workbench…**, which starts another with no tab;
- **Delete <name>**, which asks first and deletes the name but leaves
  its tabs open, in Scratch.

### Several browser tabs, sign-ins and tenants

- A named Workbench is on screen in one browser tab at a time. Choosing
  in a second browser tab one that the list marks **other tab** moves it
  there, with every change made in the first: the first keeps its tabs,
  in Scratch, and says so.
- Reloading a browser tab, or duplicating one, never takes a Workbench
  from another tab; the copy keeps its tabs in Scratch.
- A new browser tab, or a new sign-in, shows your latest named Workbench
  that no other browser tab shows, minimised.
- Switching tenant keeps the named Workbench on screen and does the same
  in the other tenant; switching back brings the first one back.
