---
title: Pipeline tests
section: Testing
order: 21
summary: Keep a recorded request with what the pipelines did to it, replay it through the pipelines without reaching the upstream, and review what changed.
verified: "0.1.0"
---

A **pipeline test** keeps one recorded request with everything the
pipelines needed to answer it: the request as the client sent it, the
upstream's answer as the upstream sent it, and the answer to every call
a Request step made. Its expectations are what the pipelines did with
them: what went upstream, what the client got, which pipeline answered
or forwarded, and the store writes. Running the test replays the request
through the pipelines inside the proxy, with the recorded answers
standing in for the upstream and the calls, and compares the outcome
with the expectations. Nothing is sent or recorded, and the tenant's
stores are left as they were.

## Saving a test

Open an exchange a pipeline ran on, on the monitor's
[**HTTP**](app:/monitor?monitor_tab=http) tab or in
[**Search**](app:/search?search_type=http), and pick **Save as pipeline
test** in its **Actions** menu (tenant admins and test admins, and only
on an exchange at least one pipeline applied to). The test belongs to
one pipeline: when several ran (a wrapper and the endpoint inside it), a
dialog lists them with the innermost, the one that made the response,
preselected. A notice links to the pipeline's editor. The preview's
**Save as pipeline test** saves it for the pipeline being edited.

Saving runs the test once on the saved pipelines and takes that run,
not the live recording, as the expectations. It is refused, with the
reason, for an exchange that did not complete, has no final status, or
that the saved pipelines no longer apply to.

A body over 64 KB is recorded whole only for a host on the **Large
payload file storage** card of the tenant's
[**Storage**](app:/tenants/{tenant}?tenants_tab=storage) page, or when a
[Configuration step](pipelines.md#the-configuration-plugin) keeps
large bodies in files; elsewhere the recording keeps its first 64 KB
([storing large bodies](recording.md#storing-and-downloading-large-bodies)). When the request body,
the upstream's answer or a call's answer was recorded only in part, the
test is still saved, with the part that was kept, and the notice warns:
the test runs on that part, so it may not behave as the real traffic
did. The editor shows the same warning above that body until you
replace it with the whole one. To get the whole body from traffic
instead, list the host, send the request again and save the test from
the new exchange.

A test's request body is text. An exchange whose request body is binary
(an image, a file upload, any bytes that are not UTF-8 text) cannot be
saved as a test, and the save says so. The answers have no such limit:
a binary answer is kept as recorded.

A header recorded as `[REDACTED]` stays so in the test. When a step
reads it (a condition, a Script, any step whose outcome depends on it),
the test warns, naming the header: it runs on the placeholder, not the
value the client sent.

## From live traffic

A client can save pipeline tests as it runs, with the headers a mock is
captured with ([creating tests with
headers](tests.md#creating-tests-with-headers)):
`ALTERNERA-PROXY-TEST-CREATE: pipeline` beside an
`ALTERNERA-PROXY-TEST-ID`, alone or in a list with `mock` and `spy`. The
same proxy-user opt-in, tenant switches and `-INCLUDE-URL`,
`-EXCLUDE-URL` and `-MAX-DEPTH` filters apply.

The test is saved as **Save as pipeline test** saves one, owned by the
innermost pipeline that applied, with the test id as its capture id
(not as a header of its input) and every other `ALTERNERA-PROXY-*`
header except `ALTERNERA-PROXY-DEPTH` as a label. Only the request
entering the pipelines needs the header: its Request steps' calls
become the stubs. A request no pipeline applied to saves nothing, and a
test with the same owner, capture id and input is not saved twice, so a
run can be repeated. When a pipeline answered without the upstream,
only the pipeline test is saved: a `mock` or `spy` in the same header
has no upstream answer to build from.

`ALTERNERA-PROXY-TEST-UPDATE: pipeline` refreshes the tests saved with
that id for the same request (same owner, method, URL, headers and
body): their recorded answers become the new exchange's and the new
outcome their expectations, at once. A changed request matches none;
send it with CREATE to save a new test.
`ALTERNERA-PROXY-TEST-DELETE: pipeline` removes every pipeline test
saved with that id.

## Running tests in the editor

**Tests** in the editor's heading, beside **History**, opens the
**Tests** panel under the editor: the pipeline's tests by name, with the
request's method and path. **Run all** runs every enabled test and a
test's **Run** runs one, on the pipeline as it stands in the editor,
saved or not, among the tenant's other pipelines as saved. A run of the
draft is not stored. Each outcome is a pill in words (a pass blue, a
failure orange):

- **Passed**: every expectation held.
- **Failed**: at least one did not; a table lists each, with expected,
  actual and why they differ (for a JSON body, the paths that differ).
- **Stopped matching**: the request no longer matches, so the pipeline
  never ran; the panel names the condition, or the host pattern, that
  fails, or the pipeline that ran first and forwarded the request.
- **Answered by another pipeline**: one earlier in the cascade answered
  first; the panel names it and the step.
- **Pipeline disabled**: not run; neither a pass nor a failure.
- **Error**: the run could not complete, for instance because a step
  made a call the test has no recorded answer for.

### Masked values in a run

Someone who sees recorded values [masked](recording.md#masking) still
sees a failure's expected and actual values, each as `masked:` and
eight characters. The same value gives the same characters, and the
characters say nothing about the value, so a failure tells a header
that changed from one that kept its value, or from one that is gone
(**(none)**), without showing either. The test itself reads the same
way in its tab. The AI assistant reads masked values by the same
characters ([using MCP](mcp.md)).

## Auto-test

The **Auto-test** switch in the panel's heading reruns every enabled
test on the draft half a second after your last change; turning it on
runs them at once. While it is on, the **Tests** button carries a badge
even with the panel closed: the passing count with a tick, the failing
count, or **running…**. It stores nothing, and is off whenever the
editor opens.

## Accept new result

When a test fails because the pipeline was changed on purpose, **Accept
new result** makes the run's result the test's expectations and runs it
again. The result is the editor's pipeline, saved or not: accept it from
a draft you then discard, and the test fails against the saved pipeline.
A test the panel has not run has nothing to accept. Tenant admins and
test admins can accept and delete (the trash button); every member who
can open the editor can run tests.

## Editing and writing tests

With the [Workbench](getting-started.md#the-workbench) on, a test is
edited, or written by hand, in a Workbench tab of its own: the pencil on
a test's row opens it, and **New test** beside **Run all** opens a new
one (a GET of the pipeline's host, an upstream answer of 200 and an
answer for each call its Request steps make). Both are for tenant admins
and test admins.

The tab's heading holds the test's name, its pipeline (which opens that
pipeline's editor), the **Enabled** switch and the labels (each a chip
with ×; **+ label** adds one). Its tabs:

- **Request**: the method, URL, headers and body sent.
- **Answers**: the upstream's answer and each call's (status, headers,
  body). A call answer names its step, which of its calls it answers, and
  the method and URL; **+ Add call answer** adds the next call of a
  Request step. An answer recorded as binary or into a file is kept as
  recorded and not editable.
- **Store seed**: the store entries the run starts with: store, key,
  value as JSON, age and TTL.
- **Expectations**: the assertions, as the Tests page's editor builds
  them. A step's assertions are written on the flow ([tests in the
  flow](pipelines.md#tests-in-the-flow)); here they are listed and kept on save.
- **Ignore**: header names and JSON body paths every comparison leaves
  out.

**Run** runs the tab's unsaved test against the saved pipelines, or the
pipeline's draft when its editor is open beside it with unsaved
changes; **Last run** says which, gives the outcome with how many
assertions held, and lists each failure. **Ignore this header** on a
failing header, or **Ignore** on a failing JSON body path, adds it to
**Ignore**. **Take result as expectations** adopts the last run. **Save**
stores the test, which needs expectations (run it, then take its
result); it is refused, keeping your changes, when someone else saved
the test after the tab read it. **Discard** goes back to the test as
read; closing with unsaved changes asks first, and a page reload loses
them. A member who may not change tests, or sees recorded values masked,
gets the test read-only and masked, without **Run** or **Save**.

## Call tests

A [private pipeline](pipelines.md#private-pipelines) takes no request
of its own, so its tests are **call tests**: the test runs the pipeline
as a step of another calls it, and checks what the call did. Any
pipeline another one calls can have them.

- **Save as test** on the pipeline's **Tests** tab makes one from the
  call the preview runs: the request the caller's exchange came with,
  the parameters and context the preview passes, and the answers the
  pipeline's own Request steps got. On an exchange's **Save as pipeline
  test**, the pipelines a step called are offered after those that
  matched. The test starts from the request (method, URL, headers) and
  the context as the call found them, after the caller's earlier steps
  had changed them; the body is the one the exchange came with, and a
  script's calls start from the exchange's request. When the step called
  it several times (a **For each**, a script), the test is the call its
  execution holds (the first that failed, else the first), and its name
  says how many there were.
- **New test** on a private pipeline writes one with a row for each
  parameter, its default filled in.

In the editor, picking **Call in** on the flow shows **Parameters** and
**Context** above the request the call runs on. A call test has no
upstream answer, since a call never reaches the upstream, and no
**Answered by**. Its expectations add two kinds:

- **Call outcome**: `returned`, `answered` (a step of the call answered
  the request itself, as a Respond does) or `failed`, with the error's
  type (such as `input_error` for a missing required parameter; blank
  takes any failure). A failure is a result like any other, so a test
  can expect one.
- **Call result**: the value the call returned, compared as a response
  body is (equals, contains, JSONPath equals, JSON schema).

The request checks (method, URL, headers, body) read the request as the
call left it. Saving takes the outcome, the result and only what the
call changed in the request: its method, URL, body, the headers it set
and the headers it removed (checked absent). **Last run** says how the call ended and shows
what it returned ("The call returned nothing." when it returned no value).
In a call, a step of the pipeline's Implementation that would write the
response, such as a Script returning a value, writes the request body
instead, so it does not run when the request has no body: give the test a
POST with a body to test it, or end the pipeline with a **Return**. The
test list marks a call test **call**, with the parameters it passes.

## Reviewing failures

**Review failures** walks the tests whose latest stored run failed, one
by one, as the Tests page's failure review does. It opens from the
**Tests** panel (this pipeline's tests), beside **Run all tests** on the
Pipelines page (every test), from a tree node's actions (the tests under
it), and as **Review N failures** after the flow's tabs (unless the
draft has unsaved changes; closing it returns to that tab). It is for
tenant admins and test admins.

Opening it first runs and stores the tests in its scope on the saved
pipelines, so it shows what fails now, if there are at most 50; above
that it goes by the latest stored run. Each test runs again as it opens.
It is laid out as the Tests page's **Review Changes**: a page per step
that failed and the response last, with **Next** and **Previous** going
through a test's pages before the next test. A page shows **Headers
Changed**, **Body Changed** and whatever else failed, a spy under its
step's name (**Output of transform-1 · Transform changed**), with the
**Diff** of expected against actual; a spy on a step that did not run
says why instead (the step is disabled, it was skipped and the reason,
its pipeline did not run on the request, or the run never reached it:
a step answered first, it is not in the pipeline, or it is on a path
the run did not take). What you handled stays, greyed and marked
**Updated** or **Covered by ignore rules**. A test that passes now says
so. For one that still fails:

- **Accept** on a header, **Update test headers**, **Update test body**
  and a section's **Accept** take the new value for those expectations;
  **Update test with all changes** and **Accept new result** take the
  whole result.
- **Ignore this field** leaves a header or a JSON body field out from
  now on, in this test or (a body field, by a tenant admin) in every
  test of the tenant, mocks included.
- **Next** leaves it failing.

Past the last test the review says **All failures handled**, or how
many of its tests still fail (a test not opened counts), with
**Previous** to go back to them.

After a verdict the pipeline's tests run again and are stored, so the
badges follow; a field ignored tenant-wide changes other pipelines'
tests at their next run. A verdict is refused, naming who, when someone
else changed the test after it opened (it reopens as it now stands), and
**Accept new result** is refused when the pipeline was saved after the
run shown (the test reruns on the saved pipeline). A verdict in the same
review elsewhere reopens the test here, and others in the review show as
chips in its heading with the test each is on.

## Stale answers

A test's recorded answers age as the upstream changes. **Check
staleness** on a test compares them with traffic recorded since, as a
mock is checked ([test staleness](staleness.md)): the same method, host,
path, query and, for POST, PUT and PATCH, body, from the last day by
default. The upstream's answer is compared as the upstream sent it,
before response steps changed it. Where staleness scanning is licensed,
the scheduled scan checks tests too.

A test with a changed answer gets an **Update** badge, and its pipeline
and tree group count them. **Review N updates** (in the panel, beside
**Review failures** on the Pipelines page, or in a tree node's actions)
walks them, with the change in status, headers and body:

- **Update the saved answer** makes the new answer the recorded one and
  reruns the test; a changed outcome then shows in **Review failures**.
- **Ignore this field** leaves a header or JSON body field out, in this
  test or (a body field) every test of the tenant; the update goes once
  the rule covers it all.
- **Dismiss** leaves the answer as it is.

## Stored runs

A run of the saved pipelines is stored: when, who started it, what it
covered, and per test the outcome and the version of the owning
pipeline. Every member who can open the editor can start one, since it
changes nothing but its own record:

- **Run all tests**, at the top of the [Pipelines page](app:/pipelines):
  every pipeline's enabled tests.
- **Run tests**, among a group's buttons in the list's
  [tree](pipelines.md#grouping-and-filtering-the-list): the pipelines carrying the
  group's key and value, those of the groups above it and the page's
  label chips (**(no key)** stands for pipelines without that key); a
  pipeline under several groups runs once.
- **Run and save**, in the editor's **Tests** panel: the pipeline being
  edited.

All three test the saved pipelines, never a draft, and a toast reports
the outcome. Saving a pipeline also runs and stores its enabled tests,
unless it has more than 50, in which case none run. Stored runs are
removed after the tenant's retention for test executions.

Each pipeline in the list (tree and table) shows how its enabled tests
fared in their latest stored run: **3 passed** in blue, **1 failed** in
orange (stopped matching and answered by another pipeline count as
failed), **1 error**, and **2 not run** for tests no stored run covered.
A disabled pipeline's tests show **pipeline disabled**. A tree group
shows **2 failing** for the failures and errors under it. The list
follows every stored run as it finishes. In the editor's **Tests** panel
each test shows its stored result (**saved**) beside the draft's
(**draft**), summed above as **Saved: 3 passing · Draft: 1 failing**. On
the flow's **Tests** tab, **Last stored run** shows until a run finishes
there, and **Review failures** turns red with a count while tests fail.

## A test's history

A test's **History** lists its last 20 stored results, newest first:
when, the outcome, and the pipeline version it ran against (**version
13, saved** with that version's time), so you can see which saved
change broke it. A run of a pipeline with no saved version reads
**unsaved version**; draft runs are not listed. Where version history is
licensed, a row also names who saved that version, and **Changes** opens
it in the editor's **History** panel unfolded (only a version among the
panel's loaded pages; **Load more...** reaches older ones).

## Schedules [pro]

A schedule runs a pipeline's tests, or a tree group's, unattended, as a
stored run started by the schedule. It is a cron expression read in UTC
(minute, hour, day of month, month, day of week): `0 * * * *` hourly,
`*/15 * * * *` every 15 minutes, `0 6 * * 1-5` at 06:00 on weekdays.
The proxy checks schedules once a minute and starts each one matching
that minute.

- **Set schedule** in the editor's **Tests** panel schedules a saved
  pipeline; the panel then shows the expression, enabled or paused, and
  the last run, with **Edit schedule** and **Remove**.
- **Schedule tests…**, the clock among a group's buttons in the
  [tree](pipelines.md#grouping-and-filtering-the-list), schedules what that group's
  **Run tests** runs, without the page's label chips. A scheduled group
  shows a clock beside its count (grey while paused; hover for the
  expression).

The form's **Enabled** switch pauses a schedule. An expression the proxy
cannot read is refused with the reason. Tenant admins and test admins
manage schedules; others see them read-only. Without the licence a
schedule can still be set and is kept, as the form says, but does not
run; running tests by hand is not gated.

## Over the API and MCP

All of this works under `/tenants/:tenant_id/pipeline-tests` on the
[API](api.md) and as MCP tools ([using MCP](mcp.md)): list, read, save
from an exchange, change and delete tests; run tests on the saved
pipelines (stored, started by the API; the answer waits, so a run takes
at most 100 tests: run a pipeline or a label at a time) or on a draft
given in the request (not stored); read stored runs under
`…/pipeline-test-runs` and a test's history; and take the review's
actions (accept, ignore a field, check staleness and update, ignore or
dismiss). Saving from an exchange for a pipeline a step called on it
makes a call test. Schedules are under `…/pipeline-test-schedules`. The roles are
the editor's, and recorded values come back masked as the monitor shows
them to you. Both are listed in the [MCP tools](reference-mcp-tools.md)
and [JSON:API routes](reference-json-api.md) reference.
