---
title: Tests
section: Testing
order: 20
summary: Mocks and spies — the tests list, the editor, executions and version history.
verified: "0.1.0"
---

A **test** is a stored request/response pair with matching conditions and
assertions. The proxy keeps two kinds, both on the
[**Test Management**](app:/tests) page (`/tests`):

| Type      | What it does                                                                 | Runs when                                   |
|-----------|------------------------------------------------------------------------------|---------------------------------------------|
| **Mock**  | Answers a matching request from the stored response, without an upstream    | Live traffic matches its conditions         |
| **Spy**   | Watches a matching request: checks assertions on the answer the client gets, whoever gave it | Live traffic matches its conditions         |

Mocks and spies are covered in detail on
[Mocks and spies](mocks.md#mock-responses). This page is about the
machinery they share.

## The tests list

The page has two tabs:
[**Mocks & Spies**](app:/tests?tests_tab=mocks_spies) and
[**Executions**](app:/tests?tests_tab=executions). The header carries
**Export** (a ZIP of every test in the tenant) and
[**Import**](app:/import) — see
[Import and export](import-export.md#exporting).

The filter panel narrows the list by **Search** (a substring of the
name, the description, or a label key or value), **Status** (All,
Enabled, Disabled), **Priority** (High 1–50, Normal 51–150, Low >150)
and, on the combined tab, **Type** (Mocks, Spies). The panel collapses
to a bar that shows how many filters are active, with **Clear** and
**Refresh** beside it. On the combined tab **New** opens a menu with
[**New Mock**](app:/tests/new) and **New Spy**. Clicking
a label in a test's expanded details adds a `key: value` chip under
**Labels:** that narrows the list to tests carrying it; each further
label narrows it more. × on a chip removes that one and **Clear all**
removes them all.

### Grouping and filtering the list

**Tree** is the default view; **View:** switches to **Table**. The tree
groups tests by label keys. The starting keys come from the tests
**Default Organize By** on the tenant's
[**Tree views**](tenant-settings.md#tree-views) card, keeping only keys your tests actually
carry; without a usable key the tree groups by `host`, or by the first
key alphabetically. **Organize by:** shows one pill per key, removable
with its × and draggable when there are several; **+ Add level** nests
another key and tests without it gather under **(no key)**.
**Collapse all** appears once a group is open, and Alt-clicking a
chevron (Option on a Mac) collapses everything below a group or opens
one more level. A group row shows its value, a count, a red badge with
the number of enabled mocks whose last execution failed and an amber
badge with the number of tests that have updates to review. Hovering
a group reveals its bulk actions: review the updates, review the
failures, check staleness for the group (the first and third belong to the
`test_staleness` feature, which needs no licence), **Enable all**, **Disable all** and **Delete
all**, the last with a confirmation. A leaf shows a status dot, a
**Mock** or **Spy** chip, the name, the **Update** and **Error** /
**Failed** badges, an execution count and the description; its hover
icons are check staleness, enable or disable, version
history (gated by `version_history`), edit and delete. The tree always
shows every matching test.

**Table** shows twenty tests per page with **Name / Description**,
**Type** (combined tab only), **Priority**, **Executions** (how many
times the test has matched) and **Status**; clicking the **Enabled** /
**Disabled** pill toggles the test. Every column sorts; the default is
priority ascending. Two badges can sit next to the name:

- **Update** — the staleness check found newer traffic that differs
  from the stored response ([Test staleness](staleness.md#findings)).
- **Error** / **Failed** — the test is enabled and its most recent
  execution since the test was last saved did not pass. Clicking it
  opens the test's latest execution, whatever its result. Saving the
  test clears the badge.

### Reviewing updates and failures

**Review N updates** counts tests on the loaded page with updates and
steps through their pending update candidates one by one, so a test
with three candidates takes three steps. **Review N failures** steps
through the failing tests; each step shows the test's latest failing
execution with **Previous** / **Next** and a position such as
"2 of 5". Per assertion the review shows a state — **passes now**,
**accepted**, **still fails** or **not re-checked** — and offers
**Update assertion to match actual**, **Expect no request body** /
**Expect a request body** for presence checks, **Enable JSON
normalization** when the two sides differ only in whitespace or
formatting, an **Ignore fields** block that adds a body ignore rule
per path (or tenant-wide, for a tenant admin), and **Accept all
values**. The queue ends with **All failures handled** or **All updates
handled**.

### Reviewing together

Everyone in a tenant who opens either review is in the same shared
review, people and [assistants](mcp.md#working-through-the-test-review-with-the-people-in-it)
alike. Each person keeps their own queue, built from their page or group
as before; what is shared is who is in the review and on which item,
and what each of them decides.

- The modal's heading names everyone in the review, beside its title, by
  colour, with you marked **(you)** (the pipeline and test editors list
  only the others).
  Each name says where that person is: **Ben · 4** when Ben is on item 4
  of your queue (click the name to open it), **Ben · here** when he is on
  the item you are looking at, **Ben · elsewhere** when his item is not in
  your queue. Positions are your own: each person's queue is built from
  their own page or group.
- When someone else has the item you are looking at open, a line says
  **Ben is on this**, with an assistant's note about what it is checking.
  The review opens on an item nobody else is on, and **Next** and
  **Previous** pass over items someone else is on, opening one only when
  nothing else is left in that direction.
- A decision reaches everyone at once. A candidate that is settled,
  by you or by someone else, keeps its place in the queue: the position
  reads **3 of 8 · 5 left**, **Next** and **Previous** stop on it, and it
  shows **this update was dismissed by Ben** (or applied) with nothing
  left to do. If it is the one on your screen the modal reloads with
  **Dismissed by Ben** or **Updated by Ben**. Once every update in the
  queue is settled, **Next** ends the review. In the failure review the test reloads with **Ben
  changed this test**. The rows and the **Review N** counts of the list
  follow.
- An assistant can leave a suggestion on an item: **review-agent
  suggests: Dismiss — only a request id changed**. **Take** does what the
  modal's own button would, as you; **Decline** removes the suggestion.
  When the modal does not offer that action (an **Update mock with all
  changes** on a finding that held part of the response back, say) Take
  is hidden and the box says why.

Nothing is locked, but nothing is overwritten either. A candidate is
settled once: when two people decide it at the same moment, the second
is told it was already handled. Accepting values from an exchange into a
mock that someone changed after you opened it is refused with "Ben
changed this test after you opened it - the diff is reloaded; check it
and try again"; ignore rules and accepted assertions are added to the
test as it is now, so two people accepting different assertions keep
both.

Reviewing together is part of the licence for collaborative editing.
Without it the first person in the review has it to themselves, with
any number of assistants; anyone else sees "Ada is already reviewing.
Reviewing together needs the collaborative editing licence; you are
reviewing on your own." and reviews as before, unseen. The protections
in the paragraph above hold either way.

Across several instances of the proxy, who is in the review and on which
item shows within about thirty seconds. A decision on another instance
reaches your open modal only when the instances are clustered; otherwise
your queue drops it when you get to it, and settling it a second time is
refused as already handled.

### A test's details and actions

Each table row expands into **Test Details** with the test's **ID**
(copy button), its labels, **Match Conditions**, **Updates Available**
with a **Review** button per candidate, and a collapsed **Recent
Executions** section listing the last ten. The **Actions** menu holds
**Enable** / **Disable**, **Edit**, **History** (gated by
`version_history`), **Delete** and, on mocks, **Check Staleness** (the `test_staleness` feature, which
needs no licence). The tree's expanded panel
has the same sections but no menu; it uses the hover icons instead.

### Enabling, disabling and deleting tests

One test: the **Enabled** / **Disabled** pill in the table, the enable
or disable hover icon on a tree leaf, or **Enable** / **Disable** and
**Delete** in the **Actions** menu. A whole group: **Enable all**,
**Disable all** and **Delete all** on a tree group ("Delete all N tests
under key: value? This cannot be undone."). A disabled test never
matches; on a tenant with a static compiled version active the change
only takes effect after a recompile, and the toggle says so. Deleting
asks "Are you sure you want to delete this test?", releases a
file-backed body, keeps the test's past
[executions](#executions) under its recorded name and leaves a deletion
entry in [History](#history) that cannot be restored. Creating, changing
and deleting a test all need the `test_admin` or `tenant_admin` role. A
Log Viewer is not offered the controls that create one
([who may create a test](#who-may-create-a-test)), and gets "Failed to
toggle test" or "Failed to delete test".

### When someone else changes a test

The list follows the tenant's tests while it is open. When a test is
created, saved or deleted anywhere else (another member, an assistant
using the MCP tools, the JSON:API, an import, a version restore), the
list reloads what it shows, with its sort, filters, grouping and page
kept, and marks what changed. Writes that come close together are
gathered into one reload, which follows within a second. Executions,
staleness checks and match counts are not changes here: they already
update the row on their own.

- **A changed row** pulses once and keeps an amber dot beside its name.
  Point at the dot for who and how long ago ("Changed by Bo · 12 s
  ago", "Created by Bo · just now", "Changed by you (assistant)",
  "Changed by you (another tab)", "Changed by the system"). The dot goes
  when the pointer leaves it, and after five minutes on its own.
- **In the tree**, a changed test inside a collapsed group pulses the
  deepest group you can see; expand it to find the dot.
- **Changes the list does not show** (another page, or filtered out)
  are counted in a chip above the list,
  "1 changed — not on this page". Click it for the tests, newest first,
  each with who, when and a link that opens it in the editor; a deleted
  one is struck through. The ✕ dismisses the chip, and changing the page,
  sort, filters, grouping or view starts it afresh.
- **A deleted test you could see** leaves the list with a notification,
  "Bo deleted 'GET /orders'" (or "Bo deleted 3 tests"), shown only on
  the open list and kept nowhere.
- **More than 20 tests at once** reload the list once and show one
  notification, "300 tests changed by Bo", instead of marking each row.

Your own work on the list is not marked there: the toggles, deletes and
group actions, a review verdict, and saving in the editor opened over
the list. Your other tabs mark it, as "you (another tab)". With the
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
priority is never weighed against a mock's. Two tests with the same **Host**
and identical conditions can never both match — the compile dialog lists such
groups, and a compile that includes them reports how many tests are
unreachable.

The view, grouping, expanded nodes, filters, label chips, table sort
and page are kept in the URL. An
execution opens as an **Execution · <test>** tab in the
[Workbench](getting-started.md#the-workbench), from the list, the
**Executions** tab, an exchange's details on the
[monitor](app:/monitor?monitor_tab=http) or in [Search](app:/search),
or the link `/tests?execution_id=<id>` (**Timing**, **Failure Reason**,
**Assertion Results** with a diff, **Request**, **Response**, and
**Close** / **View Exchange** / **Show in Test**, which open the exchange
and that run in the test's editor as tabs beside it). The failure review steps through failures in
the page's own dialog.

### Compiled matching [pro]

With the `compiled_tests` gate on — or, after a licence lapse, while a
compiled version is still active, when they only
[switch back](mocks.md#compiled-mocks-and-spies) — two rows above the
[list](app:/tests?tests_tab=mocks_spies) compile the tenant's mocks and
spies into generated matching modules — separately,
with a **Mock version** and a **Spy version** picker. Every member of
the tenant sees them. The dialog, the version controls and what the
compiler can bake into a clause are covered on
[Compiled mocks and spies](mocks.md#compiled-mocks-and-spies). Without
an active version the matcher evaluates conditions one by one; the
**Mode** column on the [Executions](app:/tests?tests_tab=executions) tab
shows which path answered.
Toggling a test while a static version is active warns that the toggle
does not affect compiled matching until you recompile.
**Recompile needed** on the status line under the rows means an active
mock or spy version was compiled under an older version of the matching
rules, which an upgrade can bring. The proxy does not run such a
version: those tests are matched interpreted, under the current rules,
until you compile and activate a new version. Hover the notice for the
two rule versions.

## Who may create a test

Creating a test needs the `test_admin` or `tenant_admin` role in the
tenant, in the web application, over the JSON:API and through the MCP
tools; an API key needs the role itself, as its owner does. A mock
answers the tenant's live traffic, and one made from an exchange serves
the response as it was recorded, including values a Log Viewer sees
[masked](recording.md#masking).

For everyone else the web application leaves the controls out: **New**
and the empty list's **New Test** on the Tests page, and **Create Mock**
and **Create Spy** in an exchange's **Actions** menu on the monitor and
in Search. Opening `/tests/new` by its address leads back to the Tests
page. A refused attempt says "You don't have permission to create
tests", or "Your permissions could not be checked. Please try again."
when the role could not be read. The JSON:API answers 403.
[Tests a client creates with headers](#creating-tests-with-headers)
are made by the proxy, not by an account, and need no role: they need a
proxy user that has **Test-control headers** switched on.

## Creating a test from an exchange

The quickest way to a test is a recorded exchange. Open one on the
monitor's [HTTP](app:/monitor?monitor_tab=http) tab or in
[Search](app:/search) and use **Create Mock** or **Create Spy**. An
exchange without a recorded response, or one that did not complete, is
refused with a message saying there is nothing to build a test from.
**Create Mock** is not offered for an exchange whose status is not a
final one (200 to 599), such as a WebSocket handshake's `101`: a mock
cannot serve it ([what is served](mocks.md#what-is-served)). **Create
Spy** is.
The editor opens pre-filled:

- **Host** — the request's host as an exact match, with its port when
  that is not the scheme's default (`localhost:8082`, but
  `api.example.com` for `https://api.example.com:443`). A test that the
  proxy creates from a `ALTERNERA-PROXY-TEST-CREATE` header gets the same.
- **Conditions** — the request method, a **Path Pattern** holding the
  path and its query string under **Equals without query params** (pick
  **Equals with query params** to match the query string too), a
  `ALTERNERA-PROXY-TEST-ID` header and every other
  `alternera-proxy-*` header the request carried, except
  `alternera-proxy-depth` and the creation instructions listed under
  [Creating tests with headers](#creating-tests-with-headers). If the recorded request
  already had a test-id header its value is adopted, so the test
  matches the traffic it came from; otherwise a UUID is generated.
- **Name** and **Description** — `METHOD url-without-query` and
  "Created from exchange <id>".
- **Labels** — `host`, `path` (without the query string), `method`,
  `test-seq` when the request carried
  `ALTERNERA-PROXY-TEST-SEQ`, and `test-id` when the id was adopted.
- **Response** — for a mock, the recorded status, headers and body as
  they were before the [pipelines'](pipelines.md) response steps, which
  run again on the mock's answer
  ([pipelines and a mock's answer](mocks.md#pipelines-and-a-mocks-answer)). A
  response the recorder decompressed is stored as plain text and the
  original coding is prefilled in **Serve compressed as** so the mock
  can be re-compressed when served
  ([Compressed bodies](mocks.md#compressed-bodies)).
- **Assertions** — none to begin with.

### Making the mock answer ordinary traffic

When the recorded request had no `ALTERNERA-PROXY-TEST-ID` header, the
pre-filled conditions include that header with a generated id. Every
enabled condition must hold, and no ordinary client sends that id, so
the mock as created answers only a client that adds the header. To mock
ordinary traffic, untick the condition (or remove it with its bin icon)
before saving; the method and path conditions remain. To keep several
mocks for one URL apart, keep it and send the header. A mock made with
**New Mock** has that condition and no other: add a **Method** and a
**Path Pattern** before unticking it, because a mock whose conditions are
all unticked matches every request.

### Saving

Nothing is saved until you press **Save**. The exchange stays
linked as the test's source (**Linked Exchange** in the editor), and a
snapshot of it — headers, query, status, timing and bodies up to 64 KB
— is stored on the test so staleness checks keep working after the
exchange itself has been cleaned up. **Repopulate** reads the live
exchange, not the snapshot. The same builder serves the JSON:API action
`POST /tenants/:tenant_id/tests/from-exchange` and the MCP tool
`create_test_from_exchange`, so all four surfaces produce the same test.

## Creating tests with headers

A client can build tests out of its own traffic without touching the
UI: send a control header with a normal request and the proxy forwards
it as usual, then turns the recorded exchange into a test. Point a test
suite or a crawl at the proxy once and it writes the mocks for
everything it touched.

Every control header needs `ALTERNERA-PROXY-TEST-ID` alongside it — that
id names the test being written, becomes a header condition on it, and
later selects it. Without the id the control headers are ignored. They
act only for a [proxy user](members-and-proxy-users.md#creating-a-proxy-user)
that has **Test-control headers** switched on, which is off by default
and is set where the proxy user is created or edited. From any other
proxy user, and on a [reverse proxy](reverse-proxy.md) site, whose
clients are not the tenant's proxy users, a request carrying them is
forwarded and recorded like any other, a mock that matches it answers
it, and no test is created, updated or deleted.
`ALTERNERA-PROXY-TEST-ID` on its own selects a test for every client. The
three actions are also switched per tenant under
[Testing](tenant-settings.md#testing), where all three are on by
default:

| Header | Value | What happens |
|---|---|---|
| `ALTERNERA-PROXY-TEST-CREATE` | `true`, `1`, `mock`, `spy`, `pipeline`, or a comma list of the three | Creates one test from the exchange (`true` means `mock`; with `mock,spy` the `-MOCK-URL`, `-SPY-URL` and `-SPY-SEQ` headers decide which, defaulting to a mock). `pipeline` saves a [pipeline test](pipelines.md#from-live-traffic) as well |
| `ALTERNERA-PROXY-TEST-UPDATE` | same | Re-baselines the existing test from the exchange |
| `ALTERNERA-PROXY-TEST-DELETE` | same | Deletes every test bound to the id, of the named types — `true` deletes only mocks |

Values are matched case-insensitively except the `true` shortcut, which
must be `true`, `TRUE` or `1`. When a request carries more than one
action, delete wins over create, and create over update. A request with
a control header is always forwarded and always recorded, even when a
mock would otherwise have answered it; the action runs after the
exchange is stored. The control headers are not stripped, so the
upstream sees them, and they stay in the request stored on the test.

CREATE is idempotent: if a test of the same type bound to the id
already matches the request — by the full matching logic, not just the
URL — it is skipped. A crawl can therefore be re-run to pick up new
endpoints without duplicating what it recorded last time. A mock is also
skipped, with a log line, for an exchange whose status is not final (a
WebSocket handshake's `101`), and UPDATE leaves the mock as it was. UPDATE
rewrites the response fields (status, headers, body, content type,
coding), the delay, the labels and the automatic assertions; it leaves
the name, description, priority, enabled flag and stored request alone,
and refuses an exchange that did not complete or whose body was
truncated.

These narrow what a session records:

| Header | Effect |
|---|---|
| `ALTERNERA-PROXY-TEST-CREATE-INCLUDE-URL` | Regex; create only for URLs it matches anywhere |
| `ALTERNERA-PROXY-TEST-CREATE-EXCLUDE-URL` | Regex; skip matching URLs — wins over include |
| `ALTERNERA-PROXY-TEST-CREATE-MAX-DEPTH` | Skip calls whose `ALTERNERA-PROXY-TEST-SEQ` has more dot-separated parts than this (no seq is depth 0, `22` is 1, `22.1` is 2); an unparseable value skips creation |
| `ALTERNERA-PROXY-TEST-MOCK-URL` / `-SPY-URL` | Regexes deciding, per URL, which of the two a `mock,spy` request creates. A mock match wins; a spy needs every spy filter present to hold |
| `ALTERNERA-PROXY-TEST-SPY-SEQ` | Comma-separated `ALTERNERA-PROXY-TEST-SEQ` values whose calls become spies, compared exactly; `null` or an empty entry matches the entry request |
| `ALTERNERA-PROXY-TEST-DELAY` | `real` (or `auto`) to mirror the upstream's response time, or milliseconds with no upper bound. Absent on an UPDATE it resets the delay to 0 |
| `ALTERNERA-PROXY-TEST-LABELS` | Comma-separated `key:value` labels (a bare word is `word:true`; keys are lowercased). Any other `ALTERNERA-PROXY-*` header becomes a label too, its prefix stripped, except `ALTERNERA-PROXY-DEPTH`, the proxy's own; at most twenty labels are kept |
| `ALTERNERA-PROXY-TEST-ASSERT-REQUEST-BODY` | `off`, `presence` or `auto` (alias `equals`), the default: how much of the request body the generated assertion pins — nothing, presence only, or the exact bytes with JSON normalization when the body is JSON |
| `ALTERNERA-PROXY-TEST-ASSERT-REQUEST-BODY-SKIP` | `mock`, `spy` or `mock,spy`: leave the request-body assertion off for those types |

`ALTERNERA-PROXY-TEST-SEQ` itself is not an instruction, but it becomes
a header condition and the `test-seq` label on the created test.
`ALTERNERA-PROXY-TEST-COUNT-EXCLUDE-PATH` is addressed to an instrumented
client, not to the proxy, which only keeps it from becoming a label or a
condition.

Creating a mock for one call, and one mock per step of a flow that
reuses an id:

```bash
curl -x http://localhost:8888 \
  -H "ALTERNERA-PROXY-TEST-ID: get-user-123" \
  -H "ALTERNERA-PROXY-TEST-CREATE: mock" \
  -H "ALTERNERA-PROXY-TEST-LABELS: service:users,env:staging" \
  https://api.example.com/users/123

curl -x http://localhost:8888 \
  -H "ALTERNERA-PROXY-TEST-ID: user-flow" \
  -H "ALTERNERA-PROXY-TEST-SEQ: 1" \
  -H "ALTERNERA-PROXY-TEST-CREATE: mock" \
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
In `auto` mode a request without a body yields an `is_empty` check, one
with a body an `equals` check against that body, and a body that was not
recorded as text — binary, or stored as a file — a `not_empty` check,
since there is no value to pin; `presence` only ever yields `is_empty`
or `not_empty`. Use it for endpoints whose payload differs from call to
call. An UPDATE rebuilds the generated assertion in the mode the UPDATE
carries, and no header means `auto`: send `presence` again on every
UPDATE of a test that should stay loose. Request-body assertions you
wrote yourself keep their shape: an `is_empty` or `not_empty` check
flips with the traffic, an `equals` check takes the new payload, and any
other operator is left alone. A test that has no request-body assertion
gains the generated one on the next UPDATE that does not say `off`.

When a spy runs, the proxy adds its verdict to the response, which is
what lets a suite assert without reading the dashboard:
`alternera-proxy-test-executed: true`, `-type: spy`, `-id` (the test's
own id, not the value the client sent), `-result: success | failure`,
`-seq` if the request carried one, and `-failure-reason` on a failure.
A mock adds `Alternera-Proxy-Test-Executed`, `-Id`, `-Type`, `-Name`,
`-Executed-At`, `-Seq` when the request carried one, `-Delay-Ms` when
a delay is configured and, when its request assertions ran,
`-Result`. A mock's request assertions never withhold the response: it
is served whether they pass or fail, and the outcome is on the execution
and in `-Result`. When a spy watches a mock's answer, both sets are on
the response, the mock's first: `-Id` and `-Type` then appear twice, once
for each test.

When the upstream is itself instrumented and answers with a
`Alternera-Proxy-Test-Report` header summarising its own outbound calls,
the proxy adds the spy verdict for the request you sent to that report —
as call `0`, `spy:success` or `spy:failure`, counted in the summary — so
a suite that reads only the report still sees a failing entry spy. A
response without the header is left alone.

### Walkthrough: record a suite into mocks

1. Switch **Test-control headers** on for the proxy user the suite
   authenticates as, and check that the **Auto-Mock Headers** switches
   are on under the tenant's [Testing](tenant-settings.md#testing)
   settings (they are by default).
2. Have the suite send `ALTERNERA-PROXY-TEST-ID: <a stable id per call>`
   and `ALTERNERA-PROXY-TEST-CREATE: mock` on every request it makes
   through the proxy, and run it once against the real upstreams.
3. Open the [**Mocks & Spies**](app:/tests?tests_tab=mocks_spies) tab:
   there is one mock per id, labelled with `test-id`, `host` and
   `method`.
4. Run the suite again with only the `ALTERNERA-PROXY-TEST-ID` header.
   Each call is now answered by its mock, and the response carries
   `Alternera-Proxy-Test-Executed: true`.
5. To refresh the recordings later, run once with
   `ALTERNERA-PROXY-TEST-UPDATE: mock`.
6. With `compiled_tests`, **Compile Mocks** and **Activate** the version
   for a large suite ([compiling a version](mocks.md#compiling-a-version));
   remember to recompile after step 5.

## Creating a test from scratch

On the [**Mocks & Spies**](app:/tests?tests_tab=mocks_spies) tab **New**
opens a menu with [**New Mock**](app:/tests/new) and **New Spy**. For a
mock the [editor](#the-test-editor) opens with one match condition, a
`ALTERNERA-PROXY-TEST-ID` header equal to a fresh UUID; a spy opens with
none, and a test without conditions never matches. Add the conditions
the test should match on — a **Method** and a **Path Pattern** at least —
and then remove the header condition, or keep it and have the client
send the header
([making the mock answer ordinary traffic](#making-the-mock-answer-ordinary-traffic)).
Fill in the **Mock Response** for a mock or the **Request Assertions**
for a spy, and press **Save**. Starting from a
[recorded exchange](#creating-a-test-from-an-exchange) is quicker
whenever one exists.

## The test editor

The [editor](app:/tests/new) opens as a tab in the
[Workbench](getting-started.md#the-workbench), headed **Create New
Mock**, **Edit Spy**, and so on, with **Save** and **Close** at the
bottom. **Save** keeps the editor open: a new test is
created and the editor stays on it, with a toast whose **Edit mock** /
**Edit spy** link lasts ten seconds; **Close** closes the tab.
Unsaved changes are kept as a draft, and several people can edit one test at once
([Drafts and editing together](#drafts-and-editing-together)).

The heading stays in view while the editor scrolls under it, on every
tab and in every layout. The **Enabled** switch sits in it beside the
title. Off, it reads **Disabled · matches no traffic** and the heading's bottom edge
turns amber: a disabled test never matches and never runs. It saves with
the rest of the form.

Under the heading is the editor's toolbar, with its tabs on the left.
**Configuration** is the test itself, **Executions** its runs
([Executions](#executions)) and, with the `version_history` gate,
**History** its saved versions ([History](#history)). The last two are
disabled until the test is saved. Your draft stays while you look at
another tab, and **Save** is on **Configuration**, enabled once there is
something to save. The tab is part of the
address (`?test_tab=`), so a reload, a shared link and the next test you
open show the same one.

**Horizontal**, **Vertical**, **Parallel** and **Text**, at the toolbar's
right end, pick the editor's layout, and a mock or spy keeps it on all three
tabs. **Parallel**, the
default, is the form described below, its columns side by side; **Text**
shows the whole test as YAML in their place
([The Text layout](#the-text-layout)); **Horizontal** and **Vertical** draw
a mock or spy on a canvas ([The canvas](#the-canvas)). The layout is part of
the address (`?test_layout=`).

The time range on **Executions** is part of the address, the same one the
rest of the app shares, so it follows you there and back.

On **Executions** a mock or spy is drawn beside the list of runs, in
**Parallel** without the test's own settings, with the outcomes of the run
you pick in the list, the newest at first, and a failed assertion opens with its
diff and the reason it failed; the arrow at a row's end opens that
run's details. On **History** it is drawn as the version you pick, and with
two versions ticked as the newer one with what changed marked **changed**;
in **Text** a comparison is a line diff. Both tabs only show and have no **Save**: go back to **Configuration** to
change the test or save your draft. **Restore** on **History** still saves
that version.

### The canvas

The canvas shows one test as the path a request takes through it. A mock
runs Request, Match, its assertions on the request, **Mock answer** and
Response. A spy never answers, so its path has **Whoever answers** in that
place, with its assertions on the answer after it. A card above the path
says what the test is: enabled or not, its priority and how its last run
ended. The assertions and Response show that run's outcomes.

With an exchange linked, the assertions are checked against it as you edit,
as their rows' **Pass** and **Fail** are: the Assertions nodes and **Response**
say **Passed** or **Failed**. Without one they show the last run.

Click a node to edit its fields beside the canvas; **Save** stores the test
as in any layout. **Whoever answers** and **Response** have nothing to edit
and show what they hold. If you only read the test, every node shows that way.
Drag to pan, Ctrl or Cmd with the wheel to zoom, and **Fit**
and **Fullscreen** are above
the canvas, as on a [pipeline's flow](pipelines.md).

The left column holds the identity and matching fields:

| Field                  | Notes                                                                                   |
|------------------------|-----------------------------------------------------------------------------------------|
| **Test ID**            | The saved test's own id, read-only with a copy button. The value clients send in `ALTERNERA-PROXY-TEST-ID` is a header condition, not this field |
| **Linked Exchange**    | Paste an exchange id and **Update** to relink; **Clear** (with a confirmation) detaches. An id that is not an exchange id, or not recorded for the tenant, is refused with a message. **Show** opens the linked exchange as a [Workbench](getting-started.md#the-workbench) tab |
| **Environment**        | Which environment's variables substitute `{{NAME}}` placeholders; **(Global variables only)** uses none. An environment variable wins over a global one of the same key. Gated by `variables` |
| **Name**, **Description** | Free text; the name is what executions and exports show                              |
| **Priority**           | 1 to 1000 in the form, default 100; lower wins                                          |
| **Host**               | At the top of **Match Conditions**, as in the pipeline editor: the host the test answers for. A new test starts on **Specific hosts**. **Any host**, an exact host (`api.example.com`), or `*.example.com` for every host below `example.com` at any depth (never `example.com` itself). Compared without regard to case, before any condition. A wildcard anywhere else, a regular expression or a `:port` is refused on save: match a port with a **Port** condition. A test created from an exchange on a port other than the scheme's default gets that Port condition |
| Labels                 | **Key** / **Value** pairs; **Add** or Enter adds one, × removes it. The list groups and filters by them |

**Match Conditions** (mocks and spies) are added from the **Add
condition...** picker: **URL Pattern**, **Path Pattern**, **Method**,
**Protocol**, **Header**, **Query Parameters**, **Port**, **Client IP**,
**Proxy User**, **Request Body**, **Request Body JSON** and **Request
Body XML**. The host is not a condition: it is the **Host** field. Every enabled condition must hold. A new
mock that did not come from an exchange starts with one condition, a
`ALTERNERA-PROXY-TEST-ID` header equal to a fresh UUID. Values may
contain `{{VARIABLE}}` placeholders; field names, JSON paths and XPaths
may not.

The **Host** is checked before the conditions: a request to another host
never reaches them. A test saved before tests had a **Host** got one from
its conditions when the proxy was upgraded: from its first **Host
Pattern** condition that names a host, else from the host of its first
**URL Pattern** condition with **Equals**, **Equals without query
params**, or **Starts with** and a path after the host, keeping a port
that is not the scheme's default. Anything else left it at **Any host**.
A test made from an exchange shortly after that upgrade, before the
proxy filled the host in itself, got its host the same way at the next
upgrade; that changed nothing it matches. The conditions themselves were kept, so the
test matches exactly what it did before. The picker no longer offers a
**Host Pattern** condition; one already on a test, or sent through the
API or an import, is still shown and still matches the same way.

| Condition | How the value is matched |
|-----------|--------------------------|
| **URL Pattern** | **Equals (exact match)**, **Equals without query params**, **Starts with**, **Contains**, **Wildcard (use \*)** or **Regex**; both sides are normalised first (default ports dropped, a missing path becomes `/`). A wildcard pattern starting with `^` is a regex, and the operator `matches` through the API is **Wildcard** |
| **Path Pattern** | **Equals without query params**, **Equals with query params**, **Starts with**, **Contains**, **Wildcard (use \*)**, **Regex** or **Template (use {name})**. **Equals without query params** compares the path and ignores a `?query` written on the pattern; **Equals with query params** also asks that the request's query string is exactly the one after the pattern's `?` (the same parameters in the same order; a pattern without `?` asks for no query string). Both equals and **Starts with** ignore a missing or extra leading `/` |
| **Host Pattern**, **Path Pattern** with **Wildcard** | A wildcard pattern, anchored and case-insensitive: `*` matches any run of characters, a pattern without `*` must match the whole value. A path pattern starting with `^` is a regex instead. The host is compared without its port and, under every operator, without regard to case. |
| **Header**, **Query Parameter** | A name (case-insensitive for headers, with autocomplete from the linked exchange) plus **equals**, **contains** or **matches regex** on the value, compared case-sensitively; the API also takes `starts_with` and `wildcard`. Leave the value empty, or use the operator `exists`, and the condition asks only that the header or parameter is there, whatever it holds |
| **Method** | One of GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS |
| **Protocol** | **HTTP** or **HTTPS** |
| **Port** | Exact |
| **Client IP** | **equals**, **starts with**, **contains**, **matches regex**, **wildcard** or **in list** (comma-separated) |
| **Proxy User** | The [proxy user](members-and-proxy-users.md#proxy-users) the request authenticated as, picked from a list and prefilled from the linked exchange. A request that authenticated as none (reverse proxy traffic, a replay) never matches |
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
check, or **Mismatch** with the value the exchange actually has. Typing a header or parameter name fills in the exchange's
value; a JSONPath or XPath fills in the extracted value, or shows the
parse error inline.

### Body conditions

**Request Body**, **Request Body JSON** and **Request Body XML** are the
three conditions that read the request body, and they work differently
from the others:

- They need **Allow body matching** turned on in the tenant's
  [**Proxy Settings**](app:/tenants/{tenant}?tenants_tab=settings)
  ([Request body matching and inspection](tenant-settings.md#request-body-matching-and-inspection)).
  It is off by default, and while it is off a body condition never
  matches, so the test never matches. The editor says so under the
  conditions and links to the setting.
- They need at least one other enabled condition (method, host, path,
  header or query), or an exact **Host** (`api.example.com`, not
  `*.example.com` or a pattern). A mock or spy whose only enabled
  conditions are body conditions, with no exact host, is refused on
  save, so that the proxy only reads request bodies for requests that
  can match.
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

The middle column is **Mock Response** for a mock, or **Response
Assertions** for a spy; both also get **Request Assertions**. A spy keeps the status code it was created with, which
the staleness check compares against; only a mock's can be edited.

### Editing the mock response

**Mock Response** holds **Status Code** (200 to 599),
**Response Delay (ms)** (0 to 60000 in the form), **Serve compressed
as** (**Not compressed**, gzip, br, zstd, deflate or **Negotiate with
client**), **Response Headers** and **Response Body**. **Add Header**
adds a row; a row whose checkbox is off is dropped when you save, so
untick to delete. With a linked exchange, a header's name field suggests
the names of its recorded response headers. Names that look like credentials are shown as
password fields with an eye toggle; a value the tenant masks is handled
as described under [masked values in a test](#masked-values-in-a-test). An invalid name refuses the save,
and so does a reserved one: `content-length`, `transfer-encoding`,
`date`, `connection`, `keep-alive`, `host`, `upgrade`, `te`,
`trailer`, `proxy-connection`, `proxy-authenticate`,
`proxy-authorization` and anything starting `alternera-proxy-`. Those
are dropped when a mock is created from an exchange, as are redacted
values, the tenant's `strip_mock_response_headers` list and a
`content-encoding` for a body the recorder decompressed. The body is
edited inline with a **Format** button for JSON, XML or HTML; a body
stored as a file (anything over 64 KB) shows a **Stored as file**
badge, **Download**, the first 4 KB as a preview and a **Replace body**
box. **Upload file as body** replaces the body on save with a file of
up to 100 MB, one at a time; saving waits for the upload to finish. A
browser type of `application/octet-stream` never becomes the content
type. **Repopulate** (mocks with a linked exchange, after a
confirmation) reloads the status, headers, coding and body from the
live exchange and keeps conditions, assertions, name, labels and
priority; when the exchange is no longer recorded it says so in a toast
and changes nothing.

Assertions form a tree of groups combined with **AND** / **OR**, with
a **NOT** toggle on the root and an enable checkbox and **Remove
Group** on nested groups. Each assertion has an enable checkbox, a
type, an operator, a value, an optional description and a live
**Pass** / **Fail** chip evaluated against the linked exchange (or the
test's own stored request and response); a disabled assertion shows
Pass. The types and the operators the editor offers:

| Type | Operators |
|------|-----------|
| `status_code` | equals, not_equals, one_of (comma-separated), in_range |
| `response_time` | less_than, less_than_or_equal, in milliseconds |
| `response_header`, `request_header` | exists, not_exists, equals, contains, matches_regex |
| `response_body` | equals, contains, json_path_equals, json_schema |
| `request_body` | is_empty, not_empty, equals, contains, matches_regex, json_path_equals, json_schema |
| `request_method` | equals, one_of |
| `request_query` | exists, not_exists, equals, contains |

Header names are matched case-insensitively and values
case-sensitively. A body **equals** can list **Ignore fields** (JSONPath
expressions dropped from both sides) and **Normalize JSON before
comparison**; either switches the comparison to parsed JSON. With a
linked exchange, the JSONPath of a **json_path_equals** and the **Ignore
fields** suggest the key paths of the recorded body on that side (names
only, never values); in **Ignore fields** a pick completes the path the
cursor is in and leaves the rest of the list as it is. **+ Add
Assertion** prefills from the linked exchange: the request body, else
the method, on the request side; the response body on the response
side. A disabled assertion or group is skipped; an empty group passes.

```json
{
  "combinator": "and",
  "assertions": [
    {"type": "status_code", "operator": "one_of", "value": [200, 201]},
    {"type": "response_header", "operator": "equals",
     "header_name": "content-type", "value": "application/json"},
    {"type": "response_time", "operator": "less_than", "value": 500}
  ]
}
```


### Masked values in a test

A test stores what was recorded: a mock has to serve the real response
and a probe has to send the real credentials. What the tenant
[masks](recording.md#masking) is hidden when the test is shown, in the
editor, in the tests list, in execution details, in the update review
and in the version history, and the stored value is not sent to the
browser.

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

A member who may see them gets the same masked view first. The eye on a
row shows its value, and **Show masked content** under a body shows the
stored body and unlocks it for editing. In the read-only views, the
tests list, execution details, update review and version history, such
a member sees the stored values.

Two things are not hidden. A binary body cannot be masked. And a mock
serves its stored response to every client whose request matches, which
is what it is for.

### Diff ignore rules

A saved mock also has a collapsed **Diff Ignore Rules** panel with a
count badge — **Body Ignore Rules**, **Header Ignore Rules** and
**Status Code Ignore Rules**, each entry with its reason and a
**Remove** button. Rules are added with **Ignore** and **Ignore for all
tests** in the review views
([Accepting and ignoring](staleness.md#accepting-and-ignoring)). Removing a rule
changes the draft, like any other edit, and is stored with **Save**.

**Save** stores the test and invalidates the matcher's
per-tenant cache, so the change applies to the next matching request in
interpreted mode. With an active compiled version only the enabled
flag reaches the compiled matcher; changed conditions, responses and
assertions wait for a recompile, and the editor does not warn about
this.

### The Text layout

**Text** shows the test as YAML: what it is (`name`, `type`, `enabled`,
`priority`, `description`), what it matches (`host_pattern`, `labels`,
`conditions`), the request it was made from (`request_headers`,
`query_params`, `request_content_type`, `request_text_body`), what it
answers (`status_code`, `response_headers`, the body, `response_script`,
`response_delay_ms`, `answer_over_pipeline`) and what it checks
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
the code editor's own completions. Where the
[assistant](assistant.md) runs on an API backend for you and neither the
tenant nor you switched it off, **Suggest** (or **Alt**+**\\**) asks it
for the text at the cursor, as in a pipeline's
[Text layout](pipelines.md): it shows dimmed until **Tab** takes it.

A change goes into the draft as you type, as a change in the form does.
Text that cannot be read (broken YAML, a field a test does not have, a
priority that is not a number) changes nothing: a red dot in the margin
marks its line, and the reason is written at the line's end; a bracket
or quote left open is marked where it opened. Such text is not in the
draft yet, so the browser asks before you reload or leave the page while
it stands. What **Save** would refuse
(a status outside 200–599, a host that is not a host) is marked on its
line too, but does not hold the change back. Values the tenant masks
read masked, as they do in Parallel until you reveal them: left as they
are they keep the stored value. Comments and the order you wrote the
keys in are not kept: when someone else in the draft changes the test,
or you use the heading's **Enabled** switch, the text is written out
again.

The layout you pick is part of the address (`?test_layout=parallel` or
`text`) and goes along as you move around the app, so a reload, a link
you share and the next test you open use the same one. With no layout
in the address, the test opens in your **Default editor layout**
([Your account](your-account.md#timezone-and-monitor-pausing)).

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
editing**, **Discard and close**, **Close and keep the draft**, or **Save
and close**. A test never saved has no draft to come back to, so it
offers only to keep editing, discard it or save it. If the test is saved
somewhere else while you edit (another person, an assistant using
`update_test`, an import), the editor says so under **Saved outside this
editor**, and **Save** waits until you choose **Take theirs** or
**Overwrite**.

Several people, and assistants using the MCP tools, can edit one test at
the same time, as described for
[pipelines](pipelines.md#editing-together): everyone's chips in the
heading, who is in which field and who is typing, their pointers and
cursors, **Changes in this draft** and the **Activity** panel. Nothing is
locked, and when two people change the same field the later change
wins. What counts as one field: each field of the form, each condition,
each response header row, and each request header or query parameter by
its name. One person adding a response header while another types in
an existing one changes neither's work. Without the licence for
collaborative editing one person edits a test at a time and anyone else
watches. Members who may not change tests always watch: the form is
read-only and has no **Save**.

The draft keeps the test's real values. Someone who sees a value masked
sees it masked in the draft too, also under **Changes in this draft**,
and a masked value is only written when that person replaces it.

## Executions

Every run of a test is recorded as an execution: a mock answering, or a
spy evaluating its assertions on the answer the client got. A request a
mock answered and a spy watched leaves one of each, both linked to the
exchange, which is marked failed when either failed. The [**Executions**](app:/tests?tests_tab=executions) tab
lists them, fifty per page, with filters **Test Name** (any part of the
name, ignoring case), **Result** (All
Results, Success, Failure, Error,
Timeout), **Type** (All Types, Mock, Spy) and **Time Range** from **Last 5 minutes** to **Last 7 days**
plus **Custom Range** with **From Date** / **To Date**; the default is
**Last 1 hour**, and **Clear** resets the other three but not the
range. **Refresh** is disabled while the custom dates are invalid.
New rows arrive live on page 1 when they pass the filters; on a later
page a banner counts them and offers **Go to Page 1**. **Pause**
freezes the window and counts arrivals as **N pending**; **Resume**
reloads. The filters, the time range, the page and the expanded rows
are kept in the URL, so a reload or a shared link shows the same
executions; they are the tab's own and do not change the tests list's
filters. A filter, time range or **Clear** goes back to page 1, and a
page past the end shows the last one.

The **Executions** tab of the [test editor](#the-test-editor) lists one
test's runs in a time range, newest first and 20 a page: the result in
words, when it ran, what triggered it and how long it took. The range is
**Today** by default, ‹ › step to the window before or after, and
**Custom Range** takes two dates; the range stays with the open editor. Mocks and spies run on the traffic they
match, so they read **Traffic**; a probe says how it was started. The list
is read as the tab opens, and **Refresh** reads it again; a read that
takes too long asks for a shorter range. Select a row for
that execution's details.

| Column       | Meaning                                                                         |
|--------------|---------------------------------------------------------------------------------|
| **Time**     | When the execution was recorded, in your timezone                               |
| **Test**     | The test's name, or the name recorded at match time once the test is deleted   |
| **Type**     | Mock or Spy                                                                     |
| **Result**   | **Success**, **Failure** (an assertion did not hold), **Error**, **Timeout**    |
| **Mode**     | **Compiled v3** or **Interpreted**; a dash on rows recorded before the mode was captured |
| **Duration** | Matching plus execution time, with the split beneath; a mock's configured delay is shown separately in amber and is not part of the total |

Expanding a row shows **Test Information** (the name, **Match Type:**
`header` or `conditions`, and **Triggered By:**) beside **Timing**
(executed at, matching, execution, total, response delay, response
time), then **Failure Reason**, the **Request** and **Response**
snapshots with headers and a body preview, and **Assertion Results**
with expected and actual values and a diff. A failure whose two sides
are identical apart from whitespace says so and offers **Enable JSON
normalization**; a real difference offers **Update assertion to match
actual**. **View Exchange** opens the exchange in [Search](app:/search)
(in the [Workbench](getting-started.md#the-workbench) a row opens as an
execution tab instead, whose **View Exchange** opens the exchange as a
tab) and **Show in Test** opens that run in the editor; closing it comes back to this tab
with its filters and expanded rows.

Executions are kept for the tenant's `test_executions_retention`
number of partition periods, 0 meaning forever
([Retention](tenant-settings.md#retention)), and are readable over
JSON:API at `/api/json/tenants/:tenant_id/test-executions`.

## History

Every save of a test is kept as a version; only the fields that changed
are stored, and the bookkeeping the staleness checker writes creates
none. With the `version_history` gate, **History** on a row (or
`/tests/<id>/history`) opens the **Version History** modal — without
the gate the address silently returns to the
[list](app:/tests?tests_tab=mocks_spies) — and the editor has its own
**History** tab. There the versions are in a column, newest first and 20 a page, as
revisions numbered from 1. Click one to see the whole test as it was
then, as read-only text; **Restore revision** saves that version as the
test, which becomes a new revision, so nothing is lost. Tick two, on any pages, to see a
line diff of them as whole tests, with the fields that differ above it.
Masked values stay masked in both. Each entry shows the
action, how many fields it changed and when; expanding it lists the
fields. No user is shown. Tick two entries and **Compare Selected** to
diff them oldest first; ticking a third drops one of the two, not
necessarily the older. **Restore this version** re-applies the fields
that version recorded (never the id, tenant or type) as a new version,
after a confirmation, so nothing is lost; a deletion entry has no
Restore. **Load more...** fetches twenty more.
