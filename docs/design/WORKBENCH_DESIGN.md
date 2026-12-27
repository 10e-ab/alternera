# Workbench

Status (2026-12-27): all six steps are built, and the Workbench is always on
(the `WORKBENCH_ENABLED` flag and the pages' own dialogs behind it are
gone): the trace, the test execution, Pipeline Executions, the test editor,
the pipeline editor and the exchange viewer open as Workbench tabs.
`ModalStack` is gone too (step 6): the certificate dialogs that still used it
open nothing from inside, so they are plain dialogs.

## Why

Today every dialog belongs to the page it lives on:

| Dialog | Owner | URL |
|---|---|---|
| Trace | `ProxyMonitorLive` (HTTP tab) | `/monitor?trace=<exchange>` |
| Test execution | `TestsLive` | `/tests?execution_id=<id>` |
| Test editor | `TestsLive` | `/tests/:id/edit` |
| Pipeline editor | `PipelinesLive.Index` | `/pipelines/:id/edit` |
| Pipeline Executions | the monitor, Search, `PipelinesLive.Index` | `?pipeline_executions=<exchange>` |

A link from one dialog to a dialog on another page is a live navigation. It
tears the page down, mounts the next one and builds that dialog again, and
the user sees this as a flash. PR #465 stacks dialogs (a strip of titles,
kept in sessionStorage by the `ModalStack` hook) and turns moves *within* one
LiveView into patches. That cannot help a trace on `/monitor` that wants to
show a test and a pipeline, which live on two other pages.

The stack order is also where the bugs come from. Close goes to the dialog
*beneath*, which needs `return_to`, a base and a pop target, and these must
agree across page loads. One example: a test execution opened from an
exchange closed onto the tests list instead of back to the exchange.

## The model

The **Workbench** is one place, above whatever page is showing, where the
user keeps the things they are working on: a trace, the test it hit, the
pipeline that answered, that pipeline's executions. It is a set of
**tabs**:

| | Today (stack) | Workbench (tabs) |
|---|---|---|
| Close / Escape | goes to the one beneath | Close selects a neighbouring tab, as a browser does; Escape does the same |
| Opening something already open | moves it to the top | selects it where it is |
| Opening something new | goes on top | opens after the current tab |
| Close all | goes back to the page the first dialog opened from | closes the Workbench; the page behind stays |
| Live | only the top one | only the selected tab; the others are restored from their state or drafts when picked |
| The page behind | changes as you move between pages' dialogs | never changes while the Workbench is open |

The Workbench can be **minimised** to a small bar showing how many tabs are
open, so the user can look at or filter the page behind, then restored with
every tab as it was. Docking (side or bottom, resizable) comes later. The
spike keeps today's overlay look plus minimise.

**Lifetime: the browser tab.** The Workbench process holds the tabs while
the user moves between pages. A reload ends the process, so a hook mirrors
the tab list (keys only, no content) to sessionStorage and hands it to the
next process on mount. Sign-out clears it.

## Mechanism

### A sticky LiveView

`AlterneraWeb.WorkbenchLive` is rendered with
`live_render(..., sticky: true)`. A sticky LiveView is kept across live
navigation between LiveViews of the same `live_session`, and every page that
opens a dialog today is in `:authenticated_routes`. It is its own process,
so:

- the page behind is never remounted for it;
- an editor's previews and editing session would no longer share a mailbox
  with the monitor's stream (later steps);
- its state (the tabs) is plain server state, not a replayed sessionStorage
  log.

Where to render it, to be settled by the spike:

- In `root.html.heex` with `@conn`, outside the main LiveView's container,
  rendered only for a signed-in user. Navigation replaces the main container
  and leaves the root layout alone; `sticky: true` keeps the client from
  dropping the view along with the main one.
- Or in `Layouts.app`, nested in each page. That needs the page's socket,
  which a function component does not have unless every page passes it.

The root layout is the likelier fit. Its mount does not run the
`live_session`'s `on_mount`, so the module declares the user check itself.

### Opening an item

Two ways in, both ending in one function on the Workbench, `open/2`:

- **From a link** (most cases, stream rows included): a link marked
  `data-workbench-open="trace:<exchange_id>"` is caught by a document
  listener (capture phase, before LiveView's own click handling). The
  listener hands it to the Workbench's hook, which does `pushEvent("open",
  …)`. No page needs server wiring, and a stream row frozen at insert time
  still works. Without JS the link's `href` (today's URL) still goes
  somewhere sensible.
- **From the server** (a page that decides to open something after an
  event): every LiveView on a page shares one websocket. The Workbench
  registers itself in a `Registry` under its `transport_pid(socket)`, and a
  page calls `Workbench.open(socket, {:trace, id})`, which looks the
  Workbench up by the page's own `transport_pid` and sends to it.

### Items

An item type is a module implementing a small behaviour:

```elixir
@callback key(params) :: String.t()            # "trace:<exchange_id>"
@callback title(state) :: String.t()            # the tab's label
@callback load(params, ctx) :: {:ok, state} | {:error, term}
# ctx: current_user, tenant_id, masking assigns
```

The item renders as a LiveComponent inside `WorkbenchLive`. Only the
selected tab's component is rendered, and a tab that comes back is loaded
again from its key. The trace is the first type. Its body,
`trace_modal_body/1` in `http_exchange_components.ex`, is already a function
component. What the HTTP tab does for it moves into the item: the members
read (`read_trace_modal`), opening a member (`toggle_trace_member`,
`load_exchange_detail`), and peeking (`MaskingReveal`, kept per item).

### Tenant

The tenant is per browser tab and lives in the URL (`?tenant_id=`), which a
sticky LiveView never sees. Each item carries the tenant it was opened in,
and its read runs as the user in that tenant, as today. The Workbench hook
sends the page's URL after each navigation (`phx:page-loading-stop`), so the
Workbench knows when the page switched tenant. Agreed behaviour: a tenant
switch clears the Workbench.

### URL, Back and Forward

A sticky LiveView has no `handle_params` and cannot patch the URL. Pages
also rebuild their own query strings (the monitor's tabs share one), so a
Workbench parameter in the page URL would be dropped on the next filter
change unless every page learned to carry it.

Proposal: **the Workbench is not in the URL and not in history**. Back and
Forward move the page behind; the Workbench stays as it is. Reload restores
it from sessionStorage. The existing deep links (`/monitor?trace=…`,
`/tests?execution_id=…`, and later `/tests/:id/edit` and
`/pipelines/:id/edit`) keep working: the page opens the item in the
Workbench instead of in its own dialog. This is a behaviour change from
today, where Back closes a viewer dialog (spec 066).

### Coexisting with `ModalStack`

During the migration both run. An item moved into the Workbench stops being
an `alternera_modal` with a `stack_key`; links to items that have not moved
yet keep navigating as today. A Workbench item's link to a dialog that is
still page-owned (in the spike, the trace's links to a pipeline or test
editor) navigates the page behind and leaves the Workbench open.

## Migration order

1. **Spike** (built): the Workbench with the trace as its only item type.
2. **The read-only viewers** (built): test execution
   (`test-execution:<id>`, `Workbench.TestExecutionItem`) and Pipeline
   Executions (`pipeline-executions:<exchange id>`,
   `Workbench.PipelineExecutionsItem`). They open from every place that
   opened their dialogs: an exchange's details (monitor, Search, inside a
   trace), the Tests page's list and Executions tab, and the
   `?execution_id=` / `?pipeline_executions=` deep links, which drop their
   parameter once the tab is open. The failure review stays the Tests
   page's own dialog.
3. **The test editor** (built): `test:<id>`, and `test:new?<seed>` for a new
   test, which loads as `test:new:<uuid>` (the uuid names its draft
   session) and becomes `test:<id>` in place when saved and kept open
   (`Workbench.TestEditorItem`). Both hosts, `TestsLive` with the flag off
   and the item, share `Live.Shared.TestEditorHost`. Messages the editor
   sends to its LiveView reach `WorkbenchLive`, which offers each unknown
   message to the selected tab and then the others (`Item.handle_info/3`).
   The tab drawn joins the editing session; switching, closing or
   minimising leaves it (`Item.deactivate/1`) and keeps the draft.
4. **The pipeline editor** (built): `pipeline:<id>` (a request may add
   `?exchange=…&preview=…&step=…`; the tab key stays `pipeline:<id>`), and
   `pipeline:new?<seed>` loading as `pipeline:new:<uuid>`
   (`Workbench.PipelineEditorItem`, sharing `Live.Shared.PipelineEditorHost`
   with `PipelinesLive.Index`). A reload reopens a tab with its preview
   exchange (`Item.storage_key/1`).
5. **The exchange viewer** (built): `exchange:<exchange id>`
   (`Workbench.ExchangeItem`), one exchange's details as an expanded row
   draws them, with masking and peek, and without what acts on a table.
   The details' event handling and context are shared with the trace's
   open members (`Workbench.ExchangeDetails`). It opens from a test
   execution tab's View Exchange, a trace member's Open, the Show beside
   the editors' Linked Exchange and Pipeline Executions' Exchange ID, the
   pipeline preview's View Exchange and the Executions tab row's View
   Exchange (`data-workbench-open`). Replay opens as a tab of its own
   (`Workbench.ReplayItem`), from every page.
6. **Retire `ModalStack`** (built): only the certificate dialogs still joined
   a stack, and they open nothing from inside, so the hook and
   `alternera_modal`'s `stack_*` attrs are gone. `ModalEditorNav` is gone.

## The spike must show

- `/monitor` → `/tests` → `/pipelines` with a trace tab open: the Workbench
  is not remounted (its process pid is unchanged, a marker in its DOM
  survives) and nothing flashes;
- two trace tabs: switching, closing selects the neighbour, Close all;
- minimise and restore;
- a reload restores the tabs;
- Back and Forward behave as agreed;
- a tenant switch and sign-out clear it;
- masking, peek and permissions apply inside the trace as they do today.

## Decided (2026-10-26)

- **Escape** closes the selected tab and selects its neighbour; closing the
  last one closes the Workbench (as today's dialogs close).
- **Minimised**, the Workbench is a pill at the bottom centre of the window
  (an icon, "Workbench" and the tab count); a click restores it.
- **Where the frame sits:** with one tab it is centred, as any dialog. The
  second tab pins it at the top-left corner the lone tab had (`Tabs`'s
  `pinned?`, the `Workbench` hook keeps the top on `<html>` and in
  sessionStorage); a taller tab grows down from there, capped at the
  window. Switching, closing down to one tab, minimising and a reload keep
  that corner; an empty Workbench releases it. From `sm` up; a
  phone keeps its bottom sheet.
- **History:** the Workbench is not in the URL. A move to a tab
  (selecting it, or opening it) is a history entry at the same URL: Back
  shows what the user came from, the tab before or the page (the
  Workbench minimised), Forward returns, neither opens or closes a tab,
  and an entry whose tab was closed is stepped over. An entry of a page
  navigation minimises the Workbench, so that page shows; reload
  restores the Workbench from sessionStorage, and any other full load
  (a link, an address typed) restores it minimised, so that page shows;
  deep links open their item in it.
- **A link to a page-owned dialog** (during the migration) navigates the
  page behind and minimises the Workbench, so the dialog shows.

- **Every test execution opens as a tab**, the Tests page's own included
  (a row of the Executions tab opens a tab instead of expanding inline).
- **A trace member offers Pipeline Executions Show** in the Workbench; it
  opens a tab after the trace.

- **Unsaved changes ask, as today:** Close, ×, Escape and the backdrop on a
  dirty editor show its warning row (Keep editing, Discard and close,
  Close and keep the draft, Save and close). Close all closes the clean
  tabs before the first dirty one, selects it and asks; switching tabs
  never asks.
- **Every test-editor opener opens a tab**: the Tests page's Edit and New,
  the `/tests/:id/edit` and `/tests/new` routes (the page patches back to
  its list), Edit Test in an execution tab, an exchange's Edit and Create
  test. Version History stays the Tests page's own dialog.

- **The pipeline editor follows the test editor's rules** (unsaved changes
  ask, Close all stops at the first dirty tab, every opener opens a tab).
- **A Call step's Edit** (and a nesting's inner or wrapper Edit, and the
  preview's way-in and way-out Edit) opens the other pipeline as a tab
  right after the caller, or selects it.
- **One tab per pipeline:** opening an open pipeline from another exchange
  selects its tab and switches its preview to that exchange
  (`Item.reopen/2`); the draft is untouched.

- **The exchange viewer** (step 5): its tab is titled with the method
  and path (`GET /erp-sapi/v1/items/100000001`); the frame's
  heading and the tab's tooltip are the method and the whole URL without
  its query (`Item.heading/1`), which masking could hide. It is a viewer:
  a lone exchange tab is centred. Its groups all start open and collapse
  on the client.
- **A trace member's Open** in the Workbench opens the member as an
  exchange tab after the trace; the page behind stays (the monitor's own
  trace modal, with the flag off, still filters its table to it).
- **The exchange's footer:** Show trace (only for a trace of two or
  more) opens the trace as a tab after it; Show in Search moves the page
  behind to `/search?exchange_id=…&tenant_id=…` and minimises; Replay
  opens a Replay tab after it (`Workbench.ReplayItem`).

- **A tab opens where it was left:** switching back to a tab, or restoring
  a minimised Workbench, scrolls its body and the areas inside it (an
  editor's columns, a code editor) back to where they were.
- **Editors start at the top line:** an editor's tab shows no frame title
  (`Item.own_heading?/0`); the editor's own heading shares its line with
  the floating Assistant and Close controls (`alternera_modal`'s
  `float_header`), and the draft note sits in the heading. That heading
  is sticky, so the body scrolls under it and never under those controls.

## Decided (2026-10-27): panes, up to four

First two panes; later the same day, splits in both directions at once,
up to four panes.

- **A tree of splits.** The layout (`Tabs.layout`) is a pane's index, or
  a split `{:right | :down, ratio, [first, second]}` of two layouts.
  Panes are numbered in tree order (depth first, the first child before
  the second), so their DOM ids (`workbench-pane-0..3`, the strips
  `workbench-tabs`, `workbench-tabs-1..3`) follow the reading order.
  **At most four panes** (`Tabs.max_panes/0`).
- **Splits act on the focused pane.** **Split right** and **Split down**
  sit beside Minimise, shown when the focused pane has two tabs or more
  and there are fewer than four panes: its selected tab moves into a new
  pane beside or below it, the pane's leaf becoming a split at half and
  half, and the new pane takes the focus. Right, then down on the new
  pane, then down on the first gives two by two. **Merge panes** puts
  every tab in one pane, in tree order. There is no way to turn a split
  from right to down; merge and split again.
- **Every pane is live**: each pane's selected tab renders its item
  component (`Tabs.drawn/1`), so a test editor and a pipeline editor run
  at once, and so do two of a kind (two pipeline editors). Each pane has its own tab strip and its own footer (the
  item's actions and Close); split, the frame has no title, no close
  button and no `float_header`, only the top bar with the split
  buttons, Merge panes, Minimise and Close all. Unsplit, the frame is as
  before.
- **One place per item**: a tab is in one pane only, and opening an item
  open in any pane selects it there and focuses that pane.
- **The focused pane** is the one last pressed in (the hook pushes
  `focus_pane`), the first by default. A new tab opens there; Close, ×,
  Escape and the close question act on its selected tab. Close all and
  Minimise act on the whole Workbench; Close all still stops at the first
  dirty editor, selected in its pane.
- **Drag and drop** (HTML drag events in the `Workbench` hook, no
  library): within a strip to reorder, onto another pane's strip or body
  to move the tab there, selected, its pane focused; pushed as
  `move_tab` {key, pane, index}.
- **A divider per split**, each with its own ratio (its first child's
  share), kept by the server in the tree (`Tabs.resize/3`, clamped to
  0.15..0.85): the split's `WorkbenchSplit` hook moves it in the browser
  while dragged (arrow keys, double-click for half and half) and pushes
  `resize_split` {path, ratio} when let go, the path being the split's
  children from the root. The ratio is `--alternera-wb-ratio` on the split's
  element, read by its first child's wrapper; a nested split sets its
  own.
- **A pane goes when it empties** (its last tab closed or dragged away):
  its sibling takes the parent split's place; with one pane left there
  is no split. A focus on the gone pane goes to the sibling's first pane.
- **Routing by identity.** An editor in the Workbench sends its messages
  as `{:workbench_item, tab_key, message}` (`host_tag`, given by its
  item); an editing session's `{:editing, key, message}` goes to the tab
  whose editor is in that session (`Item.editing_key/1`). On a page the
  editors send as before.
- **DOM ids.** Two components on one page must not share a DOM id, and
  every pane draws its selected tab, two of a kind too (two pipeline
  editors, two test editors, two traces). Each item is given its pane
  (`pane`) and puts the pane's prefix before every DOM id it draws
  (`Workbench.dom_prefix/1`): `p0-`, `p1-`, `p2-`, `p3-`. The first pane
  has one too, because the page under the Workbench hosts the same editors
  and viewers without a prefix. The item hands the prefix
  down as a `dom_prefix` attribute (the editors, `trace_modal_body/1`,
  the exchange details' and executions' id prefixes), and each component
  passes it to the function components it draws. A footer's ids go
  through `Workbench.pane_id/2` (the editors' as their `id_prefix`), and
  Save names its pane's form. A tab's own root (`Workbench.item_dom_id/1`)
  and the live components' ids are per item already. A tab moved to
  another pane is drawn again under that pane's prefix.
- **Hooks and pushed events under a prefix.** A hook finds what it needs
  from its own element (`this.el`, its data attributes, which carry the
  prefixed ids) or by a data attribute instead of an id: the pipeline
  editor's column rules and `StepsScrollAnchor` find the editor by
  `data-pipeline-editor`, not `#pipeline-editor`. Every hook of a
  LiveView hears every event it pushes, so the editing session's events
  to `EditingFocus` (`editing:cursor`, `editing:field-value`,
  `editing:flash`, `editing:participants`) name the editor's form (`scope`,
  `EditingFeedback.push/3`) and a hook takes only its own; the ids in
  `editing:field-value` carry the prefix, and a toast's **Show** looks
  inside that form. Events matched by something else than an id are
  unaffected: `pipeline_folds` by pipeline id, `pipeline_scroll_to_node`
  by node key (unique in the VM), `lua_editor:set` by the textarea's
  prefixed id.
- **Restore** puts back the tree (orientation, ratio and children of
  each split, leaves as pane indexes), each tab's pane, each pane's
  selected tab and the focused pane. A layout that does not read, a pane
  index that is not in it, or a pane whose tabs no longer open falls
  back: the tab goes to the first pane, the empty pane goes and its
  split collapses. A copy from the two-pane days (`split`, each tab's
  `pane`, `pane_selected` and the browser-kept `ratio`, no `layout`)
  restores as a split of two.

## Decided (2026-10-27): a caller previews the open callee's draft

A caller and the pipeline it calls open side by side preview together:
an unsaved edit in the callee shows in the caller's preview.

- **Only while open beside it.** A called pipeline's draft is used only
  while its editor is drawn in a pane of the same Workbench (same browser
  tab, same user, same tenant); a tab not drawn, closed, or another
  browser's editor gives none, and the saved version runs, as on the
  Pipelines page and on traffic. Nothing is stored: the drafts live in
  the Workbench's process, and the preview stays a dry run.
- **The flow.** The drawn editor tells its tab its draft on every change
  (`{:pipeline_editor_draft, %{name, pipeline} | nil}`, nil while
  nothing is unsaved; `Editor.SessionBridge.tell_draft/1`, only when
  it changed). The tab keeps it (`state.draft`, cleared by `deactivate/1`)
  and asks for `:called_drafts`. The Workbench restarts a 500 ms timer
  (`@called_drafts_ms`) on that and on every tab change; when it fires,
  `PipelineEditorItem.sync_called_drafts/2` works out, for every
  pipeline tab, the drafts it reaches through its calls
  (`Pipelines.CalledDrafts.reachable/3`: by id or name, through drafts
  and saved pipelines, at any depth, never its own) and puts them in its
  state (`called_drafts`). Its editor gets them as an attribute, so only
  an editor whose set changed runs its preview again (`Preview`'s
  `:called_drafts`, `CallTargets.draft/2` ahead of the saved pipeline).
  So typing in the callee re-runs every caller once the typing pauses,
  and a callee's tab closing reverts its callers on the next tick.
- **The note.** The caller's preview says "Calls the unsaved draft of
  «name»" (`pipeline-preview-called-drafts`), in words with an icon, no
  colour of its own. It lists the drafts given, whether or not the run
  reached the call.
- **Why reachability, not every draft.** A draft that the caller does
  not call must not re-run its preview, and the note must name only what
  it calls.
- **Wrappers too (same day).** The pipelines a preview runs on the way
  out (`PreviewInputs`' `outer`, read off the recorded exchange's
  executions) take the drafts of open tabs as well. The editor tells its
  tab their ids with its draft (`{:pipeline_editor_draft, draft,
  outer_ids}`); `sync_called_drafts/2` gives a tab the drafts among those
  ids (role `:wrapper`) besides the ones reached through calls, from its
  own pipeline and from those wrappers (role `:call`). `Preview` swaps an
  outer pipeline for its draft by id (`with_outer_drafts/1`, keeping the
  stored `enabled`), so the way out and the request side's On error run
  it. The note reads "Runs the unsaved draft of «name» around this one"
  (`pipeline-preview-wrapper-drafts`). Which pipelines are outer is not
  decided again from the draft: the preview takes them from the
  recording, so a draft that changes a wrapper's host or conditions
  changes nothing about whether it wraps. A wrapper's own preview runs
  no inner pipeline (it starts from their recorded values), so an
  endpoint's draft does not reach it.

## Named Workbenches (2026-11-25)

Named, saved Workbenches, one browser tab at a time, are in
`docs/design/WORKBENCH_SESSIONS_DESIGN.md`.

## Known gaps

- The assistant sidebar reads the page's assigns, so it does not know which
  editor is open in a Workbench tab.
- A link carries no tenant into the Workbench: a pipeline of another tenant
  opened from a link fails to load (logged). Server-side opens pass the
  tab's tenant.
- Peeked values in a trace or an exchange tab are forgotten when its tab
  is switched away.
- The Tests page's failure-review View Exchange still goes to Search.
- The editors' Close-warning buttons now use `alternera-btn` classes, on the
  pages too.
- A peeked masked value is switched in the page by its ref
  (`peek_value`), so one exchange shown in two panes (its own tab and a
  trace's member) shows the value in both until either is drawn again.
- The editors are laid out for the whole frame; half of it squeezes
  their columns until the divider is moved.
- A caller's step editors (their JSON-path suggestions, a Script's
  starter) work out the step input with the saved callees, not the open
  drafts; only the preview runs the drafts.

## Open questions

1. Where the tab bar sits and how it looks (the spike starts from today's
   strip: titles with ×, Close all, plus a minimise button).
2. Root layout or `Layouts.app` for the mount (decided by the spike).
3. How many tabs at most, and what happens to the oldest?
