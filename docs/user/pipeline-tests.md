---
title: Pipeline tests
section: Testing
order: 21
summary: Keep a recorded request with what the pipelines did to it, replay it through the pipelines without reaching the upstream, and review what changed.
verified: "0.9.0"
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
test** in its **Actions** menu (tenant admins and developers, and only
on an exchange at least one pipeline applied to). The test belongs to
one pipeline: when several ran (a wrapper and the endpoint inside it), a
dialog lists them with the innermost, the one that made the response,
preselected. A notice links to the pipeline's editor. The preview's
**Save as pipeline test** saves it for the pipeline being edited, and
so does **Save as test** on the flow's **Tests** tab, on the exchange
the preview runs on: that may be one the pipeline never ran on, such as
the exchange a pipeline was created from, as long as the pipeline
matches its request.

In the flow, **Save as test** on the **Executions** tab's **Execution**
panel saves a test of the pipeline from the execution you picked, and
the flow moves to **Tests** with the new test picked
([executions in the flow](pipelines.md#executions-in-the-flow)).

A pipeline execution shown anywhere else has **Save as test** too: an
expanded row of the Pipelines page's
[**Executions**](app:/pipelines?pipelines_tab=executions) tab and of
[**Search**](app:/search?search_type=pipeline_executions)'s, and each
pipeline's card in the **Pipeline Executions** dialog an exchange opens
(from the monitor, Search or the Workbench).
The test belongs to that execution's pipeline (for a pipeline a step
called, it is a call test), and a notice links to it in the flow's
**Tests**. Members who may not write tests are told so and nothing is
saved.

Saving runs the test once on the saved pipelines and takes that run,
not the live recording, as the expectations. It is refused, with the
reason, for an exchange that did not complete, has no final status, or
that the saved pipelines no longer apply to.

Saving then runs the test a second time. A header or a JSON body field
that came out different (a generated request id, a timestamp) is a
value the pipeline makes anew on every run, so the test ignores it: the
rule is on the test's **Ignore** tab, with the reason **Changes on every
run**, and can be removed there. A header rule covers only the side
that changed: a request id made anew on the response leaves a request
header of the same name checked. The **Ignore** tab marks such a rule
**response only** (or **request only**); **Both sides** widens it, and
so does pressing Ignore in a review on that header's other side. A test saved by capture skips this
second run.

A body over 64 KB is recorded whole only for a host on the **Large
payload file storage** card of the tenant's
[**Storage**](app:/tenants/{tenant}?tenants_tab=storage) section, or when a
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

A test's request body is text. Its request and answer bodies have
**Find in body**, which marks every match of what you type, and so does
the result a step's call returned on a run. An exchange whose request body is binary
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
`ALTERNERA-TEST-CREATE: pipeline` beside an
`ALTERNERA-TEST-ID`, alone or in a list with `mock` and `spy`. The
same client opt-in, tenant switches and `-INCLUDE-URL`,
`-EXCLUDE-URL` and `-MAX-DEPTH` filters apply.

The test is saved as **Save as pipeline test** saves one, owned by the
innermost pipeline that applied, with the test id as its capture id
(not as a header of its input) and every other `ALTERNERA-*`
header except `ALTERNERA-DEPTH` as a label. Only the request
entering the pipelines needs the header: its Request steps' calls
become the stubs. A request no pipeline applied to saves nothing, and a
test with the same owner, capture id and input is not saved twice, so a
run can be repeated. When a pipeline answered without the upstream,
only the pipeline test is saved: a `mock` or `spy` in the same header
has no upstream answer to build from.

`ALTERNERA-TEST-UPDATE: pipeline` refreshes the tests saved with
that id for the same request (same owner, method, URL, headers and
body): their recorded answers become the new exchange's and the new
outcome their expectations, at once. A changed request matches none;
send it with CREATE to save a new test.
`ALTERNERA-TEST-DELETE: pipeline` removes every pipeline test
saved with that id.

## Running tests

The flow's **Tests** tab ([tests in the
flow](pipelines.md#tests-in-the-flow)) lists the pipeline's tests by
name and runs every enabled one on the pipeline as the flow draws it,
saved or not, among the tenant's other pipelines as saved: when you open
the tab and after every draft change; **Run again** runs them anyway. A
run of the draft is not stored. Each outcome is a pill in words (a pass
blue, a failure orange):

- **Passed**: every expectation held.
- **Failed**: at least one did not; a table lists each, with expected,
  actual and why they differ (for a JSON body, the paths that differ).
- **Stopped matching**: the request no longer matches, so the pipeline
  never ran; the test's details name the condition, or the host
  pattern, that fails, or the pipeline that ran first and forwarded the
  request.
- **Answered by another pipeline**: one earlier in the cascade answered
  first; the test's details name it and the step.
- **Pipeline disabled**: not run; neither a pass nor a failure.
- **Error**: the run could not complete, for instance because a step
  made a call the test has no recorded answer for.

Each test's row also says how long its last run took. Under **Last
run**, the picked test's sidebar breaks that time down: **Setup**
(seeding the stores, reading the recorded calls and getting the
pipelines that made them ready, building the request),
**Matching** (trying the tenant's pipelines against the request),
**Preparing** (getting the pipelines that matched ready to run),
**Request head** and **Request body** (running their request steps; a
flow whose steps read the request body runs them with the body),
**Response** (the recorded upstream answering, then the response
steps), **Collecting** (reading back the run's call answer and the
store writes it made), **Assertions** (comparing the
run with the test's expectations) and **Other**, the rest of the run's
own cost. A run that stopped at its time limit has only the total.
With a step picked on the diagram, the sidebar has two tabs: **Test**,
which shows this breakdown and the rest of the test's own part, and the
step's part of the test.

### Masked values in a run

Someone who sees recorded values [masked](recording.md#masking) still
sees a failure's expected and actual values, each as `masked:` and
eight characters. The same value gives the same characters, and the
characters say nothing about the value, so a failure tells a header
that changed from one that kept its value, or from one that is gone
(**(none)**), without showing either. The test itself reads the same
way in its tab. The AI assistant reads masked values by the same
characters ([using MCP](mcp.md)).

## Accept new result

When a test fails because the pipeline was changed on purpose, **Accept
new result** makes the run's result the test's expectations and runs it
again. The result is the pipeline as the flow draws it, saved or not:
accept it from a draft you then discard, and the test fails against the
saved pipeline. A test the tab has not run has nothing to accept. Tenant admins and
developers can accept and delete; every member who can open the flow
can run tests.

One failure can be fixed on its own, without the review or the editor.
In the picked test's run, in the strip under the diagram, and under the diff of a failed
expectation (the **Response** end, or a step's spy), **Accept** makes
the actual value that expectation's, and **Ignore header** or **Ignore**
a JSON path adds an ignore rule to the test. Each saves the test at once
and runs it again. They show to tenant admins and developers who see
the values, on a run of the saved pipeline, while no test is being
edited (there, **Accept recorded value** and **Ignore** change the draft
instead).

## Editing and writing tests

A test is edited, or written by hand, on the flow's **Tests** tab:
**Edit** in the picked test's details, or **New test** (a GET of the
pipeline's host, an upstream answer of 200 and an answer for each call
its Request steps make). The test's request, answers, store seed,
expectations and ignores are then edited in place
([tests in the flow](pipelines.md#tests-in-the-flow)). Both are for
tenant admins and developers.

## Failed calls and retries

A call's answer is one **attempt** of its Request step, and the step
judges it as it judges a live call. A status among the step's
`success_statuses` is the step's result. Any other status fails the step
with `http_status`: `error.status` holds the status and `error.response`
the answer's status, headers and body, so an **On error**, a catch and a
script's `err.response.body` see what they would see on live traffic.

When the step has a `retry` whose `on` covers the status, and whose
`when`, if it has one, finds its value in the answer's body, the run makes
the next attempt and takes the step's next answer, up to `max_attempts`,
without waiting out `delay_ms`. So a step's answers are numbered per
attempt, from 0: a step with two attempts that should succeed on the
second has the answers 0 (say a 500) and 1 (a 200). An attempt with no
answer left stops the run with an error naming the call; an answer is
never used twice. A later run of the same step (in a **For each**, or in
a pipeline called several times) goes on from the next unused answer.

The step's summary holds `attempts` and, under `calls`, each attempt's
status, so a **Step summary** expectation on the field `attempts` checks
that a retry ran. **Step called** counts runs of the step, not attempts:
a step that retried was called once.

A step that authorizes with an auth profile renews its token after a
401 and calls once more, as on live traffic, so a 401 to such a step
takes the next answer as that renewed call: 401 then 200 succeeds, and a
401 that should fail the step needs a second 401 after it. The renewed
call starts the step's retry afresh, and the token is renewed once.

A test saved from an exchange whose step retried or renewed its token
keeps every attempt's answer. When the step gave up with attempts left
(its time ran out before the next one, or an attempt never reached the
service), the test holds the last answer again for each attempt the step
still asks for, so it ends on the failure the exchange ended on, with
more attempts than were recorded. A redirect the step follows is not
replayed: the answer is taken as it stands.

A failed call's answer reaches the pipeline as the tenant's recording
would keep it: redacted headers, query parameters and body patterns show
the redaction marker, and the body is cut at the tenant's body
inspection limit.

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
flow's **Tests** tab (this pipeline's tests), on the Pipelines page
(every test; under **Needs attention** with a count while some fail) and
from a tree group's ⋮ menu (the tests under it). In the flow, **Tests** in
the sidebar says how many fail. From a flow
in the Workbench it opens over the Workbench, and closing it leaves you
on the flow's tab, whose tests then run again. It is for tenant admins
and developers.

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

- **Accept** on a header, **Accept all headers**, **Accept body**
  and a section's **Accept** take the new value for those expectations;
  **Accept all changes** and **Accept new result** take the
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
the scheduled scan checks tests too. A tenant can switch pipeline test
checks off ([switching checks off](staleness.md#switching-checks-off)).

An answer is compared on its **structure** by default, since a call's
answer is mostly a database row or the result of an upsert whose values
change with every call. What counts as a change:

- a status of another class (a 500 where a 200 was recorded is first a
  question about the status, as for a mock);
- a content type of another family (JSON where HTML was recorded);
- a JSON key path the answer gained or lost (array positions count as
  one; rows where the recorded answer had an empty list or `null` are no
  change of shape); a changed value is not;
- a **watched** response header that appeared or disappeared; its value
  is not compared, and no other header is.

A header is watched when the pipelines read it of that answer: a
`${steps.<id>.headers.<name>}` template, a location or step condition
naming the header, the Request step's own To row of a header, an On
error reading `${error.response.headers.<name>}`; for the upstream's
answer, a response header location or condition. A Script that reads a
step's headers (or `res.headers`) whole is not followed to a name. Add
more by hand per answer in the test's `staleness` setting.

To compare values as well, as a mock is compared, set the test's
comparison to full. The setting is part of the test's text (and of its
export), of the API's PATCH and of the assistant's `update_pipeline_test`:

```yaml
staleness:
  compare: full            # or structure, the default
  headers:
    upstream: [etag]       # the upstream's answer
    owner/fetch: [x-total] # the call of step fetch; another pipeline by its id
```

An update found while the test compared in full, or before structure
was the default, is dismissed at the next check when it shows no change
of structure ("Covered by structure-only comparison"); it cannot be
restored, change the comparison instead.

A test with a changed answer gets an **Update** badge, and its pipeline
and tree group count them. **Review N updates** (on the flow's **Tests** tab, beside
**Review failures** on the Pipelines page, or in a tree group's ⋮ menu)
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
- **Run tests**, in a group's ⋮ menu in the list's
  [tree](pipelines.md#grouping-and-filtering-the-list): the pipelines carrying the
  group's key and value, those of the groups above it and the page's
  label chips (**(no key)** stands for pipelines without that key); a
  pipeline under several groups runs once.
- **Run and save**, on the flow's **Tests** tab: the pipeline it
  shows.

All three test the saved pipelines, never unsaved changes, and a toast
reports the outcome. On a [request's draft](work.md#pipeline-drafts), **Run
and save** runs the draft as saved and stores the result with the draft,
which is the result the request counts. Saving a pipeline also runs and stores its enabled tests,
unless it has more than 50, in which case none run. Stored runs are
removed after the tenant's retention for test executions.

Each pipeline in the list (tree and table) shows how its enabled tests
fared in their latest stored run: **3 passed** in blue, **1 failed** in
orange (stopped matching and answered by another pipeline count as
failed), **1 error**, and **2 not run** for tests no stored run covered.
A disabled pipeline's tests show **pipeline disabled**. A tree group
shows **2 failing** for the failures and errors under it. The list
follows every stored run as it finishes. On
the flow's **Tests** tab, **Last stored run** shows until a run finishes
there, and **Review failures** turns red with a count while tests fail.

## A test's history

A test's **History** lists its last 20 stored results, newest first:
when, the outcome, the pipeline version it ran against and how long
the run took (**version
13, saved** with that version's time), so you can see which saved
change broke it. A run of a pipeline with no saved version reads
**unsaved version**; draft runs are not listed. Where version history is
licensed, a row also names who saved that version; the flow's
**History** tab shows what that version changed.

## What a test proves

When a [spec](specs.md) links to the pipeline, a picked test on the flow's
**Tests** tab has **Proves**: the scenarios the test is linked to, each a
link to the scenario in its spec. A tenant admin or a developer picks one
under **Scenario it proves** and presses **Add**; **Add another scenario**
opens the same for a test that has one. A link is taken away in the spec.

A test in a request's draft shows the scenarios of the request that name it.
They are named on the request, under
[Features](requests.md#features).

## Tests for an open request

A test written in a request's [draft of a
pipeline](pipelines.md#tests-in-a-requests-draft) belongs to that
request. It runs on the request's drafts, never with the pipeline's own
tests: not on a save of the pipeline, not on a schedule and not over the
API. The pipeline's **Tests** in the flow list such tests under **For
open requests**. A request's scenarios can name them as their proof.

## Schedules

A schedule runs a pipeline's tests, or a tree group's, unattended, as a
stored run started by the schedule. It is a cron expression read in UTC
(minute, hour, day of month, month, day of week): `0 * * * *` hourly,
`*/15 * * * *` every 15 minutes, `0 6 * * 1-5` at 06:00 on weekdays.
The proxy checks schedules once a minute and starts each one matching
that minute.

- **Schedule** on the flow's **Tests** tab schedules a saved
  pipeline; the tab then shows the expression, enabled or paused, and
  the last run, with **Edit schedule** and **Remove**.
- **Schedule tests…**, in a group's ⋮ menu in the
  [tree](pipelines.md#grouping-and-filtering-the-list), schedules what that group's
  **Run tests** runs, without the page's label chips. A scheduled group
  shows a clock beside its name (grey while paused; hover for the
  expression).

The form's **Enabled** switch pauses a schedule. An expression the proxy
cannot read is refused with the reason. Tenant admins and developers
manage schedules; others see them read-only.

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
the flow's, and recorded values come back masked as the monitor shows
them to you. Both are listed in the [MCP tools](reference-mcp-tools.md)
and [JSON:API routes](reference-json-api.md) reference.
