---
title: Mocks and spies
section: Traffic control
order: 12
summary: Answer matching requests from a stored response, or let them through and check what was sent and answered.
verified: "0.9.0"
---

A **mock** answers a matching request from a stored response without
contacting the upstream. A **spy** lets the request through unchanged
and records an execution, with assertions on what the client sent and
the answer it got. Both are tests and live on the
[**Mocks & Spies**](app:/tests?tests_tab=mocks_spies) tab of the
[Tests page](app:/tests). This page covers what a mock serves and what a
spy checks; the list, the editor's fields and creating tests are on
[Tests](tests.md#the-tests-list).

## Walkthrough: mock an upstream

To answer for an upstream that is down, slow or not built yet (creating
a mock needs the `developer` or `tenant_admin` role, see
[who may create a test](tests.md#who-may-create-a-test)):

1. Send the request through the proxy once while the upstream still
   answers, so there is an exchange to copy.
2. On the monitor's [HTTP](app:/monitor?monitor_tab=http) tab expand the
   row and choose **Actions → Create Mock**. The editor opens with the
   host, method, path and the recorded response filled in
   ([creating a test from an exchange](tests.md#creating-a-test-from-an-exchange)).
3. Look at **Match Conditions**. Unless the recorded request carried an
   `ALTERNERA-TEST-ID` header, the editor has added a condition on
   that header with a generated id, which no ordinary client sends:
   untick it, or remove it with its bin icon, to make the mock answer
   ordinary traffic — the method and path conditions stay and keep the
   mock to this request — or keep it and have the client send the header
   ([selecting a mock with a header](#selecting-a-mock-with-a-header)).
4. Press **Save**. On a tenant with a compiled mock version active,
   compile and activate a new version as well
   ([compiled mocks and spies](#compiled-mocks-and-spies)).
5. Repeat the request. The exchange's **Test** column shows a **Mock**
   badge that opens the execution, and the
   [Executions](tests.md#executions) tab lists the match under the
   mock's name.

## Mock responses

### How a request is matched

A mock matches on its **Host** and its conditions: URL Pattern, Path
Pattern, Method, Protocol, Header, Query Parameters, Port, Client IP,
Client, Request Body, Request Body JSON and Request Body XML. Every
enabled condition must hold. Condition values may contain
[variables](variables-and-auth-profiles.md#variables) written as
`{{NAME}}`. What each condition compares is in
[The test editor](tests.md#the-test-editor); a condition means the same
on a mock, a spy and a [pipeline](pipelines.md#conditions).

The three Request Body conditions are evaluated only when **Allow body
matching** is on in the **Protocols and bodies** card of the tenant's
[**Settings**](app:/tenants/{tenant}?tenants_tab=settings) section (off
by default). They also need another condition or an exact host, and they
make the proxy hold the request body in memory before the upstream sees
the request: see [Body conditions](tests.md#body-conditions).

Enabled tests are tried in **Priority** order (lowest number first,
then creation order) and the first match wins. Matching runs after the
request sides of the [pipelines](pipelines.md#how-pipelines-nest), on
the request as they left it with the client's address put back: the
scheme, host, port, path and query are the ones the client sent, so a
pipeline that rewrites the host, path, query or URL does not change what
the mock sees and a mock made from a recorded exchange still matches.
Headers a pipeline adds or changes, other than `Host`, are kept, so a
Header condition sees the pipeline's value. When the tenant has a
compiled version active, a generated module matches the same conditions
([Compiled mocks and spies](#compiled-mocks-and-spies)).

A mock with no conditions at all never matches, but one whose
conditions are all unticked matches every request, so leave at least a
**Method** and a **Path Pattern** enabled. A mock created
[from an exchange](tests.md#making-the-mock-answer-ordinary-traffic) or
with **New Mock** starts with an `ALTERNERA-TEST-ID` header
condition that ordinary traffic does not satisfy.

A WebSocket handshake is matched like any other request: a mock whose
conditions it meets answers it, and the upgrade does not happen. A spy
that matches a handshake is evaluated against the answer the client got
(the `101`, or the response of an upstream that declined the upgrade)
and writes an execution like any other; its result headers are not added
to that response. The session's frames are recorded as for any WebSocket.
A mock cannot be made from a recorded handshake: its `101` is not a
final status, so the row's **Actions** menu offers **Create Spy** but not
**Create Mock**, and `ALTERNERA-TEST-CREATE: mock` skips it.

### Selecting a mock with a header

A client can select a mock explicitly with the
`ALTERNERA-TEST-ID` header, and can create, update or delete mocks
and spies from its own traffic with `ALTERNERA-TEST-CREATE`,
`ALTERNERA-TEST-UPDATE` and `ALTERNERA-TEST-DELETE`. Who may
send them, their values and the headers that narrow them are on
[Creating tests with headers](tests.md#creating-tests-with-headers).

### What is served

The **Mock Response** section of the [editor](app:/tests/new) holds the
status code, the response headers and the **Response Body**. **Find in
body** beside its label marks every match of what you type in the body
(any case; **Enter** and **Shift**+**Enter** step through them, **Esc**
clears it, **Ctrl**+**F** or **⌘F** in the body goes to it). The
**Request Body**, a body stored as a file's preview, the script
preview's body and the **Mock answer** panel of the flow have the same
box. More fields shape the answer:

- **Response Delay (ms)** — 0 to 60000; the proxy waits this long before
  answering.
- **Concurrency Limit**, **Queue Size**, **Queue Timeout (ms)** and
  **Over-Limit Status** — see
  [Limiting concurrent requests](#limiting-concurrent-requests).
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

To simulate a slow or failing upstream, set **Response Delay (ms)** and
a status such as `500` or `503`; the headers and body are served as
written, and nothing reaches the real upstream while the mock matches.

### A response script

A mock answers with the same bytes every time unless it has a
**Response script**: Lua that runs on every serve and builds the answer
from the request. Only a member who reads the tenant's recorded data
unmasked can write or change one while the tenant masks anything
([masked values in a test](tests.md#masked-values-in-a-test)): the
script gets the request as it was sent. The **Preview** under the script
shows its answer masked as a recorded response would be. **Convert to script** writes the stored response out
as Lua, so the script answers exactly what the stored response did:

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
line to set the status or add or replace a header. A JSON body becomes
`obj(...)` and `arr(...)`, keeping its keys in order; other text becomes
a Lua string. A body that is binary, stored as a file, or larger than
half the 64 KB a script may hold is not written out: the script leaves
`body` out, so the stored body is sent, and can read it as `res.body`.
While a script exists the **Response Body** field is hidden. The stored
status, headers and body are still what it reads as `res`, and what is
sent for any field it leaves out. **Remove script** clears it, and the
stored response is served again. **Format** lays the script out as the
Script step's does, and **Find in script** searches it as the Script
step's does. The Lua and its helpers are those of a
pipeline's [Script step](pipelines.md).

The script reads:

- `req` — the request: `method`, `path`, `query`, `headers` (lower-case
  names), `content_type`, `client_ip`, `request_id`, `timestamp` (Unix
  seconds) and `body`, the request body as the client sent it,
  decompressed. A script that reads `req.body` has the body read before
  the mock answers, whether or not a condition needs it and whether or
  not **Allow body matching** is on, up to the tenant's
  [**Body matching cap**](tenant-settings.md#request-body-matching-and-inspection).
  A larger body is not read and `req.body` is `nil`, as it is for a body
  in a coding the proxy cannot decompress, or one sent over HTTP/2
  without a `Content-Length`; a request without a body has `""`. A
  script that never names `req.body` leaves the body unread.
- `res` — the stored response: `status`, `headers`, `content_type` and
  `body` (nil for a body stored as a file over 2 MB).
- `req.path_params` — the values a template path condition matched: with
  the path condition `/orders/{id}` (operator **Template (use {name})**),
  `/orders/42` gives `req.path_params.id == "42"`. Empty without one.
- `store.get` and `store.list`, as in a pipeline, except for a store
  marked secret, and `tenant.var`. A mock's script writes no store: a
  `store.put`, `store.update` or `store.delete`, or a read of a secret
  store, fails the script. Keep state in a pipeline's
  [Store step](plugin-store.md) instead.

It also has the helpers a pipeline's Script step has, among them
`now()` (`"2026-10-23T18:50:03Z"`), `time.add(now(), 3600)`,
`os.date("%Y-%m-%d", seconds)`, `uuid()`,
`random.int(1, 100)`, `random.pick({...})`, `random.string(8)` and
`random.seed(v)`, which makes the random ones repeat per value
(`random.seed(req.path_params.id)` answers the same order the same way
every time); see [the helpers](plugin-script.md#json-in-a-script) for
the full list.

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
so `return { status = 404 }` sends the stored body with a `404`. Headers
are added to the stored ones, replacing one of the same name. The body
is always a string; build JSON with `json.encode`. If the script returns
nothing, the stored response is sent.

`fail("not_found", "no such order", 404)` answers with that status and
message. A script that fails in any other way (an error, more than 10
seconds, too much memory, a status outside 200–599, a delay outside
0–60000, a table body) answers `500` with a plain-text message that
names the problem, so a broken script is obvious in the client and in
the [monitor](recording.md#the-http-tab). A script that does not parse
cannot be saved.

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
script that reads the time. It uses the editor's unsaved script, sleeps
no delay, records nothing and skips `store` writes.

### Pipelines and a mock's answer

A mock answers in the upstream's place, and its answer goes through the
[pipelines'](pipelines.md) response steps as the upstream's would: the
pipelines that matched the request rewrite, add or remove its response
headers, and a body step rewrites its body under the same conditions as
an upstream body —
[**Allow body transformations**](pipelines.md#body-transformations) on,
a body within the **Body inspection cap**, not a `206`, an event stream
or the answer to a `HEAD`. A compressed answer is decompressed, rewritten
and compressed again, and the client is told the new length. The status
and the response delay are the mock's. When the body cannot be held
(body transformations off, over the cap, an event stream, a `206`), a
pipeline set to Refuse fails its body step, and its On error's answer,
or the fail-closed `502`, goes to the client in place of the mock's
([When the body cannot be held](pipelines.md#when-the-body-cannot-be-held));
so does a Respond or Fail step that answers or fails after a body step.

The exchange shows the mock's own body as the response body and the
rewritten one beside it, and the headers before the steps, as for an
upstream answer ([recording](recording.md)); the pipeline execution
lists what each response step did. A mock created from an exchange keeps
the response as it was before the pipelines, so serving it runs the
steps again without adding a header twice.

A pipeline that answers a request itself (a Respond step, an On error's
answer, a failure it ends the request with) answers before any mock is
matched, and by default no mock answers that request. A [spy](#spies)
that matches it still checks the pipeline's answer.

To stub such a request anyway, for example an API a pipeline answers
with a maintenance `503`, turn on **Also answer requests a pipeline
answers itself** in the mock's editor (off by default; only a mock has
it). With it on:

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
**Priority** order, matched as the tenant's enabled mocks, not through a
[compiled version](#compiled-mocks-and-spies). On HTTP/2 a request body
the pipelines did not hold is not read for the mock, so its Request Body
conditions and assertions see no body; on HTTP/1.1 the body is read when
the mock asserts on it, as for any mock.

A spy that matches the request checks the mock's answer. The exchange
in the [monitor](recording.md#the-http-tab) says the mock answered in
place of the pipeline's step and names the mock as the executed test;
the pipeline execution keeps the step whose answer it replaced.

### Limiting concurrent requests

A real upstream has a fixed number of workers. Under load its answers
slow down, then it refuses. **Concurrency Limit** makes a mock behave the
same way, so a client's timeouts, retries and backoff can be tried
without the real system:

| Field | What it does | Empty means |
|---|---|---|
| **Concurrency Limit** | How many requests the mock answers at once, 1 to 100000 | No limit |
| **Queue Size** | How many more may wait, in arrival order, 0 to 10000 | No queue: refused at once |
| **Queue Timeout (ms)** | How long a request may wait, 0 to 60000 | 30000 |
| **Over-Limit Status** | The status of a refused request, 200 to 599 | `503` |

A request holds its place while the [response script](#a-response-script)
runs and through the **Response Delay** or the script's `delay`, and gives it up
just before the body goes out. So the delay is what fills the limit: with
no delay the mock holds a place for microseconds and a limit is hardly
reached. With a limit of 10 and a delay of 200 ms the mock answers about
50 requests a second, whatever arrives.

A request that finds the limit full waits in the queue. One that finds
the queue full too, or that waits out the **Queue Timeout**, is refused:
it gets the **Over-Limit Status** with the body
`The mock's concurrency limit is reached.`, with `Retry-After: 1` when the status is `503`
or `429`. The mock's stored headers and body, its script and its delay
are not used for that answer. The pipelines' response steps run on it as
on any mock answer.

The answer says what happened, for a test to assert on:
`Alternera-Test-Queue-Ms` is the time the request queued, and
`Alternera-Test-Over-Limit` is `queue_full` or `queue_timeout` on a
refused request. On the [Executions](tests.md#executions) tab a mock's
queueing is shown beside its delay and not counted in its execution time,
and a refused request reads **Refused: queue full** or **Refused: queue
timeout** there; its result stays a success, since the mock did what it
was set up to do.
The [monitor](recording.md#the-http-tab) shows the time as part of the
exchange's, since the client waited it.

The limit is counted per mock and per proxy node: behind a cluster of
two nodes, a limit of 10 is 10 on each. Over HTTP/1.1 each connection
takes one place at a time. Over HTTP/2 each stream takes its own, so the
requests multiplexed on one connection overlap and can fill a limit, and
the connection's other traffic goes on while a mock waits. Fields apply to
mocks only; a spy ignores them.

### Checking that a mock answered

A mock-served exchange is recorded like any other, so it appears in the
[monitor](recording.md#the-http-tab), and the mock's execution on the
Tests page's [Executions](tests.md#executions) tab.

## Compressed bodies

A mock created from a recorded exchange stores the body as the recorder
kept it. With response decompression on (the default) that is plaintext:
the recorder inflated the origin's `gzip`, `deflate`, `br` or `zstd`
body before storing it, and the mock drops the recorded
`content-encoding` header so the plaintext is not mislabelled.

To keep the wire framing the origin used, the mock remembers the coding
in **Serve compressed as**, prefilled at creation from the recorded
header:

| Setting               | What the client gets                                        |
|-----------------------|-------------------------------------------------------------|
| **Not compressed**    | The body as stored, no `content-encoding`                   |
| gzip / br / zstd / deflate | Re-compressed with that coding when the request's `Accept-Encoding` accepts it; otherwise as stored |
| **Negotiate with client** | The client's preferred coding among the four, by its `q` weights; ties go to gzip |

A request without `Accept-Encoding` (curl without `--compressed`) is
answered uncompressed either way, and `x-gzip` in the header counts as
gzip. If the body cannot be compressed it is served as stored and the
server log carries a warning with the mock's id. The setting travels with
the mock in an [export](import-export.md) and is the
`response_content_encoding` argument of the MCP test tools. The
compressed bytes are computed once per test version and coding and
cached; the stored body stays plaintext, so editing, diffing and
staleness checks are unaffected. A mock whose exchange was recorded with
decompression off already holds compressed bytes and keeps its header;
leave the field on **Not compressed** for it.

## Downloading and uploading bodies

A body is stored inline up to 64 KB and in a file above that. For a
file-backed body the [editor](app:/tests/new) shows a **Stored as file**
badge and only the first part of the file, with a note of how much is
shown, or **Binary content — no preview available** for a binary body.
**Download** fetches the whole stored file from
`/tests/<id>/response-body`; the link needs your session, so it works
only while you are signed in to a tenant that owns the test.

To change the body:

- **Replace body** opens a text area. Leaving it empty keeps the stored
  file; anything you type replaces it on save. A replacement over the
  inline threshold is written to a new file.
- **Upload file as body** takes a file of up to 100 MB, chosen or
  dropped onto the editor. It uploads at once and shows **ready —
  replaces the body on save**; the body is replaced only when you save,
  and saving waits for the upload to finish. The file's content type
  becomes the response content type when the test has none, unless the
  browser calls it `application/octet-stream`. One file at a time; a
  rejected file (too large, or a second one) is dropped with a message.

An uploaded file wins over both the stored file and text typed under
**Replace body**.

## Spies

A spy never answers, and never changes what happens to the request it
matches. Whatever answers that request is what the spy checks: the
upstream's response, a [mock's](#mock-responses) answer, or a
[pipeline's](pipelines.md) own (a Respond step, an On error's answer, a
response step that replaces the upstream's response). Once the answer is
known an execution is written with the request the client sent, the
answer the client got and the result of the spy's **Request
Assertions** (method, headers, query and body) and **Response
Assertions**, each a tree of AND/OR groups. Assertion values may use
`{{NAME}}` variables, substituted from the test's environment; a
placeholder with no variable
behind it is left as written.

A spy checks the response after the [pipelines'](pipelines.md) response
steps, as the client receives it: a header or body a pipeline rewrote is
seen rewritten. For the same reason a response assertion a spy is given
from its exchange — the **Response Body** value the editor fills in, or
the body assertion of a spy created with `ALTERNERA-TEST-CREATE` —
starts from the body the client got.

A spy does not compete with a mock: a request that matches both is
answered by the mock and checked by the spy, whatever their priorities
([Which test wins](tests.md#which-test-wins)). A request a pipeline
answers on its own reaches no mock, but the spy that matches it still
checks the pipeline's answer. A spy's **Request Body** conditions match
such a request only when its body was read for the pipelines or for the
mock; otherwise they do not match, as when the body is over the **Body
matching cap**. Its request-body assertions read the body up to the
**Body inspection cap**; on HTTP/2, a request a pipeline answered before
its body arrived is checked against an empty body.

Use a spy to verify what a client sends to a real upstream — that a
header is present, that a JSON field has the expected value — without
taking the upstream out of the loop.

### Walkthrough: check what a client sends

1. Send the request through the proxy once, expand it on the monitor's
   [HTTP](app:/monitor?monitor_tab=http) tab and choose **Actions →
   Create Spy**.
2. In the editor, deal with the generated `ALTERNERA-TEST-ID`
   condition as for a mock
   ([making the mock answer ordinary traffic](tests.md#making-the-mock-answer-ordinary-traffic)),
   then add **Request Assertions** for what the client must send — a
   header, a query parameter, a JSON field of the body.
3. **Save** and run the client.
4. Read the verdict on the [Executions](tests.md#executions) tab, where
   each assertion shows its outcome, or in the response itself: a spy
   adds `alternera-test-result: success` or `failure` (with
   `-failure-reason`), so a test suite can assert without the UI.

Spies can be created from traffic like mocks:
`ALTERNERA-TEST-CREATE: spy` creates one from the exchange, and
`ALTERNERA-TEST-SPY-URL` and `ALTERNERA-TEST-MOCK-URL` hold
regexes that decide, per URL, which of the two a `mock,spy` request
creates ([Creating tests with headers](tests.md#creating-tests-with-headers)).

## Compiled mocks and spies [pro]

Matching a request against a tenant's tests normally means walking them
and evaluating conditions one at a time. Compiling turns them into a
generated Elixir module instead, so the BEAM's own pattern matcher does
the work and a hundred tests cost about what one does. It is gated by
the `compiled_tests` licensing feature (compiled pipelines have their
own, `compiled_pipelines`); without it the compile controls are not
shown and a tenant runs interpreted, which is the default and needs no
setup. Every member of the tenant sees the version rows; developers and
tenant admins compile, activate and delete versions.

### Compiling a version

A button in the toolbar of the [list](app:/tests?tests_tab=mocks_spies)
says which versions are active, with a word when one needs a look
(**Recompile needed**, **Last compile failed**). It opens one
row per type, **Mock version** and **Spy version**, each with its
**Compile Mocks** or **Compile Spies** button: a mock version and a spy
version are separate modules with separate selectors, and recompiling
one leaves the other alone.

Either button opens a dialog:

| Option | What it does |
|---|---|
| **Version name** | An optional label, e.g. `release-candidate` |
| **Include disabled tests** | On by default. Keeps disabled tests in the module so one can be re-enabled without recompiling. Off, the module is leaner but re-enabling needs a new version |
| **Static version (no runtime toggling)** | Compiles the enable/disable check out altogether. Only currently-enabled tests go in, and enabling or disabling one afterwards has no effect on this version until you recompile; **Include disabled tests** is disabled while it is on |
| **Test scope** | **All tests**, or **Selected tests** narrowed by name or label |

The dialog also warns when several tests share identical match
conditions: only the first of each group — by priority, then creation
order — can ever match, compiled or interpreted, so the rest are dead
weight until it is disabled.

### Selecting a version

Each row's selector lists that type's versions, newest first, plus
**None (Interpreted)**. Choosing a version does not switch to it:
**Activate** does, and appears once the selection differs from what is
live. **Source** downloads the generated Elixir for the selected version
— worth reading to see exactly what your conditions became — and the
trash button deletes it.

A status line under the two rows reports **Compiling**, **Last compile
failed** or when the last compile happened. **Recompile needed** there
means an active version was compiled under an older version of the
matching rules, which an upgrade can bring. The proxy does not run such
a version: those tests are matched interpreted, under the current rules,
until you compile and activate a new one. Hover the notice for the two
rule versions. The **Mode** column on the
[Executions](tests.md#executions) tab shows which path answered a given
request, which is the way to confirm a version is really serving.

### Rolling back or returning to interpreted

To roll back, pick the earlier version in the selector and press
**Activate**; nothing is recompiled. Picking **None (Interpreted)** and
activating returns that type to the interpreted matcher.

One client can be put on a different version from everyone else — see
[Pinning a version to one client](members-and-clients.md#pinning-a-version-to-one-client).

A version that was active when a licence lapsed keeps serving. Its row
stays, with a notice and without **Compile Mocks**, **Compile Spies**,
**Source** and the bin: **Activate** appears only with **None
(Interpreted)** selected. Activating or deleting a version is refused
with "Compiled mocks and spies are not covered by the current licence.
Only None (Interpreted) can be activated." Once None is active the row
is gone; stored versions are kept for when the licence comes back.

### What compiling can and cannot bake in

A generated clause head carries only what is provably equivalent to what
the evaluator would compute: exact method, exact host, path equals or
starts-with, header and query equals, and URL equals,
equals-without-query or starts-with. Everything else stays in the clause
body and is re-evaluated through the same `ConditionEvaluator` the
interpreted matcher uses — client IP, protocol, port, boolean and regex
operators, body conditions and `{{VARIABLE}}` substitution. That is why
the two modes agree: the compiled path is a faster route to the same
code, not a second implementation. A condition whose value contains
`{{VARIABLE}}` is never baked into a head, since its value is not known
until the request arrives.

Interpreted matching carries on scanning when a test fails to match, and
a compiled clause cannot fall through to the next one on its own, so the
compiler works out the fallthroughs. Tests with an identical head share
one clause and try their bodies in order; otherwise a clause falls
through to the first later test whose head is not provably disjoint from
its own. When no later test could match the same request, no fallthrough
is emitted. For the common auto-mock shape — one test per distinct URL —
nothing overlaps, and with **Static version** on the bodies are empty
too, leaving a module that is pure pattern matching.
