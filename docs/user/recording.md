---
title: Recording and the monitor
section: Basics
order: 3
summary: What an exchange contains, how to read the HTTP tab, and how long recorded data is kept.
verified: "0.9.0"
---

Every request that passes through the proxy is recorded as an
**exchange**: the request head and body, the response head and body,
timing, how the exchange ended, and the connection it travelled on. This
page shows how to read exchanges on the monitor's HTTP tab, filter them,
act on one, and how bodies are stored, masked, redacted and kept.

## The monitor

The [**Live**](app:/monitor) page has one tab per kind of
traffic:

- [**HTTP**](app:/monitor?monitor_tab=http) — exchanges, newest first.
  Click a row to expand it.
- [**WebSocket Sessions**](app:/monitor?monitor_tab=websocket) and
  [**WebSocket Messages**](app:/monitor?monitor_tab=websocket_messages)
  — upgraded connections and the messages inside them.
- [**Connections**](app:/monitor?monitor_tab=connections) — inbound and
  outbound connections with TLS details.
- [**Passthrough**](app:/monitor?monitor_tab=passthrough) — hosts that
  are tunnelled without interception.
- [**SSL Errors**](app:/monitor?monitor_tab=ssl_errors) — handshakes
  that failed and why.
- [**Metrics**](app:/monitor?monitor_tab=metrics) — throughput and
  latency graphs; gated by the `metrics` feature.

The tabs other than HTTP are described in
[the other monitor tabs](monitor-tabs.md). All tabs share the time range
and the pause state, which live in the page URL, so a reload, a shared
link or the back button restores the same view. The monitor shows the
current tenant's traffic only.

### HTTP Statistics

The **HTTP Statistics** panel at the top of the
[HTTP](app:/monitor?monitor_tab=http) tab summarises the exchanges the
list below it covers: the same time range and filters. Its chevron
collapses it to one line with the same figures, and the collapsed state
is kept in the URL.

| Card | Shows |
|------|-------|
| **Requests** | Exchanges recorded in the range |
| **Errors** | Share of those that answered 5xx or were terminated early, with the count below; amber when there is at least one. A 4xx is not counted |
| **Avg response** | Average time to complete, over the exchanges that have one |
| **Data transferred** | Request plus response body bytes |

A card shows "-" before the first read lands, when the read failed or
when there is nothing to compute; a share too small to print reads
"<0.1%". On a busy tenant the cards cover the newest **Max scan rows**
exchanges of the range rather than all of it (see
[Monitor and search](tenant-settings.md#monitor-and-search)), and the
line under **Requests** says so, also while the panel is collapsed.

#### How the cards refresh

The cards are read from the database, not counted from the rows that
stream in, so they always match what a reload would show. They are read:

- when the list loads: on opening the tab, on a filter or time range
  change, on **Clear**, on **Refresh** and on resuming from a pause (not
  on a page change, since they do not depend on the page);
- every 30 seconds while the tab is open and the browser tab is visible.

A read runs in the background and never holds up the list. Until it
lands the cards keep their previous figures, dimmed, so right after a
filter change they can briefly show the previous filter's figures.
Between reads the list keeps moving and the cards do not, so they can be
up to 30 seconds behind. A slow read is repeated less often: the next
waits at least ten times as long as the last one took, so a five-second
read comes back every 50 seconds. While the monitor is paused the cards
stay frozen with the list.

The [WebSocket Statistics](monitor-tabs.md#websocket-sessions) and
[Connection Statistics](monitor-tabs.md#connections) panels refresh the
same way, except that they are read with every list load (a page change
included) and the list waits for the read.

## The HTTP tab

The [list](app:/monitor?monitor_tab=http) shows 20 exchanges per page,
newest first, and cannot be sorted; [search](search.md) is the sortable
view. New rows are inserted on page 1 only; on a later page a banner
counts them (including ones the current filters would hide) and offers
**Go to Page 1**. The page number is in the URL, so a reload or a shared
link lands on the same page. A filter or time range change, or
**Clear**, starts over on page 1, and a page past the end (rows aged out
since the link was made) shows the last page instead.

| Column        | Shows                                                                 |
|---------------|-----------------------------------------------------------------------|
| **Timestamp** | When the request arrived, in your timezone (the header names it), with microseconds |
| **URL**       | The URL without its query string (the query is in the expanded row)   |
| **Method**    | The HTTP method                                                       |
| **Status**    | The status code, or **Pending** while the response is still open. A [terminated exchange](#terminated-exchanges) shows an amber badge with the status the client did not get in full, **No response** when there was none, or **Failed** when the status is 0 |
| **Dir**       | **OUT** for forward-proxy traffic, **IN** for reverse-proxy traffic; only present when the reverse proxy is enabled for the installation |
| **Protocol**  | Client protocol → upstream protocol, e.g. HTTP/2 → HTTP/1.1           |
| **Time**      | Response time; a live counter while pending; muted on a terminated exchange, where it measures the tear-down rather than the upstream |
| **Size**      | Request and response body sizes; ✂️ when a body was truncated, 🗜️ when it was stored decompressed; on a terminated exchange "↓ delivered / advertised" |
| **Pipelines** | Whether [pipelines](pipelines.md) acted on the exchange, the evaluation mode and the pipelines' time; the list under the table says what the time holds and where the badge leads |
| **Test**      | Whether a test matched and whether its assertions passed; links to the execution |

A [pipeline](pipelines.md) is a set of steps the proxy runs on the
exchanges it matches: on the request, on the response, and in its **On
error** when a step fails. The **Pipelines** column says this about
them:

- The time is the pipelines' own: matching them to the exchange, plus
  their request and response phases (a held body's decoding and encoding
  included).
- The outbound part is left out of it: the time
  [Request](plugin-request.md) steps, the steps that call another
  service, waited on calls outside the proxy.
- The tooltip names the outbound part and splits the rest into match,
  request and response. Each step's own time is in the executions, the
  record of each run of a pipeline.
- The badge opens the [flow](pipelines.md#executions-in-the-flow), the
  pipeline's page, of the innermost pipeline that still exists, on
  **Executions** with this exchange's execution selected. When none
  exists any more, it opens the
  [pipeline executions](#the-pipeline-executions).
- Below the badge is
  [what happened to the upstream](#what-happened-to-the-upstream) when
  it was not simply called, and **On error** when a pipeline's On error
  ran.

Columns drop out as the window narrows: **Dir** and **Protocol** first,
then **Size**, **Pipelines** and **Test**, then **Method**. Drag a column
edge to resize it; **Reset column widths** puts them back.

### Live updates and pausing

Rows stream in through a buffer that batches them, so under heavy load
they arrive a few hundred milliseconds apart and the page stays
responsive. Banners under the statistics cards explain anything
abnormal:

- **HTTP rate limit exceeded** or **WebSocket rate limit exceeded**
  ("Recording paused, traffic still proxied", with the current count
  against the threshold per window). Recording rate limits are set on the
  gated [Rate limits](tenant-settings.md#rate-limits) page
  (`rate_limiting`); a tenant that never had the feature never sees these.
- "Live list is behind - pause to let it catch up" when the page has more
  than 1000 updates it has not processed.
- "N rows not shown in the live list (high load) - they are still
  recorded" while the buffer is dropping rows from the live list.
- **Recording database unreachable**, with how much has gone unrecorded or
  been refused so far, when the tenant's **Database outage** choice lets
  traffic pass unrecorded or refuses it. It clears when the database is back.

What traffic does while the recording database is unreachable is the
tenant's **Database outage** choice: **Back pressure**, **Pass traffic
unrecorded**, **Refuse traffic** or **Spool to disk**
([tenant settings](tenant-settings.md#recording)). Exchanges spooled to
disk are in the list and in search once the database is back and has
stored them.

**Pause** freezes the list at the moment you press it. The pause is
stored in the URL as a timestamp, so every query the page runs while
paused (a tab switch, a reconnect, a page change) stays bounded to that
instant. It applies to every monitor tab, the page title gains
**(Paused)**, and rows still **Pending** at that moment are removed,
since their responses would arrive after the cut. While paused, the
line above the list counts the updates waiting. **Resume** clears the
pause; **Refresh** re-runs the current query and returns to page 1.

A hidden browser tab always pauses, silently, and refreshes page 1 when
it comes back. Two personal preferences on
[your account page](your-account.md#preferences) add to this:
**Pause live updates when expanding rows** pauses when you expand a
row on the HTTP or WebSocket Messages tab and resumes once the last
expanded row is collapsed; **Pause live updates when the window loses
focus** (on by default) also pauses when the window loses focus while
still visible, as on a second monitor.

Expanded rows are remembered in the URL, up to 50. With more than 20
expanded, the next live insert collapses them all; a page, time-range or
filter change collapses everything.

### Direction

With the reverse proxy switched on for the installation, every exchange
carries a direction: outbound traffic a client sent through the forward
proxy, or inbound traffic that arrived at one of the tenant's
[reverse-proxy sites](reverse-proxy.md). The **Dir** column and the
**Direction** filter (**Outbound (forward)** / **Inbound (reverse)**) tell
them apart; an inbound exchange's expanded row also names the site.

### Terminated exchanges

An exchange that did not run to completion is recorded with a
**termination**, which says who ended it:

| Termination          | Meaning |
|----------------------|---------|
| **Completed**        | Nothing ended the exchange early: the proxy wrote the whole response to the client's connection without an error. Whether the client read it, the proxy cannot see |
| **Client aborted**   | The client closed, reset or stalled the connection |
| **Upstream aborted** | The upstream closed, reset, timed out, was unreachable or failed TLS |
| **Proxy refused**    | The proxy said no, properly: a complete 4xx/5xx it sent itself (bad framing, too large, policy, capacity, a [site with no upstream](reverse-proxy.md#a-site-with-no-upstream)) or a reset the protocol mandates. A rate limit doing its job lands here, not under errors |
| **Proxy error**      | The proxy gave up: an idle timeout, an internal error, or a [streamed](pipelines.md#streaming-the-body) pipeline step that failed after part of the body went out (`pipeline failed`) |

The record also keeps the **phase** (request body, awaiting response head
or response body) and the reason. The Status, Time and Size columns mark
such rows as described above. In the expanded row's **Transport** group,
a **Termination** chip (green completed, amber client aborted, red
upstream aborted or proxy error, gray proxy refused) shows
"phase · reason", and **Response delivered / advertised** compares the
bytes the client got with what the response head promised. When no
status line was sent at all, **Response Summary** reads "No response was
sent to the client" with the termination. The **Termination** filter
selects one kind, or **Terminated (any)**.

### What happened to the upstream

Each exchange also records what happened to the upstream:

| Upstream        | Badge | Meaning |
|-----------------|-------|---------|
| **Called**      | none  | The upstream answered and its response went to the client |
| **Not called**  | none  | The exchange was answered without contacting the upstream: a pipeline's Respond or Fail on the request, a mock, or a refusal over capacity or policy |
| **Failed**      | **Upstream failed** | The upstream was unreachable, timed out, reset or closed; the termination says how. It stays **Failed** when a pipeline's On error answered in its place |
| **Replaced**    | **Replaced** | The upstream answered and a pipeline replaced its response |

The badge shows in the **Pipelines** column when a pipeline ran; with no
pipeline the cell stays blank (a mock's answer shows in the **Test**
column, a failed upstream in the status and termination). **Not called**
has no badge: a pipeline that answers on the request may still have
called other services with its Request steps, and a reverse site with no
upstream has nothing to call.

The expanded row says it in words. Under **Upstream** in the
**Transport** group is what the network or the proxy did (the upstream
answered or failed, or the proxy refused the request before contacting
it). Under **Outcome** in the **Pipelines** group is what a pipeline did,
naming the pipeline and the step ("Answered on the request by step
answer-hello of Demo 01.", "Step deny failed (blocked) and nothing
answered, so the proxy answered 502.", "On error of Demo 05 answered the
upstream failure (connection: …) with step answer-down."). A mock's
answer is in the **Test Execution** group, whose type says **Mock**.

Whether a pipeline's [On error](pipelines.md#on-error) ran is recorded
separately, because it also runs on a step's error: **On error** when it
answered the error, **On error ran** when it ran and did not answer, so
the error stood. A failed upstream that On error answered with a 200
still shows **Upstream failed**. The **Upstream** and **On error**
filters select on each. An exchange the client or the proxy ended
otherwise (a client abort, a proxy error), and one recorded before this
was kept, has no upstream value and matches only **All**.

## Filtering exchanges

The filter card above the list narrows what is shown. **URL**, **Body**,
**Status** and **Time Range** are always there, with **Clear**,
**Pause** and **Refresh** at the right; the other fields fold under
**More filters**. While they are folded, each one that is set shows as a
chip, and the chip's **×** removes it. Whether they are folded is kept
in the URL. An exchange must satisfy every field you fill in. In the
text fields a bar separates alternatives, so `shop|api` matches either;
a field searches for its first 100.
Text fields apply 300 ms after you stop typing; checkboxes, selects and
**Clear** apply at once. The label of a field with a value turns amber.

The sidebar has four quick filters for the same list, each with the number
of exchanges it leaves within the time range and the other filters:
**All exchanges**, **Client errors (4xx)**, **Server errors (5xx)** and
**In progress**. The first three set **Status**; the counts are read with
the statistics, so they follow new traffic within half a minute, and stop
at the tenant's **Max scan rows** (pointing at one says so).
**In progress** lists the requests still waiting for their answer, as they
come and go. It knows only those that arrived while the page was open, and
shows no number while the list is paused.

| Field                | Matches                                                             |
|----------------------|---------------------------------------------------------------------|
| **Methods**          | Any of the ticked methods                                           |
| **URL**              | A substring of the URL's path, up to the first `?` (use **Query Params** for the query string) |
| **Body**             | Text in a request or response body stored inline                    |
| **Headers**          | Text in a header name or value, including the headers a reverse site dropped from the request |
| **Query Params**     | Text in the query string                                            |
| **Status**           | Exact codes or a class, e.g. `200|404|5xx`; `5xx` has no upper bound, `pending` is **In progress**, and any other word matches nothing |
| **Protocol (Server)**, **Client Protocol** | HTTP/1.x or HTTP/2 on either leg; **Unknown** on the server side means no upstream was involved, as for a mock-served exchange |
| **Direction**        | Forward or reverse traffic (reverse proxy installations only)       |
| **Termination**      | Completed, one of the four terminations, or **Terminated (any)**    |
| **Upstream**         | [What happened to the upstream](#what-happened-to-the-upstream): **Called**, **Not called**, **Failed** or **Replaced** |
| **On error**         | Whether a pipeline's On error ran: **Ran** (answered or not), **Answered**, or **Ran, did not answer** |
| **Environment**      | The environment the request ran in: [**Saved**](variables-and-auth-profiles.md#saved-and-live) (and, where licensing covers [environments](variables-and-auth-profiles.md#environments), each of the tenant's), **None** for Live, or **Any**. The expanded exchange's **Environment** line names it |
| **Simulation**       | **Simulated only** or **Without simulated**, for exchanges marked **Simulated**: requests a simulation's run sent, and the calls they led to. One run's exchanges have a chip that takes the filter off. Shown while a tenant admin has [**Simulator**](tenant-settings.md) on |
| **Min Time (ms)**, **Max Time (ms)** | Response time bounds                                |
| **Request Size**, **Response Size** | Body size expressions: `>100` (bytes), `>100KB`, `>=1MB`, `<500KB`, `>100&<1MB` |
| **Exchange ID**, **Connection ID** | One exchange by its full id, or every exchange on one connection, inbound or outbound |
| **Time Range**       | A rolling range from **Last 1 minute** to **Last 30 days** (default **Last 1 hour**), **Today**, **This week** or **This month**, or **Custom** with **From Date** and **To Date**, pre-filled with the last ten hours; both are required and From must precede To. The ‹ › buttons beside it step to the window before or after. There is a [longest range](#how-long-a-range-live-shows) |

A field that does not parse shows its error and disables **Refresh**
("Fix validation errors first"). Filters apply to the live
stream too, so a filtered view keeps filling with matching exchanges
only. Live matching on **Body** uses the first kilobyte of each body and
skips pending rows; press **Refresh** for a full search. A query that
takes longer than five seconds is abandoned with "Query timed out. Try a
shorter time range or fewer filters."

When any filter is active the query is capped to the tenant's most recent
rows (**Max scan rows** on the **Monitor and search** card of the
tenant's [**Display**](app:/tenants/{tenant}?tenants_tab=display) section,
set by a tenant admin, one million by default). If the cap cut the window
short, a notice under the panel gives the times that were searched, such
as "Searched 12:03:10 to 12:03:43, the newest 1,000,000 rows", and links
to [search](search.md) for the full history.

### How long a range Live shows

Live shows at most 30 days at a time, and at most 24 hours for a tenant
with [hourly partitions](storage-and-retention.md#partitions), whose
tables have one partition for every hour of the range. The limit is the
same on every tab.

- **Time Range** choices that are too long are greyed out, with the limit
  beside them. **Today** is always there.
- **Custom** can be anywhere in what the tenant keeps, but no longer than
  the limit. When **From** and **To** are further apart, **To** is kept,
  **From** is moved up to it, and a notice says where the range now
  starts. To look further back, move **To** first; ‹ › move both. A **To**
  in the future counts as now, and becomes it when the range is shortened.
- A link to a longer range opens as the last part of it, with the same
  notice.

The notice links to [search](search.md), which has no such limit.

## Bodies

A body is recorded as the bytes pass through, without slowing the
forwarding. Up to the installation's inline threshold (64 KiB unless
`ALTERNERA_BODY_INLINE_THRESHOLD_BYTES` says otherwise) it is
stored in the database with the exchange. Beyond that the default is to
keep the first 64 KiB and count the rest: the record is marked
**truncated** with the true total size, and the client still receives the
whole body.

A compressed body is decompressed before storage so that it can be
searched, and the **Size** column marks it as stored decompressed.

Expanded bodies get **Prettify** and **Raw** for JSON, XML and HTML,
**Expand nested** on a prettified JSON body that embeds JSON (**Raw**
returns to the body as recorded), a copy button and **Find in body**,
which marks every match of what you type in the body as shown (any
case; **Enter** and **Shift**+**Enter** step through them, **Ctrl**+**F**
or **⌘F** in the body goes to it); header and
query-parameter lists have **Copy all**. An XML body with a `DOCTYPE`
declaration is shown as recorded, not prettified. A binary body shows a
hex preview of its first kilobyte and a download link.

### Storing and downloading large bodies

For domains listed on the **Large payload file storage** card of the
tenant's [**Storage**](app:/tenants/{tenant}?tenants_tab=storage) section
(tenant admins) a body beyond the inline threshold is spilled to a file instead,
and the expanded row offers **Download full content**. The row's
**Actions** menu adds a host or domain to that list (see
[the Actions menu](#the-actions-menu)).

A body larger than the tenant's **Max body size** (100 MiB by default,
on the **Body size limits** card of the same page) keeps only its first
**Max body size** bytes, in a file or within the
inline 64 KiB as above; the record is marked **truncated** with the true
total size, and the client still receives the whole body. A request that
creates or updates a mock (the `ALTERNERA-TEST-*` headers, see
[mocks](mocks.md)) keeps its whole response body whatever the limit,
because the mock is built from it.

A large body is also cut short while the tenant has reached its
[storage limit](storage-and-retention.md#storage-limits) or the server's
disk is almost full.

## Exchange detail

Clicking a row expands it into a **Request** and a **Response** column.
The groups **Request Summary**, **Client**, **Transport**, **Test
Execution**, **Request Content**, **Response Summary**, **Timing**,
**Pipelines** and **Response Content** can be collapsed, and collapsed
groups are remembered in the URL. A row expanded while still **Pending**
spins until the response arrives.

- **Request Summary** — **Exchange ID** (with a copy button), **URL**
  (without its query string, which is never shown raw), **Forwarded To**
  and **Forwarded Host** when a pipeline sent the request elsewhere (see
  below), **Method**, **Requested At** and **Body Size**.
- **Client** — **Client IP**, **User Agent** (the request's `User-Agent`
  header, whatever its capitalisation, when it had one), the **Proxy
  User** the connection authenticated as, the **Auth Method** that
  admitted it and the **Auth IP** when an address-based method did.
- **Transport** — **Protocol Flow** ("Client → HTTP/2 → Upstream
  HTTP/1.1", with a **bridge** badge when the two sides differ,
  "WebSocket (upgraded)" for a 101, "— (no upstream)" when the proxy
  answered itself), **ALPN Protocol**, the **HTTP/2 Stream** id, the
  direction, a **Reverse Site ID** for inbound traffic, the
  [termination](#terminated-exchanges), the inbound and outbound
  connection ids with **Show →** buttons that switch to the
  [Connections](app:/monitor?monitor_tab=connections) tab, and the
  [trace](#traces).
- **Test Execution** — when a test matched: its name, type, priority and
  result; the assertion results in a **Request assertions** and a
  **Response assertions** group (a spy has both, a mock only the first),
  each with "N passed, M failed" and the expected and actual values; the
  **Test ID** with **Edit**, and the **Execution ID** with **Show**.
- **Request Content** — **Headers**, **Trailing Headers**, **Query
  Parameters** and the request body. On a
  [reverse site with **Forward headers** on](reverse-proxy.md),
  **Headers dropped by the site** lists the forwarding headers the client
  sent and the site removed before sign-in and the pipelines
  (`X-Forwarded-Prefix`, `X-Original-URL` and the like): no step and no
  upstream saw them, and they are not among **Headers**. The **Headers**
  filter matches them all the same, so `x-original-url` there finds the
  clients that sent one.
- **Response Summary** — **Status**, **Responded At**, **Body Size**.
- **Timing** — **Response Time** (request arrival to the start of the
  response); **Time To First Byte** (arrival to the moment the proxy had
  the response head: the upstream's, a mock's or a step's answer, not
  when it sent anything); **Request Body Received** (arrival to the last
  request-body byte; absent for bodyless requests); **Test matching**
  (how long the proxy took to decide which mock or spy, if any, answers,
  every lookup added together; the tooltip says how it was answered:
  compiled, interpreted, or no host tests when no test names the host;
  absent when a pipeline answered first); **Retries** (upstream attempts
  before this response, when there were any); and **Metadata**, what the
  proxy noted while handling the exchange, when there is something:
  **Secrets written to** (which parts a pipeline step wrote a secret
  into: URL, request headers or body, response headers or body,
  variables), **Body** (per side, whether the pipelines held the body
  whole or streamed it, and whether a held body larger than the spool
  threshold was spooled to disk), **Test** (mock or spy) and **Pipeline
  time**. Exchanges recorded before this field existed show none.
- **Pipelines** — when pipelines applied, see below.
- **Response Content** — **Headers**, **Trailing Headers** and the
  response body.

### The Pipelines group

**Applied Pipelines** lists the [pipelines](pipelines.md) that matched,
with the evaluation mode (**COMPILED** or **INTERPRETED**), the
pipelines' time and the compiled pipelines version.

The time has three parts. Waiting for a held body is in none of them.

- **matching**: finding the tenant's pipelines and matching them.
- **request**: the steps on the request head and body.
- **response**: the steps on the response head and body. That includes
  **After**, the section of a pipeline that runs on the response, and
  [**On error**](pipelines.md#on-error), the one that runs when a step
  fails ([the sections](pipelines.md#the-sections)).

When steps waited on calls outside the proxy, **of which outbound**
follows. It is the part of request and response spent on:

- the calls of a [Request](plugin-request.md) step, a step that calls
  another service: every attempt and redirect, failed calls too;
- fetching an [auth profile's](variables-and-auth-profiles.md) token.

A [Call](plugin-call.md) step, which runs another pipeline, is not
outbound in itself; the Request steps of the pipeline it calls are.

Last come the steps' **reductions**, the work every pipeline's steps did
as the Erlang VM counts it, which does not change with the machine's
load (matching is not in it). A **!** after the reductions means some
steps ran work outside the VM (a WebAssembly, Camel or Command step),
which the count leaves out; the tooltip says how long it took.

Each step's own time and reductions are in the execution. Exchanges
recorded before the split show the request-head time alone: matching
and the request-head steps.

**Show** beside the time opens the flow of the innermost pipeline that
ran and still exists, on its **Executions** tab with this exchange's
execution selected, whatever time range that tab was on. **All steps**
opens the [pipeline executions](#the-pipeline-executions), with each
pipeline's steps and the reason for any skipped one; when no pipeline of
the exchange exists any more, **Show** opens those and **All steps** is
not offered.

Each pipeline is listed by name, in the order it ran, with its id,
**Show** (its flow on **Executions**, this exchange's execution
selected) and **Edit** (the pipeline editor, previewing against this
exchange: [**Linked exchange**](pipelines.md#previewing-against-the-recorded-exchange)).
A pipeline deleted since keeps the name it last had, marked **deleted**;
its **Show** opens its
[flow as it ran on this exchange](pipelines.md#a-pipeline-as-it-ran) at
the revision the exchange recorded, and one with no recorded revision
has no **Show**. See [executions](pipelines.md#executions).

**Outcome** says what a pipeline did to the upstream and whether its On
error ran, naming the pipeline and the step
([what happened to the upstream](#what-happened-to-the-upstream)).
**Calls** links to the [calls the pipeline made](#calls-a-pipeline-made).
Under the list, [**Changes**](#what-the-pipelines-changed) shows what
the pipelines did to the exchange. On an exchange without a response the
group sits at the foot of the **Response** column.

### What the exchange records

The request method and headers are the ones forwarded, after the
pipelines; the URL and the `Host` header are the ones the client sent,
because mocks and searches match on the address the client asked for.
When a pipeline's request steps sent the request elsewhere (another
host, port, scheme, path or query, or another `Host`), the exchange also
records **Forwarded To** (`forwarded_url`) and, when the `Host` sent
differs from the client's, **Forwarded Host** (`forwarded_host`). Both
are empty on an exchange no pipeline moved, on a reverse-proxied one
whose site sends it to its upstream as configured, and on a mocked one,
which is never forwarded. When a pipeline changed the head, the exchange
also keeps the request as the client sent it (`original_request`), with
its headers redacted and masked like the recorded ones; the
[pipeline preview](pipelines.md#previewing-against-the-recorded-exchange)
starts from it.

The response headers are the ones returned to the client, including the
`Content-Length` or `Transfer-Encoding` and the `Connection` the proxy
wrote when it built the head itself (a mock, a pipeline's answer, a body
a pipeline rewrote or held for a spy, a failure of its own). On HTTP/2 a
mock or an answer carries a length too, an upstream's response only when
the upstream sent one, and no response carries a `Connection`. When a
pipeline changed them, the exchange also keeps the headers as the
upstream (or the mock that answered) sent them (`original_response`),
redacted and masked the same way, and the preview starts its response
from those.

When a pipeline's [body transformation](pipelines.md#body-transformations)
rewrote a body, that body gets an **After pipelines** / **Before
pipelines** switch. **After pipelines** (shown first) is the body the
pipelines produced, masked like the recorded body but without a peek
button or **Raw**. **Before pipelines** is the body as the client or the
upstream sent it, or for an exchange a mock answered, the mock's own
body. The body after the pipelines is stored by the same rule as the
recorded body (see [Bodies](#bodies)): beyond the inline threshold it is
kept whole only for a domain under **Large payload file storage**, and
otherwise the switch shows its first 64 KiB under the usual truncation
warning, with its full size. For any host only its first 64 KiB is kept
when it is larger than **Max body size**, or larger than 32 MiB on a
tenant that redacts bodies (see [Redaction](#redaction)); the warning
says which. A body after the pipelines that could not be stored says
why.

### The Actions menu

The **Actions** menu sits in the header of the **Response** column, so a
row has to be expanded to reach it. For a Developer or an Administrator
([who may create a test](tests.md#who-may-create-a-test)) it offers:

- **Replay** for HTTP exchanges ([replaying an exchange](replay.md));
- **Create Mock** (not for a 1xx such as a WebSocket upgrade's 101) and
  **Create Spy**, once the exchange has a status code, both pre-filled
  from the exchange. **Create Mock** uses the response headers and body
  before the pipelines, because a mock's answer goes through the response
  steps again when it is served;
- **Save as pipeline test** when pipelines applied
  ([pipeline tests](pipeline-tests.md#saving-a-test)).

It also offers them **Create Pipeline**, which opens a
new pipeline's flow on a pipeline that matches requests like this one
([starting from a recorded exchange](pipelines.md#starting-from-a-recorded-exchange)),
and **Save as example**, which takes the request
as an example of an API definition's operation
([save as example](api-definitions.md#save-as-example)).

The menu then names the host it acts on, with **Passthrough** items
(see below) and **Store large payloads `api.example.com`** and **Store
large payloads `*.example.com`**, which add the host, or the domain and
every host below it, to **Large payload file storage**. On the monitor it
ends with **Extract cert from host**, which opens the tenant's
**Verification** page with the host and port filled in
([adding a CA from a host](certificates.md#adding-a-ca-by-upload-or-from-a-host)).

### Passing a host or domain through

For an exchange to `api.example.com` the **Actions** menu offers
**Passthrough `api.example.com`** and **Passthrough `*.example.com`**
("and example.com itself" under it), each after a confirmation:

- In **Record all** mode the first adds the exact host to the tenant's
  **Passthrough hosts**, which matches that host only. The second takes
  the registrable domain (`example.com` for `api.example.com`) and adds
  two entries, `example.com` and `*.example.com`: the domain and every
  host below it. An IP address has no domain, so only the first is
  shown.
- In **Record selected** mode the same items remove entries from the
  **Recorded hosts** instead: the first every entry that matches the host
  (a `*.` entry above it included), the second the domain, its `*.` entry
  and every entry for a host below it.

**Store large payloads `*.example.com`** writes the same two entries to
the file-storage domains. The host list syntax is on
[tenant settings](tenant-settings.md#recording). A passed-through HTTPS
host is tunnelled without interception; a plain-HTTP request to one is
still forwarded but no exchange is written. Both count on the
[Passthrough tab](monitor-tabs.md#passthrough), whose own **Actions**
menu [starts recording the host again](monitor-tabs.md#recording-a-passthrough-host-again).

These items change the tenant's settings, so they work for tenant admins
only: every member sees them, and anyone else gets "Failed to update the
passthrough hosts" (or "Failed to update recorded list", "Failed to
update file storage domains").

### The pipeline executions

**All steps** in an expanded exchange's **Pipelines** group opens
**Pipeline Executions**: every pipeline that ran on the exchange, drawn
the way they ran. The top says once what they share: the method, when it
ran, the engine time against the evaluation time, the **Reductions** of
every pipeline's steps together, the **Evaluation Mode** badge, the
exchange and request IDs with copy buttons, and how the steps ended (the
step and pipeline that answered, an error, the On error that handled it).

Below, each pipeline is a card with its name, priority, step count, its
own steps' reductions and an **Edit** link to the editor. A pipeline that
a Continue passed on to sits inside the card of the one before it,
between that pipeline's **Before** and **Implementation** steps and its
**After** steps, since the After steps ran on the response on its way
back out. Each section is folded under its name and its steps' ids; the
innermost card, the card of the pipeline that answered and any section
with a failed step are unfolded. The chevron beside a card's name
collapses the card to its header, hiding its own steps and details but
not the pipelines inside it, so the outer pipelines can be folded away
around the one you are reading. The answering card is marked
**answered**, and **Details** on a card holds the pipeline's
description, the execution ID and the pipeline ID. **View pipeline** at
the bottom opens the innermost pipeline's
[flow](pipelines.md#the-flow-view), previewing against this exchange;
each card's **Pipeline** link does the same for its pipeline. Beside the
cards (below them on narrow screens) is
[what the pipelines changed](#what-the-pipelines-changed).

The open window is kept in the address as a `pipeline_executions`
parameter naming the exchange, on the monitor and in
[Search](search.md) alike: reloading opens it again and **Back** closes
it. An exchange that is gone, belongs to another tenant or had no
pipeline run on it opens the page without the window.

### What the pipelines changed

**Changes on this exchange** shows what the pipelines did to an
exchange: in the **Pipelines** group of its expanded row (labelled
**Changes**, under **Applied Pipelines**) and beside the cards in the
[pipeline executions](#the-pipeline-executions). With several pipelines
it is their net effect.

- **Request** — method, URL and headers before and after, from
  `original_request`. The URL and `Host` after the pipelines are the
  recorded **Forwarded To** and **Forwarded Host**. An exchange recorded
  before those were kept takes the URL the pipeline executions recorded,
  and as `Host` that URL's host when a pipeline moved the request.
  Without executions the address comes from the upstream connection the
  request was sent on, and the panel says that a changed path or query is
  not recorded; with neither it says the forwarded URL is not recorded.
- **Response headers** — before and after, from `original_response`. On
  an exchange recorded before those were kept, the headers the steps set
  or removed are listed with the values as returned. `Connection`,
  `Keep-Alive`, `Content-Length` and `Transfer-Encoding` are not listed:
  the proxy writes them, never a step.
- **Bodies** — a line diff when a pipeline rewrote them, with the full
  bodies behind **Show full bodies**. A JSON body is pretty-printed on
  both sides and its lines are paired without their indentation, so a
  step that wraps the body in a new array or object shows only the lines
  it added, and an element added to or removed from an array shows as one
  block. **Show raw diff** compares the bodies as they were sent (key
  order, spacing and escapes included). When the body before the rewrite
  was stored only in part, the reason is shown instead of a diff. When
  the body after it was kept only in part (its host is not under **Large
  payload file storage**, or it is over one of the limits above), the
  panel diffs the kept starts, at most the first 64 KB of each, and says
  so: a rewrite that changed the length moves where the cut falls, so the
  end of that diff marks the cuts, not a change. When the body after it
  was not kept at all, the panel says so.
- **Who made the response**, when no upstream sent it as it came back: a
  line at the top of **Response** says it was answered from the
  [response cache](caching-and-store.md#the-response-cache), by a
  pipeline's step (a Respond, or an On error that answered) without
  calling the upstream or in place of its response, or by the proxy with
  the [pipeline error answer](pipelines.md#the-error-answer) because a
  step failed and nothing answered it. Such a response is a change even
  when no header or body row shows one.

The panel is read from what the exchange itself records, so it shows
even when the pipelines do not record executions, and on a row expanded
the moment the exchange completes. Recorded executions add why a body
was not rewritten (a step that was skipped or failed); on an exchange
recorded before `original_request` was kept they also give the URL
before and after and name the step that answered or failed. An exchange
whose pipelines changed nothing it records shows **No changes**.

Every value here is redacted and masked, for an Administrator too, with
no **Show value** button: use the one in the exchange's own headers and
bodies. A masked header, query parameter or body field that a pipeline
changed still shows as changed (the mask token struck through and shown
again as the new value), and a body whose change lies only in masked
text says so instead of showing a diff.

### Calls a pipeline made

A pipeline's Request step sends its call through the proxy's forward
side, so the call is recorded as an exchange of its own, linked to the
exchange whose pipeline made it:

- On a call, the **Called by pipeline** group on the right shows the
  method and path of the exchange that made it (`GET /v1/orders/42`) and
  the first eight characters of its id; when that exchange is no longer
  recorded, the link says **Called by** and the id alone. It opens that
  exchange on its own, expanded, through the **Exchange ID** filter, with
  the other filters cleared.
- On an exchange whose pipeline made calls, **N calls** on the **Calls**
  line of the **Pipelines** group (counted when the row is expanded)
  opens a new browser tab with the [HTTP](app:/monitor?monitor_tab=http)
  tab listing those calls under a **Calls of** chip, with no other
  filter, in the exchange's tenant, on a **Custom** range from the minute
  before the exchange to a day after it, so an old exchange's calls are
  there too. The chip's **×** removes the filter (**Clear** does
  too); the tab you came from stays as it was.

The chip's filter is the monitor's `parent_exchange_id` parameter, so
`/monitor?monitor_tab=http&parent_exchange_id=` followed by an
exchange's full id opens its calls directly. It applies to the live
stream like the other filters. In [search](search.md) the same filter is
the **Called By (Exchange ID)** field, which takes a full id.

### Traces

Every exchange belongs to a **trace**: the client's exchange and every
call its pipelines made, at any depth, share one trace id. A call whose
own forward-side pipeline makes another call is in the same trace, so
the trace is the whole chain, where **Called by** is one step of it. A
replay that fetched a token first and the token request share a trace
too.

The trace id is in the W3C Trace Context format, 32 hexadecimal digits.
An exchange that starts a trace uses its own id without its dashes. When
the client sends a valid `traceparent` header, the exchange joins the
client's trace instead, so the proxy's recordings line up with the
client's own tracing. The header is only read: the request reaches its
upstream as the client sent it. An invalid `traceparent`, or two of
them, is ignored.

The **Transport** group shows the trace after the pipeline-call links:
**Trace** and the id, with a copy button, and how many exchanges the
trace has. An exchange alone in a trace of its own id shows none, since
that id is its own exchange id; one that joined a client's trace shows
it even alone. When the trace has more than one exchange, **Show trace**
opens it over the table, which stays as it was behind it. The window
lists the trace's exchanges as a tree, each call under the exchange that
made it, with its method, URL, status, response time and a bar showing
when it ran within the trace. **(this exchange)** marks the one it was
opened from. Click an exchange to see its details in the window
(**Request Summary** open, the other sections closed); several can be
open at once. **Open** closes the window and opens that exchange in the
table.

The trace is looked up within 60 minutes either side of the exchange it
was opened from, so a client that reuses one `traceparent` for hours
shows the exchanges of those two hours. A call whose caller retention
has removed is shown under **… older exchange no longer retained**. The
window lists at most 200 exchanges; past that it says so, and **Show all
N in the table** lists the whole trace in the
[**HTTP**](app:/monitor?monitor_tab=http) table under a **Trace** chip,
with the other filters cleared; the chip's **×** removes it.

The chip's filter is the monitor's `trace_id` parameter, which takes the
32 digits, the id with dashes, or a whole `traceparent` value. In
[search](search.md) it is the **Trace ID** field. The open trace window
is kept in the address as a `trace` parameter naming the exchange it was
opened from: reloading opens it again, **Back** closes it, and the
address opens it for anyone who can read that tenant's traffic. An
address whose exchange is gone, belongs to another tenant or is alone in
its trace opens the monitor without the window.

A pipeline's calls can carry the trace to the services they call as a
`traceparent` header, so those services' logs can be matched to the
proxy's recordings: see **Send a traceparent on pipeline calls** in
[tenant settings](tenant-settings.md#recording) and the Request step's
**Send traceparent** ([pipelines](pipelines.md)). The header names the
call's own exchange as its parent, so a service's log of it leads back
to the call's row. It is off by default. A reverse site can give the
requests it forwards one too: see **Send traceparent** in
[reverse proxy](reverse-proxy.md#trace-and-timing-headers). On the
forward proxy, the client's request is never given one.

## Correlation IDs

Some integrations pass on an id of their own, such as
`X-Correlation-ID`, and no `traceparent`. Their backend calls then end up
in traces of their own. Name that header as the tenant's **Correlation
header** ([tenant settings](tenant-settings.md#recording)) and each
exchange records the header's value, at the forward and the reverse
proxy. An exchange recorded before the header was named has none.

The value shows as **Correlation ID** in the **Transport** group. An
exchange's trace then includes the exchanges with the same correlation
ID, so **Show trace** on an inbound request lists the backend calls made
for it.

An exchange records no correlation ID when:

- the request has no such header, or more than one;
- the value is empty, longer than 200 bytes, or not printable text;
- the header is on the tenant's [redaction](#redaction) list.

The value is masked wherever it shows when the header it came from is on
the tenant's masking list, and searching for it then finds nothing for
those who see it masked. That also holds for exchanges recorded under a
header the tenant named before.

To list one ID's exchanges, use the **Correlation ID** field in
[search](search.md), or the monitor's `correlation_id` parameter. Both
take the whole value, in the case it was sent. When the trace window of
an exchange with a correlation ID has more exchanges than it lists,
**Filter the table** sets that filter under a **Correlation** chip. The
table then lists the exchanges with the ID, and not those that belong to
the trace alone.

A reverse site can add the header to requests that come without it: see
**Send the correlation header** in
[reverse proxy](reverse-proxy.md#trace-and-timing-headers).

## Retention

Recorded data is kept per tenant for a set number of periods, four weeks
by default, and then dropped together with the body files it referenced.
Tenant admins set it on the tenant's
[**Storage**](app:/tenants/{tenant}?tenants_tab=storage) section; see
[retention policies](storage-and-retention.md#retention-policies) for the
bounds and the per-table settings, and
[the cleanup worker](storage-and-retention.md#the-cleanup-worker) for when
data goes.

## Masking

Header values, query parameters and body fragments that match the
tenant's masking lists (the **Data masking** card on the tenant's
[**Privacy**](app:/tenants/{tenant}?tenants_tab=privacy) section, for
tenant admins: masked headers, masked query parameters and body
patterns) are replaced by the mask token when displayed, in red
monospace so a masked value is recognisable. Masking changes only what
is shown: the exchange is stored in full. WebSocket message payloads are
masked the same way on the
[**WebSocket Messages**](app:/monitor?monitor_tab=websocket_messages)
tab. A new tenant starts with the installation's default lists, which
hide the usual credentials: among the headers `Authorization`, `Cookie`,
`Set-Cookie` and the common API key headers. A session cookie is thus
hidden both where the server hands it out and where the client sends it.
A body is masked whatever its content type says, a binary one
included: its bytes stay as recorded unless a pattern matches in them.

**Allow filtering on masked data**
([tenant settings](tenant-settings.md#masking)) decides whether a search
may still match the hidden values; off, the default, every search treats
them as absent, at some cost in search time. Use masking to keep tokens
and personal data off screenshots and shared screens, and away from
members and API keys that have no need of them.

### Who sees the recorded values

Masking applies wherever recorded data leaves the server: the monitor
and search, a body download, the JSON:API and the MCP tools, and a
test's stored headers and bodies read over the API. It is lifted for
whoever acts as an Administrator of the tenant
([roles](members-and-clients.md#roles)), since an Administrator
configures the lists and could empty them, and for the members and API
keys an Administrator has given
[**May see masked values**](members-and-clients.md#may-see-masked-values).
Below, "an Administrator" includes them:

- **In the web application** an Administrator still sees masked values
  first and reveals one value at a time. Next to each masked header,
  query parameter and WebSocket session URL, and beside the controls of
  a body or WebSocket payload that has masked parts, an eye button,
  **Show value**, shows the value in place and turns into **Hide value**.
  A shown value is masked again when its row is collapsed, when the list
  is filtered, paged or refreshed and when the tenant is switched, so a
  screen is never left unmasked. Other members do not get the button,
  and the recorded value is not sent to their browser.
- **An Administrator's searches match the recorded values** whatever
  **Allow filtering on masked data** says.
- **A body download** is the stored file for an Administrator. For
  anyone else the body is decompressed if it was stored compressed,
  masked by the body patterns and then sent; when it cannot be
  decompressed and the tenant has body patterns, the download is
  refused.
- **An API key** reads recorded values when both the key and its owner
  may, each by the **Administrator** role or by **May see masked
  values**. A key never borrows from its owner, nor the owner from the
  key, so a plain key of a member who may see them still reads masked.
- **A test read masked can be sent back.** On a write the mask token
  means "keep the stored value": a header or query value equal to the
  token keeps what is stored for that name, and is refused when nothing
  is. A body is kept when it comes back exactly as it was read; a body
  that contains the token and was edited elsewhere is refused, because
  the hidden parts cannot be put back.

Masking a mock's stored response does not keep it from the clients the
mock answers: whoever sends a matching request through the proxy
receives the response as stored.

## Redaction

Redaction removes data before the exchange is stored. A redacted value is
gone from the record and cannot be recovered; the upstream still receives
the original request. Enable it with **Redact before storing** on the **Data redaction** card
of the tenant's [**Privacy**](app:/tenants/{tenant}?tenants_tab=privacy)
section (tenant admins), with its own header, query-parameter and body-pattern
lists, separate from masking. A redacted query parameter is redacted in
every URL the exchange keeps: the one the client asked for, the one a
pipeline sent the request to, and the request as it was before the
pipelines. A WebSocket handshake's headers, query and URL are redacted
the same way, in its exchange and in its session. A WebSocket message,
text or binary, has the tenant's body patterns applied. Of a message too
long to be kept whole, a match that starts in the part that is kept is
redacted whole, unless it ends more than 64 KB past that part.

A matched test's [execution](tests.md) is redacted by the same lists: the
query and body it keeps of the request, and the values its conditions and
assertions compared. Whether an assertion passed is decided on the real
values and does not change. An assertion on a body that holds a redacted
value says only that it passed or failed, with the body as redacted.

A pipeline's [Configuration step](pipelines.md#the-configuration-plugin)
can add header names, query parameters and body patterns (for the
request or the response body) for the exchanges it matches, even while
the tenant's redaction is off, and can turn recording off for them
(**Record exchange**). For a WebSocket, its lists apply to the
handshake, and its body patterns to every message after it: those for
the request body to what the client sends, those for the response body to
what the upstream sends. They apply to the execution of a matched mock or spy as well.

A secret a pipeline step sends (`{{secret.NAME}}`, see
[pipelines](pipelines.md#tenant-variables-and-secrets)) is recorded as
its reference wherever the step put it, whether redaction is on or off:
the proxy puts the value in only as it writes the request to the
upstream, after the recording has taken the request. The tenant's lists
still apply to everything else. The exchange's **Metadata** says which
parts a step wrote a secret into, and
[**Secret Written To**](search.md#advanced-search) finds them.

### Large bodies under body patterns

A body spilled to a file and larger than 32 MiB is redacted a chunk at a
time, so it is never held in memory whole, and the file keeps the
redacted bytes. On a tenant with body redaction patterns this has
consequences:

- A compressed body over 32 MiB is not kept: it cannot be redacted
  without inflating it, and the exchange says its body could not be
  captured.
- A compressed body is inflated for redaction even when response
  decompression is off. One that cannot be inflated is not kept: one cut
  at a size limit, one that decodes past 32 MiB, or a corrupt one.
- A body the redaction could not finish is not kept, such as one with a
  single matched value of more than 8 MiB.
- A match of about 1 MiB or more that needs a closing character, such as
  a very long quoted JSON value, can be missed.
- A body after the pipelines that large is not kept at all.

A secret that must never reach disk is best kept out of recording by
scope: ignore the host, or switch the tenant to **Record selected**.

Continue with [the other monitor tabs](monitor-tabs.md) or
[pipelines](pipelines.md).
