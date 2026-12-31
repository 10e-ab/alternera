---
title: Tests
section: Testing
order: 20
summary: Mocks and spies — the tests list, the editor, executions and version history.
verified: "0.9.0"
---

A **test** is a stored request/response pair with matching conditions and
assertions. The proxy keeps two kinds, both on the
[**Tests**](app:/tests) page (`/tests`):

| Type      | What it does                                                                 | Runs when                                   |
|-----------|------------------------------------------------------------------------------|---------------------------------------------|
| **Mock**  | Answers a matching request from the stored response, without an upstream    | Live traffic matches its conditions         |
| **Spy**   | Watches a matching request: checks assertions on the answer the client gets, whoever gave it | Live traffic matches its conditions         |

What a mock serves and what a spy checks is on
[Mocks and spies](mocks.md#mock-responses). This page covers what they
share: finding tests in the list, creating them (from an exchange, from
scratch or with request headers), the editor, executions and history.

## The tests list

The page has two tabs:
[**Mocks & Spies**](app:/tests?tests_tab=mocks_spies) and
[**Executions**](app:/tests?tests_tab=executions), and two more,
[Saved requests](#saved-requests) and [Simulations](simulations.md), while
**Simulator** is on. The header carries
**Export** (a ZIP of every test in the tenant) and
[**Import**](app:/import) — see
[Import and export](import-export.md#exporting) — and **New**, a menu
with [**New Mock**](app:/tests/new) and **New Spy**.

The toolbar's first line narrows the list by **Search** (a substring of
the name, the description, or a label key or value), **Status** (all,
Enabled, Disabled), **Priority** (High 1–50, Normal 51–150, Low >150)
and **Type** (Mocks, Spies), with **Clear** and a refresh button beside
them; a filter in use has an amber border. The second line holds the
grouping, how many tests are shown, the button that opens the
[compiled versions](mocks.md#compiling-a-version), and **Tree** or
**Table**. Clicking a label in a test's expanded details adds a
`key: value` chip under **Labels:** that narrows the list to tests
carrying it; each further label narrows it more. × on a chip removes it
and **Clear all** removes them all.

The view, grouping, expanded nodes, filters, label chips, table sort and
page are kept in the URL, so a reload or a shared link shows the same
list.

### Grouping and filtering the list

**Tree** is the default view; the toggle beside it switches to
**Table**. The tree
groups tests by label keys. The starting keys are the **Tests** field
of the tenant's
[**Tree views**](tenant-settings.md#tree-views) card, keeping only keys
your tests carry; without a usable key the tree groups by `host`, or by
the first key alphabetically. **Organize by** shows one pill per key,
removable with its × and draggable when there are several; **+ Add
level** nests another key, and tests without it gather under
`(no <key>)`. Opening a group whose only child is such a level opens
that level too, on down to the first level with a choice in it, and
opens the test at the bottom when it is the only one. **Collapse all**
appears once a group is open, and
Alt-clicking a chevron (Option on a Mac) collapses everything below a
group or opens one more level. The tree holds every matching test; a
group of more than fifty shows the first fifty and **Show 50 more**.

The tree is one list with a header row, so each kind of figure is read
straight down. A group row shows the key and its value, then **Latest
run** (**2 failing**, the enabled mocks whose last execution failed),
**Updates** (the tests that have updates to review), **Tests** (how many
it holds) and its on/off switch. The switch is on when every test under
the group is enabled, and its knob sits halfway along the off track when
only some are (pointing at it says how many, "2 of 3 on"); a click
enables them all, or disables them all when they already are. The ⋮ menu
at the end of the row has the rest: **Review N failures**, **Review N
updates**, **Check staleness of all** (the last two belong to the
`test_staleness` feature, which every installation has), **Enable all**,
**Disable all** and **Delete all N tests** ("Delete all N tests under
key: value? This cannot be undone.").

A test's row shows a **Mock** or **Spy** chip, the name, an execution
count and the description, then **Failed** or **Error** under **Latest
run**, **Update** under **Updates**, its switch and a pencil to edit it.
Its ⋮ menu has **Version history** (gated by `version_history`),
**Check staleness** (mocks) and **Delete**. A narrow list leaves out the
execution count and the description.

The sidebar has quick filters under the section's lists: **All tests**,
**Failing** (the latest run failed), **Updates to review**, **Drafts**
(unsaved changes) and **Disabled**. Each says how many tests it leaves
within the filters above the list, narrows the tree or the table to them,
and is kept in the address. One with nothing to show is dimmed.

**Needs attention**, over the list while something fails or has updates,
says how much; in the table, on the page shown. **Show only** with **N
failing** or **N updates** narrows the list as **Failing** and **Updates to
review** in the sidebar do, and in the tree opens the groups on the way to
those tests; a group's own count does the same for that group. While the tree is
narrowed, a group's counts and actions are about the tests shown.
**Show all** brings the rest back, with the groups open as they were; so
does fixing the last one.

**Table** shows twenty tests per page with **Name / Description**,
**Type**, **Priority**, **Executions** (how many times the test has
matched) and **On**, the test's on/off switch. Every column sorts; the default is priority
ascending. Two badges can sit next to the name:

- **Update** — the staleness check found newer traffic that differs
  from the stored response ([Test staleness](staleness.md#findings)).
- **Error** / **Failed** — the test is enabled and its most recent
  execution since the test was last saved did not pass. Clicking it
  opens the test's latest execution, whatever its result. Saving the
  test clears the badge.

### A test's details and actions

Each table row expands into the test's details, read when the row
opens and kept current while it stays open:

- **Matches** — what the test matches, in one line: method and path
  first, then the other conditions, masked as the editor masks them
  ("any request" with none).
- The actions, in this order: **Edit**, **History** (gated by
  `version_history`), **Check staleness** (on a mock) and **Delete**.
  Where the panel is narrow, an open side pane included,
  they fold into an **Actions** menu.
- **Needs attention**, only when something does: the latest run failed
  or ended in an error (**Open** shows it), or an update is pending
  (**Review** opens its diff, as under
  [Reviewing updates and failures](#reviewing-updates-and-failures)).
- **Answers** on a mock: its status, content type, body size and delay;
  **Checks** on a spy: how many assertions it holds.
- Its labels; clicking one filters the list.
- **Last 24 hours** — tiles with how many times the test ran, passed
  (with the pass rate) and failed, beside a bar per hour, the failed
  part in orange on top of the passed part in sky. Each bar's tooltip
  gives the hour's counts. A day without a run says "No runs in the
  last 24 hours."
- **Recent executions** — the five newest runs, however old: when, the
  request, **Passed**, **Failed**, **Error** or **Timed out** in words
  with the failure reason, the time matching and answering took, and
  **Open** for the execution's details. **All executions** opens the
  [Executions](#executions) tab filtered to the test's name over
  **This week**.
- The test's **ID** with a copy button, and when it was created and
  last updated.

The tree's expanded panel is the same without the buttons: a test's row
in the tree has them itself.

### Enabling, disabling and deleting tests

One test: its switch, on a tree leaf or in the table's **On** column,
and **Delete** in the expanded row. A disabled test's row is dimmed in
both views. A whole group: the switch on its row in the tree, and
**Delete all** in its ⋮ menu. A disabled test
never matches. On a tenant whose active compiled version is static, a toggle
takes effect only after a recompile, and the toggle says so. Deleting
asks "Are you sure you want to delete this test?", releases a
file-backed body, keeps the test's past [executions](#executions) under
its recorded name and leaves a deletion entry in [History](#history)
that cannot be restored.

Creating, changing and deleting a test need the `developer` or
`tenant_admin` role ([who may create a test](#who-may-create-a-test));
anyone else who tries gets "Failed to toggle test" or "Failed to delete
test".

### Reviewing updates and failures

**Review N updates**, under **Needs attention**, steps through the
pending update candidates of the
tests on the loaded page, one candidate per step; what each step offers
is described under
[Accepting and ignoring](staleness.md#accepting-and-ignoring).

**Review N failures** steps through the failing tests on the loaded
page; each step shows the test's latest failing execution with
**Previous** / **Next** and a position such as "2 of 5". Per assertion
the review shows a state — **passes now**, **accepted**, **still
fails** or **not re-checked** — and offers **Update assertion to match
actual**, **Expect no request body** / **Expect a request body** for
presence checks, **Enable JSON normalization** when the two sides differ
only in whitespace or formatting, an **Ignore fields** block that adds a
body ignore rule per path (or tenant-wide, for a tenant admin), and
**Accept all values**. The queue ends with **All failures handled** or
**All updates handled**. A tree group's review icons open the same
reviews for the tests under that group.

### Reviewing together

Everyone in a tenant who opens either review is in the same shared
review, people and [assistants](mcp.md#working-through-the-test-review-with-the-people-in-it)
alike. Each person keeps their own queue, built from their own page or
group; what is shared is who is in the review, on which item, and what
each of them decides.

- The modal's heading names everyone in the review by colour, with you
  marked **(you)** (the pipeline and test editors list only the others).
  Each name says where that person is: **Ben · 4** when Ben is on item 4
  of your queue (click the name to open it), **Ben · here** when he is on
  the item you are looking at, **Ben · elsewhere** when his item is not
  in your queue.
- When someone else has your item open, a line says **Ben is on this**,
  with an assistant's note about what it is checking. The review opens on
  an item nobody else is on, and **Next** and **Previous** pass over
  items someone else is on, opening one only when nothing else is left in
  that direction.
- A decision reaches everyone at once. A settled candidate keeps its
  place in the queue: the position reads **3 of 8 · 5 left**, **Next**
  and **Previous** stop on it, and it says the update was dismissed (or
  applied) by Ben, with nothing left to do. If it is the one on your
  screen the modal reloads with **Dismissed by Ben** or **Updated by
  Ben**. Once every update in the queue is settled, **Next** ends the
  review. In the failure review the test reloads with **Ben changed this
  test**. The list's rows and **Review N** counts follow.
- An assistant can leave a suggestion on an item: **review-agent
  suggests: Dismiss — only a request id changed**. **Take** does what the
  modal's own button would, as you; **Decline** removes the suggestion.
  When the modal does not offer that action (an **Update mock with all
  changes** on a finding that held part of the response back, say) Take
  is hidden and the box says why.

Nothing is locked, and nothing is overwritten. A candidate is settled
once: when two people decide it at the same moment, the second is told
it was already handled. Accepting values into a mock that someone
changed after you opened it is refused with "Ben changed this test after
you opened it - the diff is reloaded; check it and try again"; ignore
rules and accepted assertions are added to the test as it is now, so two
people accepting different assertions keep both.

Reviewing together is part of the licence for collaborative editing.
Without it the first person in the review has it to themselves, with any
number of assistants; anyone else sees "Ada is already reviewing.
Reviewing together needs the collaborative editing licence; you are
reviewing on your own." and reviews unseen. The protections above hold
either way.

Across several instances of the proxy, who is in the review and on which
item shows within about thirty seconds. A decision on another instance
reaches your open modal only when the instances are clustered; otherwise
your queue drops it when you get to it, and settling it a second time is
refused as already handled.

### When someone else changes a test

The list follows the tenant's tests while it is open. When a test is
created, saved or deleted anywhere else (another member, an assistant
using the MCP tools, the JSON:API, an import, a version restore), the
list reloads, keeping its sort, filters, grouping and page, and marks
what changed. Writes close together are gathered into one reload, within
a second. Executions, staleness checks and match counts are not changes
here: they update the row on their own.

- **A changed row** pulses once and keeps an amber dot beside its name.
  Point at the dot for who and how long ago ("Changed by Bo · 12 s
  ago", "Created by Bo · just now", "Changed by you (assistant)",
  "Changed by you (another tab)", "Changed by the system"). The dot goes
  when the pointer leaves it, and after five minutes on its own.
- **In the tree**, a changed test inside a collapsed group pulses the
  deepest group you can see; expand it to find the dot.
- **Changes the list does not show** (another page, or filtered out) are
  counted in a chip above the list, "1 changed — not on this page". Click
  it for the tests, newest first, each with who, when and a link that
  opens it in the editor; a deleted one is struck through. The ✕
  dismisses the chip, and changing the page, sort, filters, grouping or
  view starts it afresh.
- **A deleted test you could see** leaves the list with a notification,
  "Bo deleted 'GET /orders'" (or "Bo deleted 3 tests"), shown only on the
  open list and kept nowhere.
- **More than 20 tests at once** reload the list once and show one
  notification, "300 tests changed by Bo", instead of marking each row.

Your own work on the list is not marked: toggles, deletes, group
actions, a review verdict, and saving in the editor opened over the
list. Your other tabs mark it, as "you (another tab)". With the
operating system set to reduce motion, the row is outlined instead of
pulsing. The [Pipelines](pipelines.md#when-someone-else-changes-a-pipeline)
list behaves the same way.

### Which test wins

A mock and a spy never compete for a request. A mock answers it whenever
one matches; a spy watches the answer, whoever gave it: the upstream, a
mock, or a [pipeline](pipelines.md) that answered the request itself. A
request therefore runs at most one mock and one spy.

Priority decides which mock answers when several match, and which spy
watches when several match: lower numbers are checked first, equal
priorities in creation order, and only enabled tests take part. A spy's
priority is never weighed against a mock's. Of two tests with the same
**Host** and identical conditions only the first can ever match — the
compile dialog lists such groups, and a compile that includes them
reports how many tests are unreachable.

### Compiled matching [pro]

With the `compiled_tests` gate on, two rows above the
[list](app:/tests?tests_tab=mocks_spies), **Mock version** and **Spy
version**, compile the tenant's mocks and spies into generated matching
modules and pick the version that serves. Every member sees them;
developers and tenant admins compile, activate and delete. The dialog, the
version controls, what happens after a licence lapse and **Recompile
needed** are covered on
[Compiled mocks and spies](mocks.md#compiled-mocks-and-spies). Without
an active version the matcher evaluates conditions one by one; the
**Mode** column on the [Executions](app:/tests?tests_tab=executions)
tab shows which path answered.

## Who may create a test

Creating a test needs the `developer` or `tenant_admin` role in the
tenant, in the web application, over the JSON:API and through the MCP
tools; an API key needs the role itself, as its owner does. A mock
answers the tenant's live traffic, and one made from an exchange serves
the response as it was recorded, including values a Log Viewer sees
[masked](recording.md#masking).

For everyone else the web application leaves the controls out: **New**
and the empty table's **New Test** on the Tests page, and **Create
Mock** and **Create Spy** in an exchange's **Actions** menu on the
monitor and in Search. Opening `/tests/new` by its address leads back to
the Tests page. A refused attempt says "You don't have permission to
create tests", or "Your permissions could not be checked. Please try
again." when the role could not be read. The JSON:API answers 403.
[Tests a client creates with headers](#creating-tests-with-headers) are
made by the proxy, not by an account, and need no role: they need a
client that has **Test-control headers** switched on.

## Creating a test from an exchange

The quickest way to a test is a recorded exchange. Open one on the
monitor's [HTTP](app:/monitor?monitor_tab=http) tab or in
[Search](app:/search) and use **Create Mock** or **Create Spy**. An
exchange without a recorded response, or one that did not complete, is
refused with a message saying there is nothing to build a test from.
**Create Mock** is not offered for an exchange whose status is not a
final one (200 to 599), such as a WebSocket handshake's `101`: a mock
cannot serve it ([what is served](mocks.md#what-is-served)). **Create
Spy** is. The editor opens pre-filled:

- **Host** — the request's host as an exact match. A port that is not
  the scheme's default becomes a **Port** condition (the **Host** field
  never holds a port). A test that the proxy creates from an
  `ALTERNERA-TEST-CREATE` header gets the same.
- **Conditions** — the request method, a **Path Pattern** holding the
  path and its query string under **Equals without query params** (pick
  **Equals with query params** to match the query string too), an
  `ALTERNERA-TEST-ID` header and every other `alternera-*`
  header the request carried, except `alternera-depth`, the
  `alternera-migration-*` headers, whose values change from one
  migration run to the next, and the creation instructions listed under
  [Creating tests with headers](#creating-tests-with-headers). If the
  recorded request already had a test-id header its value is adopted, so
  the test matches the traffic it came from; otherwise a UUID is
  generated.
- **Name** and **Description** — `METHOD url-without-query` and
  "Created from exchange <id>".
- **Labels** — `host`, `path` (without the query string), `method`,
  `test-seq` when the request carried `ALTERNERA-TEST-SEQ`, and
  `test-id` when the id was adopted.
- **Response** — for a mock, the recorded status, headers and body as
  they were before the [pipelines'](pipelines.md) response steps, which
  run again on the mock's answer
  ([pipelines and a mock's answer](mocks.md#pipelines-and-a-mocks-answer)).
  A response the recorder decompressed is stored as plain text and the
  original coding is prefilled in **Serve compressed as**
  ([Compressed bodies](mocks.md#compressed-bodies)).
- **Assertions** — none to begin with.

### Making the mock answer ordinary traffic

When the recorded request had no `ALTERNERA-TEST-ID` header, the
pre-filled conditions include that header with a generated id. Every
enabled condition must hold, and no ordinary client sends that id, so
the mock as created answers only a client that adds the header. To mock
ordinary traffic, untick the condition (or remove it with its bin icon)
before saving; the method and path conditions remain. To keep several
mocks for one URL apart, keep it and send the header. A mock made with
**New Mock** has that condition and no other: add a **Method** and a
**Path Pattern** before unticking it, because a mock whose conditions
are all unticked matches every request.

### Saving

Nothing is saved until you press **Save**. The exchange stays linked as
the test's source (**Connected Exchange** in the editor), and a snapshot of
it — headers, query, status, timing and bodies up to 64 KB — is stored
on the test so staleness checks keep working after the exchange itself
has been cleaned up. **Repopulate** reads the live exchange, not the
snapshot. The same builder serves the JSON:API action
`POST /api/json/tenants/:tenant_id/tests/from-exchange` and the MCP tool
`create_test_from_exchange`, so every surface produces the same test.

A test's name is checked against the tenant's
[conventions](assistant.md#conventions) when the test is created or
renamed: a name that breaks a refusing rule is not saved, and the
editor shows the rule's message and example; a warning rule
saves the test and shows its message in a notice.

## Creating a test from scratch

On the [**Mocks & Spies**](app:/tests?tests_tab=mocks_spies) tab **New**
opens a menu with [**New Mock**](app:/tests/new) and **New Spy**. For a
mock the [editor](#the-test-editor) opens with one match condition, an
`ALTERNERA-TEST-ID` header equal to a fresh UUID; a spy opens with
none, and a test without conditions never matches. Add the conditions
the test should match on — a **Method** and a **Path Pattern** at least
— and then remove the header condition, or keep it and have the client
send the header
([making the mock answer ordinary traffic](#making-the-mock-answer-ordinary-traffic)).
Fill in the **Mock Response** for a mock or the assertions for a spy,
and press **Save**. Starting from a
[recorded exchange](#creating-a-test-from-an-exchange) is quicker
whenever one exists.

## Creating tests with headers

A client can build tests from its own traffic without touching the UI:
send a control header with a normal request and the proxy forwards it as
usual, then turns the recorded exchange into a test. Point a test suite
or a crawl at the proxy once and it writes the mocks for everything it
touched.

Every control header needs `ALTERNERA-TEST-ID` alongside it — that
id names the test being written, becomes a header condition on it, and
later selects it. Without the id the control headers are ignored. They
act only for a [client](members-and-clients.md#creating-a-client)
that has **Test-control headers** switched on (off by default; set where
the client is created or edited). From any other client, and on a
[reverse proxy](reverse-proxy.md) site, whose clients are not the
tenant's clients, a request carrying them is forwarded and recorded
like any other, a mock that matches it answers it, and no test is
created, updated or deleted. `ALTERNERA-TEST-ID` on its own selects
a test for every client. The three actions are also switched per tenant
under [Testing](tenant-settings.md#testing), all three on by default:

| Header | Value | What happens |
|---|---|---|
| `ALTERNERA-TEST-CREATE` | `true`, `1`, `mock`, `spy`, `pipeline`, or a comma list of the three | Creates one test from the exchange (`true` means `mock`; with `mock,spy` the `-MOCK-URL`, `-SPY-URL` and `-SPY-SEQ` headers decide which, defaulting to a mock). `pipeline` saves a [pipeline test](pipeline-tests.md#from-live-traffic) as well |
| `ALTERNERA-TEST-UPDATE` | same | Re-baselines the existing test from the exchange |
| `ALTERNERA-TEST-DELETE` | same | Deletes every test bound to the id, of the named types — `true` deletes only mocks |

Values are matched case-insensitively except the `true` shortcut, which
must be `true`, `TRUE` or `1`. When a request carries more than one
action, delete wins over create, and create over update. A request with
a control header is always forwarded and always recorded, even when a
mock would otherwise have answered it; the action runs after the
exchange is stored. The control headers are not stripped, so the
upstream sees them, and they stay in the request stored on the test.

CREATE is idempotent: if a test of the same type bound to the id already
matches the request — by the full matching logic, not just the URL — it
is skipped, so a crawl can be re-run to pick up new endpoints without
duplicating what it recorded last time. A mock is also skipped, with a
log line, for an exchange whose status is not final (a WebSocket
handshake's `101`), and UPDATE leaves the mock as it was. UPDATE
rewrites the response fields (status, headers, body, content type,
coding), the delay, the labels and the automatic assertions; it leaves
the name, description, priority, enabled flag and stored request alone,
and refuses an exchange that did not complete or whose body was
truncated.

These narrow what a session records:

| Header | Effect |
|---|---|
| `ALTERNERA-TEST-CREATE-INCLUDE-URL` | Regex; create only for URLs it matches anywhere |
| `ALTERNERA-TEST-CREATE-EXCLUDE-URL` | Regex; skip matching URLs — wins over include |
| `ALTERNERA-TEST-CREATE-MAX-DEPTH` | Skip calls whose `ALTERNERA-TEST-SEQ` has more dot-separated parts than this (no seq is depth 0, `22` is 1, `22.1` is 2); an unparseable value skips creation |
| `ALTERNERA-TEST-MOCK-URL` / `-SPY-URL` | Regexes deciding, per URL, which of the two a `mock,spy` request creates. A mock match wins; a spy needs every spy filter present to hold |
| `ALTERNERA-TEST-SPY-SEQ` | Comma-separated `ALTERNERA-TEST-SEQ` values whose calls become spies, compared exactly; `null` or an empty entry matches the entry request |
| `ALTERNERA-TEST-DELAY` | `real` (or `auto`) to mirror the upstream's response time, or milliseconds with no upper bound. Absent on an UPDATE it resets the delay to 0 |
| `ALTERNERA-TEST-LABELS` | Comma-separated `key:value` labels (a bare word is `word:true`; keys are lowercased). Any other `ALTERNERA-*` header becomes a label too, its prefix stripped, except `ALTERNERA-DEPTH`, the proxy's own; at most twenty labels are kept |
| `ALTERNERA-TEST-ASSERT-REQUEST-BODY` | `off`, `presence` or `auto` (alias `equals`), the default: how much of the request body the generated assertion pins — nothing, presence only, or the exact bytes with JSON normalization when the body is JSON |
| `ALTERNERA-TEST-ASSERT-REQUEST-BODY-SKIP` | `mock`, `spy` or `mock,spy`: leave the request-body assertion off for those types |

`ALTERNERA-TEST-SEQ` itself is not an instruction, but it becomes
a header condition and the `test-seq` label on the created test.
`ALTERNERA-TEST-EXCLUDE-PATH` is addressed to an
instrumented client, not to the proxy, which only keeps it from becoming
a label or a condition.

Creating a mock for one call, and one mock per step of a flow that
reuses an id:

```bash
curl -x http://localhost:8888 \
  -H "ALTERNERA-TEST-ID: get-user-123" \
  -H "ALTERNERA-TEST-CREATE: mock" \
  -H "ALTERNERA-TEST-LABELS: service:users,env:staging" \
  https://api.example.com/users/123

curl -x http://localhost:8888 \
  -H "ALTERNERA-TEST-ID: user-flow" \
  -H "ALTERNERA-TEST-SEQ: 1" \
  -H "ALTERNERA-TEST-CREATE: mock" \
  https://api.example.com/users
```

The depth limit works only when every hop extends the seq: the CREATE
header travels with the request, so an instrumented application passes
it on to the backends it calls, and the proxy reads whatever seq arrives
without stamping or checking it. A client that appends `.N` for each
downstream call gives the limit something to count; one that copies its
inbound headers onward unchanged gives every descendant the same depth.
A seq used as a plain step number, as in the second example, already
counts as depth 1, so such a flow needs a limit one higher, and `0`
records only requests with no seq at all. The limit applies to CREATE
only: UPDATE and DELETE find their tests by id at any depth.

The generated request-body assertion follows the request that was seen.
In `auto` mode:

| The request | The check |
|---|---|
| has no body | `is_empty` |
| has a body recorded as text | `equals` against that body |
| has a body that was not recorded as text (binary, or stored as a file) | `not_empty`, since there is no value to pin |

`presence` only ever yields `is_empty` or `not_empty`. Use it for
endpoints whose payload differs from call to call.

On an UPDATE:

- The generated assertion is rebuilt in the mode the UPDATE carries, and
  no header means `auto`: send `presence` again on every UPDATE of a
  test that should stay loose.
- Request-body assertions you wrote yourself keep their shape: an
  `is_empty` or `not_empty` check flips with the traffic, an `equals`
  check takes the new payload, and any other operator is left alone.
- A test that has no request-body assertion gains the generated one on
  the next UPDATE that does not say `off`.

When a spy runs, the proxy adds its verdict to the response, so a suite
can assert without reading the dashboard:
`alternera-test-executed: true`, `-type: spy`, `-id` (the test's
own id, not the value the client sent), `-result: success | failure`,
`-seq` if the request carried one, and `-failure-reason` on a failure.
The reason of an assertion that compares with a
[secret variable](variables-and-auth-profiles.md#where-a-reference-is-resolved)
names the variable, not its value.
A mock adds `Alternera-Test-Executed`, `-Id`, `-Type`, `-Name`,
`-Executed-At`, `-Seq` when the request carried one, `-Delay-Ms` when a
delay is configured, `-Queue-Ms` and `-Over-Limit` when its
[concurrency limit](mocks.md#limiting-concurrent-requests) held the
request back and, when its request assertions ran, `-Result`. A
mock's request assertions never withhold the response: it is served
whether they pass or fail, and the outcome is on the execution and in
`-Result`. When a spy watches a mock's answer, both sets are on the
response, the mock's first: `-Id` and `-Type` then appear twice, once
for each test.

When the upstream is itself instrumented and answers with an
`Alternera-Test-Report` header summarising its own outbound calls,
the proxy adds the spy verdict for the request you sent to that report —
as call `0`, `spy:success` or `spy:failure`, counted in the summary — so
a suite that reads only the report still sees a failing entry spy. A
response without the header is left alone.

### Walkthrough: record a suite into mocks

1. Switch **Test-control headers** on for the client the suite
   authenticates as, and check that the **Auto-mock headers** switches
   are on on the tenant's
   [**Auto-mock and staleness**](app:/tenants/{tenant}?tenants_tab=automock)
   section ([Testing](tenant-settings.md#testing); they are by default).
2. Have the suite send `ALTERNERA-TEST-ID: <a stable id per call>`
   and `ALTERNERA-TEST-CREATE: mock` on every request it makes
   through the proxy, and run it once against the real upstreams.
3. Open the [**Mocks & Spies**](app:/tests?tests_tab=mocks_spies) tab:
   there is one mock per id, labelled with `test-id`, `host` and
   `method`.
4. Run the suite again with only the `ALTERNERA-TEST-ID` header.
   Each call is now answered by its mock, and the response carries
   `Alternera-Test-Executed: true`.
5. To refresh the recordings later, run once with
   `ALTERNERA-TEST-UPDATE: mock`.
6. With `compiled_tests`, **Compile Mocks** and **Activate** the version
   for a large suite ([compiling a version](mocks.md#compiling-a-version));
   recompile after step 5.

## The test editor

The [editor](app:/tests/new) opens as a tab in the
[Workbench](workbench.md), or as a page with
[No Workbench](workbench.md#no-workbench) chosen, headed **Create New
Mock**, **Edit Spy**, and so on, with **Save** and **Close** at the
bottom. **Save** keeps the editor open: a new test is created and the
editor stays on it, with a toast whose **Edit mock** / **Edit spy** link
lasts ten seconds; **Close** closes the tab. Unsaved changes are kept as
a draft, and several people can edit one test at once
([Drafts and editing together](#drafts-and-editing-together)).

The heading stays in view while the editor scrolls, on every tab and in
every layout. The **Enabled** switch sits in it beside the title. Off,
it reads **Disabled · matches no traffic** and the heading's bottom edge
turns amber: a disabled test never matches and never runs. While the tenant has
**Simulator** on, a disabled mock reads **answers only simulations that choose
it**. It saves with
the rest of the form.

Under the heading is the toolbar, with the editor's tabs on the left:
**Configuration** is the test itself, **Executions** its runs, with
the `version_history` gate **History** its saved versions, and
**Activity** the draft's log: what was changed, by whom and when.
**Executions** and **History** are disabled until the test is saved. Your draft stays while you look at
another tab, and **Save**, enabled once there is something to save,
works on **Configuration**. The tab is part of the address
(`?test_tab=`), so a reload, a shared link and the next test you open
show the same one.

**Horizontal**, **Vertical**, **Parallel** and **Text**, at the
toolbar's right end, pick the layout, which a mock or spy keeps on all
three tabs. **Parallel** is the form described below, its columns side
by side; **Text** shows the whole test as YAML in their place
([The Text layout](#the-text-layout)); **Horizontal** and **Vertical**
draw a mock or spy on a canvas ([The canvas](#the-canvas)). The layout
is part of the address (`?test_layout=horizontal`, `vertical`,
`parallel` or `text`) and goes along as you move around the app; with
none in the address, the test opens in your **Default editor layout**
([Your account](your-account.md#preferences)), or
Parallel when you have not set one.

On **Executions** the editor lists the test's runs in a time range,
newest first and 20 a page: the result in words, when it ran, what
triggered it (**Traffic** for a mock or spy) and how long it took. The
range is **Today** by default, ‹ › step to the window before or after,
and **Custom** takes two dates; the range is part of the address,
shared with the rest of the app. The list is read as the tab opens and
again on **Refresh**; a read that takes too long asks for a shorter
range. Beside the list the mock or spy is drawn in the layout picked
(in **Parallel** without the test's own settings), with the outcomes of
the run you select, the newest at first; a failed assertion opens with
its diff and the reason it failed, and the arrow at a row's end opens
that run's details. On **History** the test is drawn as the version you
pick ([History](#history)). These tabs and **Activity** only show: go back to
**Configuration** to change the test or save your draft. **Restore** on
**History** still saves that version.

The left column of **Parallel** holds the identity and matching fields:

| Field                  | Notes                                                                                   |
|------------------------|-----------------------------------------------------------------------------------------|
| **Test ID**            | The saved test's own id, read-only with a copy button. The value clients send in `ALTERNERA-TEST-ID` is a header condition, not this field |
| **Connected Exchange**    | Paste an exchange id and **Update** to relink; **Clear** (with a confirmation) detaches. An id that is not an exchange id, or not recorded for the tenant, is refused with a message. **Show** opens the linked exchange as a [Workbench](workbench.md) tab |
| **Environment**        | Which environment's variables substitute `{{NAME}}` placeholders; **(Global variables only)** uses none. An environment variable wins over a global one of the same key |
| **Name**, **Description** | Free text; the name is what executions and exports show                              |
| **Priority**           | 1 to 1000 in the form, default 100; lower wins                                          |
| **Host**               | At the top of **Match Conditions**, as in the pipeline editor: the host the test answers for. A new test starts on **Specific hosts**. **Any host**, an exact host (`api.example.com`), or `*.example.com` for every host below `example.com` at any depth (never `example.com` itself). Compared without regard to case, before any condition. A wildcard anywhere else, a regular expression or a `:port` is refused on save: match a port with a **Port** condition |
| **Labels**             | **Key** / **Value** pairs; **Add** or Enter adds one, × removes it. The list groups and filters by them |

**Match Conditions** are added from the **Add condition...** picker:
**URL Pattern**, **Path Pattern**, **Method**, **Protocol**, **Header**,
**Query Parameters**, **Port**, **Client IP**, **Client**,
**Request Body**, **Request Body JSON** and **Request Body XML**. Every
enabled condition must hold. Values may contain `{{VARIABLE}}`
placeholders; field names, JSON paths and XPaths may not.

The host is not a condition: it is the **Host** field, checked before
the conditions, so a request to another host never reaches them. A host
condition is refused on save. When the proxy was upgraded to the **Host**
field, a stored test's host condition or host-with-port moved into the
**Host** field and a **Port** condition, matching the same requests; a
test whose host could not be said that way (a glob, a regular
expression matching several hosts) kept its conditions, was disabled
with a notification, and can be enabled again only with a host the field
accepts.

| Condition | How the value is matched |
|-----------|--------------------------|
| **URL Pattern** | **Equals (exact match)**, **Equals without query params**, **Starts with**, **Contains**, **Wildcard (use \*)** or **Regex**; both sides are normalised first (default ports dropped, a missing path becomes `/`). A wildcard pattern starting with `^` is a regex, and the operator `matches` through the API is **Wildcard** |
| **Path Pattern** | **Equals without query params**, **Equals with query params**, **Starts with**, **Contains**, **Wildcard (use \*)**, **Regex** or **Template (use {name})**. **Equals without query params** compares the path and ignores a `?query` written on the pattern; **Equals with query params** also asks that the request's query string is exactly the one after the pattern's `?` (the same parameters in the same order; a pattern without `?` asks for no query string). Both equals and **Starts with** ignore a missing or extra leading `/`. **Wildcard** is anchored and case-insensitive: `*` matches any run of characters, and a pattern without `*` must match the whole path; one starting with `^` is a regex instead |
| **Header**, **Query Parameters** | A name (case-insensitive for headers, with autocomplete from the linked exchange) plus **Equals**, **Exists**, **Contains**, **Starts with**, **Matches regex** or **Wildcard (use \*)** on the value, compared case-sensitively. **Exists**, or an empty value, asks only that the header or parameter is there, whatever it holds |
| **Method** | One of GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS |
| **Protocol** | **HTTP** or **HTTPS** |
| **Port** | Exact |
| **Client IP** | **Equals**, **Starts with**, **Contains**, **Regex**, **Wildcard (use \*)** or **In List** (comma-separated) |
| **Client** | The [client](members-and-clients.md#clients) the request authenticated as, picked from a list and prefilled from the linked exchange. A request that authenticated as none (reverse proxy traffic, a replay) never matches |
| **Request Body** | **Contains**, **Equals (exact match)** or **Regex** |
| **Request Body JSON** | A JSONPath and an expected value; an empty value checks that the path exists, a list result passes when any element matches, strings compare case-insensitively. A new condition is prefilled with `$` and the whole recorded body |
| **Request Body XML** | An XPath and an expected value, on the same terms; prefilled with `/*` |

Through the API, an MCP tool or an import, a condition also accepts
`negate: true`, which inverts it. A condition of a type the proxy does
not know, or one missing the value it compares against (a method,
protocol or port without a value), never matches, so its test never
matches. Conditions mean the same on a mock, a spy and a
[pipeline](pipelines.md#conditions).

With a linked exchange every condition shows a live indicator: a green
check, or **Mismatch** with the value the exchange actually has. Typing
a header or parameter name fills in the exchange's value; a JSONPath or
XPath fills in the extracted value, or shows the parse error inline.

The middle column is **Mock Response** for a mock, or **Response
Assertions** for a spy; both also get **Request Assertions**. A spy
keeps the status code it was created with, which the staleness check
compares against; only a mock's can be edited.

### Body conditions

**Request Body**, **Request Body JSON** and **Request Body XML** read
the request body, and work differently from the other conditions:

- They need **Allow body matching** turned on in the **Protocols and
  bodies** card of the tenant's
  [**Settings**](app:/tenants/{tenant}?tenants_tab=settings) section
  ([Request body matching and inspection](tenant-settings.md#request-body-matching-and-inspection)).
  It is off by default, and while it is off a body condition never
  matches, so the test never matches. The editor says so under the
  conditions and links to the setting.
- They need at least one other enabled condition (method, path, header
  or query), or an exact **Host** (`api.example.com`, not
  `*.example.com`). A mock or spy whose only enabled conditions are body
  conditions, with no exact host, is refused on save, so the proxy only
  reads request bodies for requests that can match.
- They cost memory and time. The proxy matches a request on its other
  conditions first; when the body decides, it holds the whole request
  body in memory and the upstream does not see the request until the
  client has finished sending it. That happens for every request that
  matches the test's other conditions, so keep those narrow: a method, a
  host and a path rather than a host alone.
- A body larger than the tenant's **Body matching cap (bytes)** (65,536
  unless changed) is not matched on its content: the body conditions do
  not match, so the test does not match that request, and the request is
  forwarded whole. Nothing is truncated or refused.
- Over HTTP/2 the request needs a `Content-Length` header; a body
  without one is not read for matching.
- A request with no body is matched against the empty body.
- A **Request Body XML** condition does not match a body that carries a
  `DOCTYPE` declaration, or one that introduces more than 1,000 element
  names, attribute names and namespaces the proxy has not seen before.
  Such a body is not parsed; the request is forwarded as usual.

The **Add condition...** picker marks the three with "holds the body in
memory". Body *assertions* are a different thing: they read the body of
a request whose test has already matched, need no setting turned on, and
are limited by the **Body inspection cap (bytes)**.

### Editing the mock response

**Mock Response** holds **Status Code** (200 to 599), **Response Delay
(ms)** (0 to 60000 in the form), **Serve compressed as** (**Not
compressed**, gzip, br, zstd, deflate or **Negotiate with client**),
the [concurrency limit](mocks.md#limiting-concurrent-requests) fields,
**Response Headers** and **Response Body**. **Add Header** adds a row; a
row whose checkbox is off is dropped when you save, so untick to delete.
With a linked exchange, a header's name field suggests the names of its
recorded response headers. Names that look like credentials are shown
as password fields with an eye toggle; a value the tenant masks is
handled as described under
[masked values in a test](#masked-values-in-a-test). An invalid name
refuses the save, and so does a reserved one: `content-length`,
`transfer-encoding`, `date`, `connection`, `keep-alive`, `host`,
`upgrade`, `te`, `trailer`, `proxy-connection`, `proxy-authenticate`,
`proxy-authorization` and anything starting `alternera-`. Those
are dropped when a mock is created from an exchange, as are redacted
values, the tenant's `strip_mock_response_headers` list and a
`content-encoding` for a body the recorder decompressed.

The body is edited inline with a **Format** button for JSON, XML or
HTML. A body stored as a file (anything over 64 KB) shows a **Stored as
file** badge, **Download**, the first 4 KB as a preview and a **Replace
body** box; **Upload file as body** replaces the body on save with a
file of up to 100 MB
([Downloading and uploading bodies](mocks.md#downloading-and-uploading-bodies)).
**Repopulate** (mocks with a linked exchange, after a confirmation)
reloads the status, headers, coding and body from the live exchange and
keeps conditions, assertions, name, labels and priority; when the
exchange is no longer recorded it says so in a toast and changes
nothing. A mock can also answer from a Lua script
([A response script](mocks.md#a-response-script)).

Assertions form a tree of groups combined with **AND** / **OR**, with a
**NOT** toggle on the root and an enable checkbox and **Remove Group** on
nested groups. Each assertion has an enable checkbox, a type, an
operator, a value, an optional description and a live **Pass** /
**Fail** chip evaluated against the linked exchange (or the test's own
stored request and response); a disabled assertion shows Pass. The types
and the operators the editor offers:

| Type | Operators |
|------|-----------|
| `status_code` | equals, not_equals, one_of (comma-separated), in_range |
| `response_time` | less_than, less_than_or_equal, in milliseconds |
| `response_header`, `request_header` | exists, not_exists, equals, contains, matches_regex |
| `response_body` | equals, contains, not_contains, json_path_equals, json_schema |
| `request_body` | is_empty, not_empty, equals, contains, matches_regex, json_path_equals, json_schema |
| `request_method` | equals, one_of |
| `request_query` | exists, not_exists, equals, contains |

Header names are matched case-insensitively and values case-sensitively.
A body **equals** can list **Ignore fields** (JSONPath expressions
dropped from both sides) and **Normalize JSON before comparison**;
either switches the comparison to parsed JSON. With a linked exchange,
the JSONPath of a **json_path_equals** and the **Ignore fields** suggest
the key paths of the recorded body on that side (names only, never
values); in **Ignore fields** a pick completes the path the cursor is in
and leaves the rest of the list as it is. **+ Add Assertion** prefills
from the linked exchange: the request body, else the method, on the
request side; the response body on the response side. A disabled
assertion or group is skipped; an empty group passes.

A **json_schema** schema may refer to a [stored schema](pipeline-schemas.md#test-assertions)
as `{"$ref": "registry:orders/Order"}`; a mock or a spy checks the
revision live traffic reads, and an assertion whose schema cannot be read
fails.

```yaml
combinator: and
assertions:
  - type: status_code
    operator: one_of
    value:
      - 200
      - 201
  - type: response_header
    operator: equals
    header_name: content-type
    value: application/json
  - type: response_time
    operator: less_than
    value: 500
```

**Save** stores the test and invalidates the matcher's per-tenant cache,
so the change applies to the next matching request in interpreted mode.
With an active compiled version only the enabled flag reaches the
compiled matcher (and not even that on a static version); changed
conditions, responses and assertions wait for a recompile, and the
editor does not warn about this.

### Masked values in a test

A test stores what was recorded: a mock has to serve the real
response. What the tenant
[masks](recording.md#masking) is hidden when the test is shown — in the
editor, the tests list, execution details, the update review and the
version history — and the stored value is not sent to the browser.

A member who may not see recorded values
([who sees the recorded values](recording.md#who-sees-the-recorded-values))
can replace a masked value but not read it:

- A masked header, query parameter, condition or assertion value is
  shown as the mask token in a disabled field. The pencil button
  ("Override — set a new value instead of the stored one") opens an
  empty field for a new value; the same button discards the override.
  Saving without an override keeps what is stored.
- A body with masked parts carries a note saying so. Save it as it is to
  keep what is stored, or replace all of it. Text edited around a masked
  part cannot be saved, because the hidden parts cannot be put back.
- Creating a test from an exchange stores the recorded values and shows
  them masked.
- The compiled source cannot be masked, so its download is not offered.
- A test runs on the real traffic, so an [API key](api.md) that reads
  masked data, the [assistant](assistant.md)'s included, cannot write
  what would read a masked value back through it: a mock's
  [response script](mocks.md#a-response-script), and, while the tenant
  does not allow filtering on masked data, a condition or assertion that
  compares part of a masked header or query parameter: `contains`, a
  regular expression, a prefix or a suffix. Asking whether the value is
  there, and `equals` with a whole value, stay. Saving such a test says
  which entry was refused. A member signed in writes them as usual.

A member who may see them gets the same masked view first. The eye on a
row shows its value, and **Show masked content** under a body shows the
stored body and unlocks it for editing. In the read-only views — the
tests list, execution details, update review and version history — such
a member sees the stored values.

One thing is not hidden: a mock serves its stored response to every
client whose request matches, which is what it is for.

### Diff ignore rules

A saved mock also has a collapsed **Diff Ignore Rules** panel with a
count badge — **Body Ignore Rules**, **Header Ignore Rules** and
**Status Code Ignore Rules**, each entry with its reason and a
**Remove** button. Rules are added with **Ignore** and **Ignore for all
tests** in the review views
([Accepting and ignoring](staleness.md#accepting-and-ignoring)).
Removing a rule changes the draft, like any other edit, and is stored
with **Save**.

### The canvas

**Horizontal** and **Vertical** show one mock or spy as the path a
request takes through it. A mock runs Request, Match, its assertions on
the request, **Mock answer** and Response. A spy never answers, so its
path has **Whoever answers** in that place, with its assertions on the
answer after it. A card above the path says what the test is: enabled or
not, its priority and how its last run ended.

With an exchange linked, the assertions are checked against it as you
edit, as the form's **Pass** and **Fail** chips are: the assertion nodes
and **Response** say **Passed** or **Failed**. Without one they show the
last run.

Click a node to edit its fields beside the canvas; **Save** stores the
test as in any layout. **Whoever answers** and **Response** have nothing
to edit and show what they hold, as every node does for a member who
only reads the test. Drag to pan, Ctrl or Cmd with the wheel to zoom;
the zoom buttons, **Fit** and **Fullscreen** are in the toolbar, before
the layouts, as on a [pipeline's flow](pipelines.md).

### The Text layout

**Text** shows the test as YAML: what it is (`name`, `type`, `enabled`,
`priority`, `description`), what it matches (`host_pattern`, `labels`,
`conditions`), the request it was made from (`request_headers`,
`query_params`, `request_content_type`, `request_text_body`), what it
answers (`status_code`, `response_headers`, the body, `response_script`,
`response_delay_ms`, the concurrency limit's `concurrency_limit`,
`queue_size`, `queue_timeout_ms` and `over_limit_status`,
`answer_over_pipeline`) and what it checks
(`assertions`, the ignore rules). A field without a value is left out,
and so is a switch at its default; the name, type, enabled and priority
are always there. A response header row reads `name:` and `value:`,
with `enabled: false` on a row that is off. A body stored in a file, a
binary body and the linked exchange are not shown and stay as they are.

As you type a key, the editor offers the test's fields with what each
one does, a condition's keys by its type, and a header row's; after a
key it offers the values the field takes; **Ctrl**+**Space** opens the
list anywhere, and a new list item (a `-` and a space) under
`conditions` or `response_headers` offers whole entries. Point at a key
to read what it does. The response script is coloured as Lua and has
the code editor's own completions. Where the [assistant](assistant.md)
runs on an API backend for you and neither the tenant nor you switched
it off, **Alt**+**\\** asks it for the text at the cursor, and the
**Suggest** switch makes a pause in typing ask by itself, as in a
pipeline's [Text layout](pipelines.md) (a comment above the cursor says
what you want): it shows dimmed until **Tab** takes it. **Find in text** above the editor searches it, as
there.

A change goes into the draft as you type, as a change in the form does.
Text that cannot be read (broken YAML, a field written twice, a field a
test does not have, a priority that is not a number) changes nothing: a
red dot in the margin marks its line, and the reason is written at the
line's end; a bracket or quote left open is marked where it opened.
Such text is not in the draft yet, so the browser asks before you reload
or leave the page while it stands. What **Save** would refuse (a status outside 200–599, a host
that is not a host) is marked on its line too, but does not hold the
change back. Values the tenant masks read masked, as they do in Parallel
until you reveal them: left as they are they keep the stored value.
Comments and the order you wrote the keys in are not kept: when someone
else in the draft changes the test, or you use the heading's **Enabled**
switch, the text is written out again.

## Drafts and editing together

A test is kept as a draft from the first change on, exactly as a
pipeline is ([Drafts and saving](pipelines.md#drafts-and-saving)): close
the tab or come back the next day and the editor shows the test as you
left it, with "Unsaved changes are kept as a draft until you save or
discard them". Nothing in a draft reaches traffic until you save. The
tests list marks such a test **Draft**, with who changed it last when
you point at the badge, and **Discard** beside it drops the unsaved
changes for everyone (it asks once more). **Discard draft** in the
editor does the same.

**Close** asks first while the draft has unsaved changes: **Keep
editing**, **Discard and close**, **Close and keep the draft**, or
**Save and close**. A test never saved has no draft to come back to, so
it offers only to keep editing, discard it or save it. If the test is
saved somewhere else while you edit (another person, an assistant using
`update_test`, an import), the editor says so under **Saved outside this
editor**, and **Save** waits until you choose **Take theirs** or
**Overwrite**.

Several people, and assistants using the MCP tools, can edit one test at
the same time, as described for
[pipelines](pipelines.md#editing-together): everyone's chips in the
heading, who is in which field and who is typing, their pointers and
cursors, **Changes in this draft** under the form and the **Activity** tab. Nothing
is locked, and when two people change the same field the later change
wins. One field is each field of the form, each condition, each response
header row, and each request header or query parameter by its name, so
one person adding a response header while another types in an existing
one changes neither's work. Without the licence for collaborative
editing one person edits a test at a time and anyone else watches.
Members who may not change tests always watch: the form is read-only and
has no **Save**.

The draft keeps the test's real values. Someone who sees a value masked
sees it masked in the draft too, also under **Changes in this draft**,
and a masked value is only written when that person replaces it.

## Executions

Every run of a test is recorded as an execution: a mock answering, or a
spy evaluating its assertions on the answer the client got. A request a
mock answered and a spy watched leaves one of each, both linked to the
exchange, which is marked failed when either failed. The
[**Executions**](app:/tests?tests_tab=executions) tab lists them, fifty
per page, with filters **Test Name** (any part of the name, ignoring
case), **Result** (All Results, Success, Failure, Error, Timeout),
**Type** (All Types, Mock, Spy) and **Time Range** from **Last 1
minute** to **Last 30 days**, with **Today**, **This week** and **This
month** among them, plus **Custom** with **From Date** / **To Date**;
‹ › step to the window before or after. The default is **Last 1 hour**, and **Clear** resets the
other three but not the range. **Refresh** is disabled while the custom
dates are invalid. New rows arrive live on page 1 when they pass the
filters; on a later page a banner counts them and offers **Go to Page
1**. **Pause** freezes the window and counts arrivals as **N pending**;
**Resume** reloads. The filters, the time range, the page and the
expanded rows are kept in the URL, so a reload or a shared link shows
the same executions; they are the tab's own and do not change the tests
list's filters. A filter, time range or **Clear** goes back to page 1,
and a page past the end shows the last one.

The sidebar has quick filters that set **Result**: **All executions**,
**Failed** (an assertion did not hold), **Errors** and **Timed out**, each
with how many executions it leaves within the time range and the other
filters.

| Column       | Meaning                                                                         |
|--------------|---------------------------------------------------------------------------------|
| **Time**     | When the execution was recorded, in your timezone                               |
| **Test**     | The test's name, or the name recorded at match time once the test is deleted   |
| **Type**     | Mock or Spy                                                                     |
| **Result**   | **Success**, **Failure** (an assertion did not hold), **Error**, **Timeout**    |
| **Mode**     | **Compiled v3** or **Interpreted**; a dash on rows recorded before the mode was captured |
| **Duration** | Matching plus execution time, with the split beneath; a mock's configured delay and the time it queued are shown separately and are not part of the total |

Expanding a row shows **Test Information** (the name, **Match Type:**
`header` or `conditions`, and **Triggered By:**) beside **Timing**
(executed at, matching, execution, total, response delay, response
time), then **Failure Reason**, the **Request** and **Response**
snapshots with headers and a body preview, and **Assertion Results**
with expected and actual values and a diff. A failure whose two sides
are identical apart from whitespace says so and offers **Enable JSON
normalization**; a real difference offers **Update assertion to match
actual**, except when the actual value was
[redacted](recording.md#redaction) before it was stored. Values that
look the same because they were redacted say so instead. **View Exchange** opens the exchange in [Search](app:/search)
and **Show in Test** opens that run in the editor; closing it comes back
to this tab with its filters and expanded rows.

In the [Workbench](workbench.md) an execution opens
as an **Execution · <test>** tab instead — from the list, this tab, an
exchange's details on the [monitor](app:/monitor?monitor_tab=http) or in
[Search](app:/search), or the link `/tests?execution_id=<id>` — with the
same sections and **Close** / **View Exchange** / **Show in Test**,
which open the exchange and that run in the test's editor as tabs beside
it. The editor's own **Executions** tab lists one test's runs
([The test editor](#the-test-editor)).

Executions are kept for the tenant's `test_executions_retention`
number of partition periods, 0 meaning forever
([Retention](tenant-settings.md#retention)), and are readable over
JSON:API at `/api/json/tenants/:tenant_id/test-executions`.

## Saved requests

The [**Saved requests**](app:/tests?tests_tab=saved_requests) tab lists the
requests kept with **Save request** in [Replay](replay.md), to send again
later. It appears once a tenant admin turns on **Simulator** under the
tenant's Features page, for the roles that may replay a request: tenant
admin and developer. Turning **Simulator** off hides the tab and deletes
nothing.

| Column       | Meaning                                                                 |
|--------------|-------------------------------------------------------------------------|
| **Name**     | The name it was saved under                                             |
| **Method**   | The request's method                                                    |
| **Sent as**  | **As recorded**, or **Prepared by** and the pipeline that prepares it; **Prepared by a pipeline, none chosen** once that pipeline is deleted |
| **Way**      | **Through the proxy** or **Direct to upstream**                         |
| **Saved by** | Who saved it                                                            |
| **Updated**  | When it was last saved, in your timezone                                |

The list leaves the URL out, because a URL can hold credentials.
The list follows what is saved in Replay by itself. A
[simulation](simulations.md) sends saved requests at a steady rate, beside or instead of a recorded window. **Search** finds a request
by its name or its pipeline's. A click on a row, or **Open in Replay** in its
menu, opens the request in Replay. **Delete** in the same menu deletes it
for good.

A saved request keeps the recording's credentials, encrypted, until it is
deleted, also after the recording itself is cleaned away. On screen they
are masked as in Replay.

## History

Every save of a test is kept as a version; only the fields that changed
are stored, and the bookkeeping the staleness checker writes creates
none. History needs the `version_history` gate.

The editor's **History** tab lists the versions in a column, newest
first and 20 a page, as revisions numbered from 1. Click one to see the
whole test as it was then, drawn in the layout picked; tick two, on any
pages, to compare them: the canvas and Parallel draw the newer one with
what changed marked **changed**, Text shows a line diff. Masked values
stay masked. **Restore revision** saves that version as the test, which
becomes a new revision, so nothing is lost.

**History** on a list row (or `/tests/<id>/history`) opens the
**Version History** modal instead; without the gate the address returns
to the [list](app:/tests?tests_tab=mocks_spies). Each entry shows the
action, how many fields it changed and when; expanding it lists the
fields. No user is shown. Tick two entries and **Compare Selected** to
diff them oldest first; ticking a third drops one of the two, not
necessarily the older. **Restore this version** re-applies the fields
that version recorded (never the id, tenant or type) as a new version,
after a confirmation; a deletion entry has no Restore. **Load more...**
fetches twenty more.
