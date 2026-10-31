---
title: Mocks and spies
section: Traffic control
order: 11
summary: Answer matching requests from a stored response, or let them through and record what was sent.
verified: "0.1.0"
---

A **mock** answers a matching request from a stored response without
contacting the upstream. A **spy** lets the request through unchanged
and records an execution, with assertions on what the client sent. Both
are tests of type mock or spy and live on the
[**Mocks & Spies**](app:/tests?tests_tab=mocks_spies) tab of the
[Tests page](app:/tests).

## Walkthrough: mock an upstream

To answer for an upstream that is down, slow or not built yet (creating
a mock needs the `test_admin` or `tenant_admin` role, see
[who may create a test](tests.md#who-may-create-a-test)):

1. Send the request through the proxy once while the upstream still
   answers, so there is an exchange to copy.
2. On the monitor's [HTTP](app:/monitor?monitor_tab=http) tab expand the
   row and choose **Actions → Create Mock**. The editor opens with the
   method, the URL and the recorded response filled in
   ([creating a test from an exchange](tests.md#creating-a-test-from-an-exchange)).
3. Look at **Match Conditions**. Unless the recorded request carried a
   `ALTERNERA-PROXY-TEST-ID` header, the editor has added a condition on
   that header with a generated id, which no ordinary client sends:
   untick it, or remove it with its bin icon, to make the mock answer
   ordinary traffic — the method and URL conditions stay and keep the
   mock to this request — or keep it and have the client send the header
   ([selecting a mock with a header](#selecting-a-mock-with-a-header)).
4. Press **Save**. On a tenant with a compiled mock version
   active, compile and activate a new version first
   ([compiled mocks and spies](#compiled-mocks-and-spies)).
5. Repeat the request. The exchange's **Test** column shows a **Mock**
   badge that opens the execution, and the
   [Executions](tests.md#executions) tab lists the match under the
   mock's name
   ([checking that a mock answered](#checking-that-a-mock-answered)).

## Mock responses

### The list

The [tab's](app:/tests?tests_tab=mocks_spies) filter panel takes a
free-text **Search** (name, description or label), **Status** (Enabled
or Disabled), **Priority** (High 1–50,
Normal 51–150, Low above 150) and **Type** (Mocks or Spies). The table
shows **Name / Description**, **Type**, **Priority**, **Executions** (how
often the test matched) and **Status**, which toggles the test when
clicked. The **Tree** view groups tests by label keys, as the
[pipelines list](pipelines.md#the-pipelines-list) does.

Expanding a row shows the test's **ID**, labels and **Match
Conditions**, plus any pending update from the
[staleness checker](staleness.md#findings) with a **Review** button. The
**Actions** menu offers **Edit**, **History**, **Delete** and **Check
Staleness**.

### How a request is matched

A mock matches on its conditions. The [editor](app:/tests/new) offers
URL Pattern, Host Pattern, Path Pattern, Method, Protocol, Header, Query
Parameter, Port, Client IP, Proxy User, Request Body, Request Body JSON
and Request Body XML; every
enabled condition must hold. Condition values may contain
[variables](variables-and-auth-profiles.md#variables) written as
`{{NAME}}`.
What each condition compares and how its operators read is in
[The test editor](tests.md#the-test-editor); a condition means the same
on a mock, a spy and a [pipeline](pipelines.md#conditions).

The three Request Body conditions are evaluated only when **Allow body
matching** is on in the tenant's
[**Proxy Settings**](app:/tenants/{tenant}?tenants_tab=settings); it is
off by default, and a mock with a body condition never matches until it
is turned on. They also need at least one other condition, and they make
the proxy hold the request body in memory before the upstream sees the
request: see [Body conditions](tests.md#body-conditions).

Enabled tests are tried in **Priority** order (lowest number first,
then creation order) and the first match wins. Matching runs after the
request sides of the [pipelines](pipelines.md#how-pipelines-nest), on
the request as they left it with the client's address put back: the
scheme, host, port, path and query are the ones the client sent, so a
pipeline that rewrites the host, path, query or URL does not change what
the mock sees and a mock made from a recorded exchange still matches.
Headers a pipeline adds or changes, other than `Host`, are kept, so a
Header condition sees the pipeline's value. When the tenant has
compiled tests active, the same conditions are matched by a generated
module — see [Compiled mocks and spies](#compiled-mocks-and-spies).

A WebSocket handshake is matched like any other request: a mock whose
conditions it meets answers it, and the upgrade does not happen. A spy
that matches a handshake is evaluated against the answer the client got
(the `101`, or the response of an upstream that declined the upgrade)
and writes an execution like any other; its result headers are not added
to that response. The session's frames are recorded as for any WebSocket.
A mock cannot be made from a recorded handshake: its `101` is not a
final status, so the row's **Actions** menu offers **Create Spy** but not
**Create Mock**, and `ALTERNERA-PROXY-TEST-CREATE: mock` skips it.

A mock with no conditions at all never matches, but one whose
conditions are all unticked matches every request, so always leave at
least a **Method** and a **Path Pattern** enabled. A mock created
[from an exchange](tests.md#making-the-mock-answer-ordinary-traffic) or
with **New Mock** starts with a `ALTERNERA-PROXY-TEST-ID` header
condition that ordinary traffic does not satisfy.

### Selecting a mock with a header

A client can also select a mock explicitly with the
`ALTERNERA-PROXY-TEST-ID` header, and can create, update or delete mocks
from live traffic with `ALTERNERA-PROXY-TEST-CREATE`,
`ALTERNERA-PROXY-TEST-UPDATE` and `ALTERNERA-PROXY-TEST-DELETE` (value
`mock`, `spy` or `mock,spy`). Each of those is switched per tenant under
[Testing](tenant-settings.md#testing).

### What is served

The **Mock Response** section of the [editor](app:/tests/new) holds the
status code, the response headers and the **Response Body**. Two more
fields shape the answer:

- **Response Delay (ms)** — 0 to 60000; the proxy waits this long before
  answering.
- **Serve compressed as** — see [Compressed bodies](#compressed-bodies).
- **Response script** — see [A response script](#a-response-script).

The status code is a final status, 200 to 599. A `1xx` is an interim
answer that a client reads and then waits past for the real response,
which a mock never sends, so a save with one is refused, as is a value
past 599. A mock stored with one before this check was disabled when
the proxy was upgraded; it can still be renamed or deleted, and is
enabled again only with a final status.

A `204`, `205` or `304` answer is sent without a body, whatever the mock
holds or its script returns: those statuses carry no content.

### A response script

A mock answers with the same bytes every time unless it has a
**Response script**: Lua that runs on every serve and builds the answer
from the request. **Convert to script** writes the stored response out
as Lua, so the script is the mock and answers exactly what the stored
response did:

```lua
return {
  -- status = 200,
  -- headers = {},
  body = json.encode(obj(
    "id", 0,
    "status", "open"
  )),
}
```

Make it dynamic by replacing a value with an expression
(`"id", tonumber(req.query.id)`) or adding logic around it. The status
and headers are commented out, so the stored ones are sent; uncomment a
line to set the status or add or replace a header. A JSON body
becomes `obj(...)` and `arr(...)`, keeping its keys in order; other text
becomes a Lua string. A body that is binary, stored as a file, or larger
than half the 64 KB a script may hold is not written out: the script
leaves `body` out, so the stored body is sent, and can read it as
`res.body`. While a script exists the **Response Body** field is hidden: the
script holds the body. The stored status, headers and body are still
what it reads as `res`, and what is sent for any field it leaves out.
**Remove script** clears it, and the stored response is served again.
The Lua and its helpers are the ones a pipeline's
[Script step](pipelines.md) uses.

The script reads:

- `req` — the request: `method`, `path`, `query`, `headers` (lower-case
  names), `content_type`, `client_ip`, `request_id`, `timestamp` (Unix
  seconds) and `body`, the request body as the client sent it,
  decompressed. A script that reads `req.body` has the body read before
  the mock answers, whether or not a condition needs it and whether or
  not **Allow body matching** is on, up to the tenant's
  [**Body matching cap**](tenant-settings.md#request-body-matching-and-inspection). A larger body
  is not read and `req.body` is `nil`, as it is for a body in a coding
  the proxy cannot decompress, or one sent over HTTP/2 without a
  `Content-Length`; a request without a body has `""`. A script that
  never names `req.body` leaves the body unread.
- `res` — the stored response: `status`, `headers`, `content_type` and
  `body` (nil for a body stored as a file over 2 MB).
- `req.path_params` — the values a template path condition matched: with
  the path condition `/orders/{id}` (operator **template**),
  `/orders/42` gives `req.path_params.id == "42"`. Empty without one.
- `store` and `tenant.var`, as in a pipeline.

It also has the helpers a pipeline's Script step has, among them
`now()` (`"2026-10-23T18:50:03Z"`), `time.add(now(), 3600)`, `uuid()`,
`random.int(1, 100)`, `random.pick({...})`, `random.string(8)` and
`random.seed(v)`, which makes the random ones repeat per value
(`random.seed(req.path_params.id)` answers the same order the same way
every time); see [the helpers](plugin-script.md#json-in-a-script) for the full list.

What it returns is the response. A string is the body; a second value
sets the `Content-Type`, and a body made with `json.encode` is sent as
JSON. To change the status or headers too, return a table:

```lua
-- Read the stored body and change one field
local order = json.decode(res.body)
order.id = tonumber(string.match(req.path, "/orders/(%d+)"))
return {
  status = 201,
  headers = { Location = "/orders/" .. order.id },
  body = json.encode(order),
}
```

A fourth field, `delay`, waits that many milliseconds (0 to 60000)
before answering, in place of the stored **Response Delay**:
`delay = random.int(50, 400)` makes a jittery upstream. Every field is
optional: one left out keeps the stored status, headers, body or delay,
so `return { status = 404 }` sends the stored body with a `404`.
Headers are added to the stored ones, replacing one of the same name. The
body is always a string; build JSON with `json.encode`. If the script
returns nothing, the stored response is sent.

`fail("not_found", "no such order", 404)` answers with that status and
message. A script that fails in any other way (an error, more than 10
seconds, too much memory, a status outside 200–599, a delay outside
0–60000, a table body) answers `500` with a
plain-text message that names the problem, so a broken script is obvious
in the client and in the [monitor](recording.md#the-http-tab). A script
that does not parse cannot be saved.

The delay is waited after the script has built the answer, and the
pipelines' response steps run on what it returns, as on any mock answer.

The code editor completes what a mock script has: `req` (with
`path_params`), `res` (with `status`), the helpers, and inside
`return { … }` the response table's keys not written yet (`status`,
`headers`, `body`, `delay`); resting the pointer on one explains it.

**Preview**, under the script, shows what the mock would send: the
status, headers and body, with the script's time. It runs by itself when
the editor opens, after **Convert to script** and as you edit the
script, on a request built from the mock's conditions and shown above
the result: its method, its path (a template's parameters filled with
their own names, so `/orders/{id}` previews as `/orders/id` and
`req.path_params.id` is `"id"`), the query of a path condition that
includes one, its `equals` header conditions, and the text of a body
condition that equals or contains one; otherwise the body is empty
(`""`). A negated condition adds nothing. **Run again** reruns it, for a
script that reads the time. It uses the editor's unsaved script,
sleeps no delay, records nothing and skips `store` writes.

### Pipelines and a mock's answer

A pipeline that answers a request itself (a Respond step, an On error's
answer, a failure it ends the request with) answers before any mock is
matched, and by default no mock answers that request. A [spy](#spies)
that matches it still checks the pipeline's answer.

To stub such a request anyway, for example an API a pipeline answers
with a maintenance `503`, turn on **Also answer requests a pipeline
answers itself** in the mock's editor. It is off for every mock until
you turn it on. With it on:

- the request sides of the matching pipelines still run (their rewrites,
  context and Authorize steps);
- where a pipeline would answer the request itself (a Respond step, an
  Implementation of its own, an On error's answer), the mock is matched
  as described in [How a request is matched](#how-a-request-is-matched),
  and if it matches, its answer goes out instead;
- the response sides of the pipelines outside the one that answered run
  on the mock's answer, as they would have on that pipeline's; the
  answering pipeline's own response side does not, as it would not on
  its own answer.

A failure is never replaced: a Fail step, a failure closed (the `502`
error answer), an `auth_failed` and a response cache's hit keep their
answer, and so does an answer a response step gives after the upstream
answered. Only the mocks with the switch on are tried at that point, in
**Priority** order; a mock without it never answers there, whatever its
priority. They are matched as the tenant's enabled mocks, not through a
[compiled version](#compiled-mocks-and-spies). On HTTP/2 a request body
the pipelines did not hold is not read for the mock, so its Request Body
conditions and assertions see no body; on HTTP/1.1 the body is read when
the mock asserts on it, as for any mock.

A [spy](#spies) that matches the request checks the mock's answer. The
exchange in the [monitor](recording.md#the-http-tab) says the mock
answered in place of the pipeline's step, names the mock as the executed
test, and the pipeline execution keeps the step whose answer it
replaced.

A mock answers in the upstream's place, and its answer goes through the
[pipelines'](pipelines.md) response steps as the upstream's would: the
pipelines that matched the request rewrite, add or remove its response
headers, and a body step rewrites its body under the same conditions as
an upstream body —
[**Allow body transformations**](pipelines.md#body-transformations) on,
a body within the **Body inspection cap**, not a `206`, an event stream
or the answer to a `HEAD`. A compressed answer is decompressed, rewritten and
compressed again, and the client is told the new length. The status and
the response delay are the mock's. When the body cannot be held (body
transformations off, over the cap, an event stream, a `206`), a
pipeline set to Refuse fails its body step, and its On error's answer,
or the fail-closed `502`, goes to the client in place of the mock's
([When the body cannot be held](pipelines.md#when-the-body-cannot-be-held));
so does a Respond or Fail step that answers or fails after a body step.

The exchange shows the mock's own body as the response body and the
rewritten one beside it, and the headers before the steps, as for an
upstream answer ([recording](recording.md)); the pipeline execution
lists what each response step did.

A mock created from an exchange keeps the response as it was before the
pipelines: the headers before the response steps and the body as the
upstream sent it. Serving it runs the steps again, so a header a step
adds is not added twice.

### Simulating a slow or failing upstream

Set **Response Delay (ms)** to make the mock answer late, and the status
code to `500`, `503` or whatever the client should cope with; the
headers and body are served as written. Nothing reaches the real
upstream while the mock matches.

The body is stored inline up to 64 KB and on disk above that; the editor
shows a **Stored as file** badge and a preview of the head of a
file-backed body. An **Environment** picker, present when variables are
licensed, chooses whose variables resolve in the test's conditions and
assertions.

### Checking that a mock answered

A mock-served exchange is recorded like any other, so it appears in the
[monitor](recording.md#the-http-tab) and the mock's execution on the
Tests page's [Executions](tests.md#executions) tab.

## Compressed bodies

A mock created from a recorded exchange stores the body as the recorder
kept it. With response decompression on (the default) that is plaintext:
the recorder inflated the origin's `gzip`, `deflate`, `br` or `zstd`
body before storing it, and the mock drops the recorded
`content-encoding` header so the plaintext is not mislabelled.

To keep the wire framing the origin used, the mock remembers the coding
in **Serve compressed as**, prefilled at creation from the recorded
header. The choices are the four codings, **Not compressed**, and
**Negotiate with client**.

| Setting               | What the client gets                                        |
|-----------------------|-------------------------------------------------------------|
| Not compressed        | The body as stored, no `content-encoding`                   |
| gzip / br / zstd / deflate | Re-compressed with that coding when the request's `Accept-Encoding` accepts it; otherwise as stored |
| Negotiate with client | The client's preferred coding among the four, by its `q` weights; ties go to gzip |

A request without `Accept-Encoding` (curl without `--compressed`) is
answered uncompressed either way, and `x-gzip` in the header counts as
gzip. If the body cannot be compressed it is served as stored and the
server log carries a warning with the mock's id. The setting travels with
the mock in an [export](import-export.md) and is the
`response_content_encoding` argument of the MCP test tools. The
compressed bytes are computed once
per test version and coding and cached; the stored body stays plaintext,
so editing, diffing and staleness checks are unaffected. A mock whose
exchange was recorded with decompression off already holds compressed
bytes and keeps its header; leave the field empty for it.

## Downloading and uploading bodies

For a file-backed body the [editor](app:/tests/new) shows only the first
part of the file, with a note of how much is shown, or **Binary content —
no preview available** for a binary body. **Download** fetches the whole
stored
file; it is served from disk through `/tests/<id>/response-body` and
needs your session, so the link works only while you are signed in to a
tenant that owns the test.

To change the body:

- **Replace body** opens a text area. Leaving it empty keeps the stored
  file; anything you type replaces it on save. A replacement over the
  inline threshold is written to a new file.
- **Upload file as body** takes a file of up to 100 MB, chosen or
  dropped onto the editor. It uploads at once and shows **ready —
  replaces the body on save**; the body is replaced only when you save,
  and the file's content type becomes the response content type when the
  test has none. One file at a time; a rejected file (too large, or a
  second one) is dropped with a message.

An uploaded file wins over both the stored file and text typed under
**Replace body**.

## Spies

A spy never answers, and never changes what happens to the request it
matches. Whatever answers that request is what the spy checks: the
upstream's response, a [mock's](#mock-responses) answer, or a
[pipeline's](pipelines.md) own (a Respond step, an On error's answer, a
response step that replaces the upstream's response). Once the answer
is known an execution is
written with the request the client sent, the answer the client got and
the result of the spy's **Request Assertions** — method,
headers, query and body checks with AND/OR groups, edited in their own
panel. Assertion values may use `{{NAME}}` variables, which are substituted
from the test's environment. Creating and editing variables is gated by
`variables`; a placeholder with no variable behind it is left as written.
A spy checks the response after the [pipelines'](pipelines.md) response
steps, as the client receives it: a header or body a pipeline rewrote is
seen rewritten. For the same reason a response assertion a spy is given
from its exchange — the **Response Body** value the editor fills in, or
the body assertion of a spy created with `ALTERNERA-PROXY-TEST-CREATE` —
starts from the body the client got, the rewritten one when a pipeline
rewrote it.

A spy does not compete with a mock: a request that matches both is
answered by the mock and checked by the spy, whatever their priorities
([Which test wins](tests.md#which-test-wins)). A request a pipeline
answers on its own reaches no mock, but the spy that matches it still
checks the pipeline's answer. A spy's **Request Body** conditions match
such a request only when its body was read for the pipelines or for the
mock; otherwise they do not match, as when the body is over the
**Body matching cap**. Its request-body assertions read the body up to the
**Body inspection cap**; on HTTP/2, a request a pipeline answered before
its body arrived is checked against an empty body.

Use a spy when you want to verify what a client sends to a real upstream
— that a header is present, that a JSON field has the expected value —
without taking the upstream out of the loop. Spy executions show on the
[Executions](tests.md#executions) tab with the matched conditions and
each assertion's outcome.

### Walkthrough: check what a client sends

1. Send the request through the proxy once, expand it on the monitor's
   [HTTP](app:/monitor?monitor_tab=http) tab and choose **Actions →
   Create Spy**.
2. In the editor, deal with the generated `ALTERNERA-PROXY-TEST-ID`
   condition as for a mock
   ([making the mock answer ordinary traffic](tests.md#making-the-mock-answer-ordinary-traffic)),
   then add **Request Assertions** for what the client must send — a
   header, a query parameter, a JSON field of the body.
3. **Save** and run the client.
4. Read the verdict on the [Executions](tests.md#executions) tab, where
   each assertion shows its outcome, or in the response itself: a spy
   adds `alternera-proxy-test-result: success` or `failure` (with
   `-failure-reason`), so a test suite can assert without the UI.

Spies can be created from traffic like mocks: `ALTERNERA-PROXY-TEST-CREATE:
spy` creates one from the next exchange, and `ALTERNERA-PROXY-TEST-SPY-URL`
and `ALTERNERA-PROXY-TEST-MOCK-URL` hold regexes that decide, per URL,
which of the two a `mock,spy` request creates.

## Compiled mocks and spies [pro]

Matching a request against a tenant's tests normally means walking them and
evaluating conditions one at a time. Compiling turns them into a generated
Elixir module instead, so the BEAM's own pattern matcher does the work and a
hundred tests cost about what one does. It is gated by the `compiled_tests`
licensing feature (compiled pipelines have their own, `compiled_pipelines`); without
it the compile controls are not shown and a tenant runs interpreted, which
is the default and needs no setup. A version that was active when a licence lapsed
keeps serving. While a mock or spy version is active its row stays, with
a notice and without **Compile Mocks**, **Compile Spies**, **Source** and
the bin: **Activate** appears only with **None (Interpreted)** selected.
Activating or deleting a version is refused with "Compiled mocks and spies are not covered by the current
licence. Only None (Interpreted) can be activated." Once None is active
the row is gone; stored versions are kept for when the licence comes
back.

### Compiling a version

The bar above the [list](app:/tests?tests_tab=mocks_spies) carries one
row per type — **Compile Mocks** and **Compile Spies** — because the two
compile independently: a mock version and a spy version are separate
modules with separate selectors, and recompiling one leaves the other
alone.

Either button opens a dialog:

| Option | What it does |
|---|---|
| **Version name** | An optional label, e.g. `release-candidate` |
| **Include disabled tests** | Keeps disabled tests in the module so one can be re-enabled without recompiling. Unchecked, the module is leaner but re-enabling needs a new version |
| **Static version (no runtime toggling)** | Compiles the enable/disable check out altogether. Only currently-enabled tests go in, and enabling or disabling one afterwards has no effect on this version until you recompile |
| **Test scope** | **All tests**, or **Selected tests** narrowed by name |

**Static version** ANDs **Include disabled tests** away, so that checkbox is
disabled rather than left looking effective. The dialog also warns when
several tests share identical match conditions: only the first of each group
— by priority, then creation order — can ever match, compiled or
interpreted, so the rest are dead weight until it is disabled.

### Selecting a version

Each row's selector lists that type's versions, newest first, plus **None
(Interpreted)**. Choosing a version does not switch to it: **Activate**
does, and appears once the selection differs from what is live. **Source**
downloads the generated Elixir for the selected version — worth reading if
you want to see exactly what your conditions became — and the trash button
deletes it. 

### Rolling back or returning to interpreted

To roll back, pick the earlier version in the selector and press
**Activate**; nothing is recompiled. Picking **None (Interpreted)** and activating returns that type
to the interpreted matcher.

One client can be put on a different version from everyone else — see
[Pinning a version to one proxy user](members-and-proxy-users.md#pinning-a-version-to-one-proxy-user).

A status line under the two rows reports **Compiling**, **Last compile
failed** or when the last compile happened. The **Mode** column on the
[Executions](tests.md#executions) tab shows which path actually answered a
given request, which is the way to confirm a version is really serving.

### What compiling can and cannot bake in

A generated clause head carries only what is provably equivalent to what the
evaluator would compute: exact method, exact host, path equals or
starts-with, header and query equals, and URL equals, equals-without-query
or starts-with. Everything else stays in the clause body and is re-evaluated
through the very same `ConditionEvaluator` the interpreted matcher uses —
client IP, protocol, port, boolean and regex operators, body conditions and
`{{VARIABLE}}` substitution. That is why the two modes agree: the compiled
path is a faster route to the same code, not a second implementation.

A condition whose value contains `{{VARIABLE}}` is never baked into a head,
since its value is not known until the request arrives; it is checked in the
body like any other residual condition.

Interpreted matching simply carries on scanning when a test fails to match,
and a compiled clause cannot fall through to the next one on its own, so the
compiler works out the fallthroughs. Tests with an identical head share one
clause and try their bodies in order; otherwise a clause falls through to
the first later test whose head is not provably disjoint from its own. When
no later test could match the same request, no fallthrough is emitted at
all. For the common auto-mock shape — one test per distinct URL — nothing
overlaps, and with **Static version** on the bodies are empty too, leaving a
module that is pure pattern matching.
