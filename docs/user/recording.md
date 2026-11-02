---
title: Recording and the monitor
section: Basics
order: 2
summary: What an exchange contains, how to read the HTTP tab, and how long recorded data is kept.
verified: "0.1.0"
---

Every request that passes through the proxy is recorded as an
**exchange**: the request head and body, the response head and body,
timing, how the exchange ended, and the connection it travelled on. The
monitor shows them as they arrive.

## The monitor

The [**Live Monitor**](app:/monitor) page has one tab per kind of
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
[the other monitor tabs](monitor-tabs.md). All of them share the time
range and the pause state, which live in the page URL: a reload, a shared
link or the back button restores the same view. The monitor shows the
current tenant's traffic only.

### HTTP Statistics

The **HTTP Statistics** panel at the top of the
[HTTP](app:/monitor?monitor_tab=http) tab summarises the exchanges the
list below it shows: the same time range and the same filters. It has
four cards and collapses with the chevron in its header (the collapsed
state is kept in the URL):

| Card | Shows |
|------|-------|
| **Requests** | Exchanges recorded in the range |
| **Errors** | Share of those that answered 5xx or were terminated early, with the count below; amber when there is at least one. A 4xx is not counted |
| **Avg response** | Average time to complete, over the exchanges that have one |
| **Data transferred** | Request plus response body bytes |

A card shows "-" until the first read lands, when the read failed or
when there is nothing to compute from, and a share too small to print
reads "<0.1%". On a busy tenant the
cards cover the newest **Max Scan Rows** exchanges of the range rather
than all of it (see [Monitor and search](tenant-settings.md#monitor-and-search)), and the line
under **Requests** says so.

#### How the cards refresh

The cards are read from the database, not counted from the rows that
stream into the list, so they are always what a reload would show. They
are read:

- when the list loads: on opening the tab, on a filter or time range
  change, on **Clear**, on **Refresh** and on resuming from a pause. A
  page change does not read them, since they do not depend on the page;
- again every 30 seconds while the tab is open and the browser tab is
  visible.

A read runs in the background and never holds the list up. While one is
under way the cards keep the figures they had, dimmed, and switch when
it lands; after a filter change they can therefore show the previous
filter's figures for a moment.

Between two reads the list keeps moving and the cards do not, so they
can be up to 30 seconds behind it. A read that takes long is repeated
less often: the next one waits at least ten times as long as the last
one took, so a five-second read comes back every 50 seconds rather than
every 30. While the monitor is paused the cards stay frozen with the
list. While the panel is collapsed nothing is read, and opening it
brings them up to date.

The [WebSocket Statistics](monitor-tabs.md#websocket-sessions) and
[Connection Statistics](monitor-tabs.md#connections) panels refresh the
same way, except that they are read with every list load, a page change
and a collapsed panel included, and that the list waits for the read.

Rows stream in live through a buffer that batches them, so under heavy
load they arrive a few hundred milliseconds apart rather than one at a
time and the page stays responsive. Below the cards a banner explains
anything abnormal: **HTTP rate limit exceeded** or **WebSocket rate limit
exceeded** ("Recording paused, traffic still proxied", with the current
count against the threshold per window), "Live list is behind - pause to
let it catch up" when the page has more than 1000 updates it has not
processed, and "N rows not shown in the live list (high load) - they are
still recorded" while the buffer is dropping rows from the live list.
What the traffic itself does while the recording database is
unreachable is the tenant's **Database outage** choice
([tenant settings](tenant-settings.md#recording)).
Recording rate limits are
set on the gated [Rate Limiting](tenant-settings.md#rate-limits) card
(`rate_limiting`); a tenant that never had the feature never sees the
rate-limit states.

## The HTTP tab

The [list](app:/monitor?monitor_tab=http) shows 20 exchanges per page,
newest first, and cannot be sorted; [search](search.md) is the sortable
view. New rows are only
inserted on page 1; on a later page a banner counts them and offers
**Go to Page 1**. The banner counts every new exchange, including ones
the current filters would hide. The page number is in the URL, so a
reload or a shared link lands on the same page; changing a filter or
the time range, or **Clear**, starts over on page 1, and a page past the
end (rows aged out of the window since the link was made) shows the last
page instead.

| Column        | Shows                                                                 |
|---------------|-----------------------------------------------------------------------|
| **Timestamp** | When the request arrived, in your timezone (the header names it), with microseconds |
| **URL**       | The URL without its query string (the query is in the expanded row)   |
| **Method**    | The HTTP method                                                       |
| **Status**    | The status code, or **Pending** while the response is still open. A [terminated exchange](#terminated-exchanges) shows an amber badge with the status the client did not get in full, **No response** when there was none, or **Failed** when the status is 0 |
| **Dir**       | **OUT** for forward-proxy traffic, **IN** for reverse-proxy traffic; only present when the reverse proxy is enabled for the installation |
| **Protocol**  | Client protocol → upstream protocol, e.g. HTTP/2 → HTTP/1.1           |
| **Time**      | Response time; a live counter while the exchange is pending; muted on a terminated exchange, where it measures the tear-down rather than the upstream |
| **Size**      | Request and response body sizes; ✂️ when a body was truncated, 🗜️ when it was stored decompressed; on a terminated exchange "↓ delivered / advertised" |
| **Pipelines** | Whether pipelines acted on the exchange, with the evaluation mode and the time its pipelines took (matching and the request and response phases together, a held body's decoding and encoding included), without the outbound part, the time Request steps spent waiting on calls outside the proxy; the tooltip names the outbound part, splits the rest into match and execution, and execution into request and response, and each step's own time is in the executions; the badge opens the [flow](pipelines.md#executions-in-the-flow) of the innermost pipeline that still exists, on **Executions** with this exchange's execution selected, or, when none of them exists any more, the exchange's [pipeline executions](#the-pipeline-executions). Under it, [what happened to the upstream](#what-happened-to-the-upstream) when it was not simply called, and **On error** when a pipeline's On error ran |
| **Test**      | Whether a test matched, and whether its assertions passed; links to the execution |

Columns drop out as the window narrows: **Dir** and **Protocol** first,
then **Size**, **Pipelines** and **Test**, then **Method**. Column widths can
be dragged and put back with **Reset column widths**.

### Live updates and pausing

**Pause** freezes the list at the moment you press it. Pausing is stored
in the URL as a timestamp, so every query the page runs while paused —
a tab switch, a reconnect, a page change — stays bounded to that instant
and nothing recorded later leaks in. It applies to every monitor tab at
once, the page title gains **(Paused)**, and rows still **Pending** at
that moment are removed, since their responses would arrive after the
cut. **Resume** clears it; while paused, the expanded filter panel counts
the updates waiting. **Refresh** re-runs the current query and returns to
page 1.

A hidden browser tab always pauses, silently, and refreshes page 1 when
it comes back. Two personal preferences on
[your account page](your-account.md#personal-settings) add to this:
**Auto-pause live updates when expanding rows** pauses when you expand a
row on the HTTP or WebSocket Messages tab and resumes once the last
expanded row is collapsed, and **Pause live updates when window loses
focus** (on by default) also pauses when the window loses focus while it
stays visible, as on a second monitor.

Expanded rows are remembered in the URL, up to 50 of them. With more
than 20 rows expanded the next live insert collapses them all, and a
page, time-range or filter change collapses everything.

### Direction

With the reverse proxy switched on for the installation, every exchange
carries a direction: outbound traffic that a client sent through the
forward proxy, or inbound traffic that arrived at one of the tenant's
[reverse-proxy sites](reverse-proxy.md). The **Dir** column and the
**Direction** filter (**Outbound (forward)** / **Inbound (reverse)**) tell
them apart; an inbound exchange's expanded row also names the site.

### Terminated exchanges

An exchange that did not run to completion is recorded with a
**termination**, which says who ended it:

| Termination          | Meaning |
|----------------------|---------|
| **Completed**        | Nothing ended the exchange early: the proxy wrote the whole response to the client's connection without an error. Whether the client read it is not something the proxy can see |
| **Client aborted**   | The client closed, reset or stalled the connection |
| **Upstream aborted** | The upstream closed, reset, timed out, was unreachable or failed TLS |
| **Proxy refused**    | The proxy said no, properly: a complete 4xx/5xx it sent itself (bad framing, too large, policy, capacity, a [site with no upstream](reverse-proxy.md#a-site-with-no-upstream)) or a reset the protocol mandates. A rate limit doing its job lands here, not under errors |
| **Proxy error**      | The proxy gave up: an idle timeout, an internal error, or a [streamed](pipelines.md#streaming-the-body) pipeline step that failed after part of the body went out (`pipeline failed`) |

The record also keeps the **phase** it happened in (request body,
awaiting response head or response body) and the reason. The Status,
Time and Size columns mark such rows as described above; the expanded
row's **Transport** group shows a **Termination** chip (green completed,
amber client aborted, red upstream aborted or proxy error, gray proxy
refused) with "phase · reason" beside it, and **Response delivered /
advertised** compares the bytes the client got with what the response
head promised. When no status line was sent at all, **Response Summary**
reads "No response was sent to the client" with the termination. The
**Termination** filter selects one kind, or **Terminated (any)**.

### What happened to the upstream

Each exchange also records what happened to the upstream. A failed or
replaced upstream shows as a badge in the **Pipelines** column when a
pipeline ran; with no pipeline the cell stays blank (a mock's answer
shows in the **Test** column, a failed upstream in the status and
termination). An upstream that was not called has no badge: a pipeline
that answers on the request may have called other services with its
Request steps, and on a reverse site with no upstream there is nothing
to call. The expanded row says it in words where the cause is: what the
network or the proxy did (the upstream answered, failed, or the proxy
refused the request before contacting it) under **Upstream** in the
**Transport** group, and what a pipeline did under **Outcome** in the
**Pipelines** group, which names the pipeline and the step from its
executions ("Answered on the request by step answer-hello of Demo 01.",
"Step deny failed (blocked) and nothing answered, so the proxy answered
502.", "On error of Demo 05 answered the upstream failure (connection:
…) with step answer-down."). A mock's answer is the **Test Execution**
group's, whose type says **Mock**.

| Upstream        | Badge | Meaning |
|-----------------|-------|---------|
| **Called**      | none  | The upstream answered and its response went to the client |
| **Not called**  | none  | The exchange was answered without contacting the upstream: a pipeline's Respond or Fail on the request, a mock, or a refusal over capacity or policy |
| **Failed**      | **Upstream failed** | The upstream was unreachable, timed out, reset or closed; the termination says how. It stays **Failed** when a pipeline's On error answered in its place |
| **Replaced**    | **Replaced** | The upstream answered and a pipeline replaced its response |

Whether a pipeline's [On error](pipelines.md#on-error) ran is recorded
apart from that, because it also runs on a step's error: **On error**
when it answered the error, **On error ran** when it ran and did not
answer, so the error stood. A failed upstream that On error answered
with a 200 still shows **Upstream failed**. The **Upstream** and **On
error** filters select on each. An exchange the client or the proxy ended
otherwise (a client abort, a proxy error) has no upstream value, and
neither has one recorded before this was kept; both match only **All**.

## Filtering exchanges

The **Filters** panel above the list narrows what is shown. Filters
combine: an exchange must satisfy every field you fill in. A bar
separates alternatives in the text fields, so `shop|api` matches either.
Text fields apply 300 ms after you stop typing; checkboxes, selects and
**Clear Filters** apply at once. The label of a field with a value turns
amber.

| Field                | Matches                                                             |
|----------------------|---------------------------------------------------------------------|
| **Methods**          | Any of the ticked methods                                           |
| **URL**              | A substring of the URL's path, up to the first `?` (use **Query Params** for the query string) |
| **Body**             | Text in a request or response body stored inline                    |
| **Headers**          | Text in a header name or value                                      |
| **Query Params**     | Text in the query string                                            |
| **Status**           | Exact codes or a class, e.g. `200|404|5xx`; `5xx` has no upper bound, and any other word matches nothing |
| **Protocol (Server)**, **Client Protocol** | HTTP/1.x or HTTP/2 on either leg; **Unknown** on the server side means no upstream was involved, as for a mock-served exchange |
| **Direction**        | Forward or reverse traffic (reverse proxy installations only)       |
| **Termination**      | Completed, one of the four terminations, or **Terminated (any)**    |
| **Upstream**         | [What happened to the upstream](#what-happened-to-the-upstream): **Called**, **Not called**, **Failed** or **Replaced** |
| **On error**         | Whether a pipeline's On error ran: **Ran** (answered or not), **Answered**, or **Ran, did not answer** |
| **Min Time (ms)**, **Max Time (ms)** | Response time bounds                                |
| **Request Size**, **Response Size** | Body size expressions: `>100` (bytes), `>100KB`, `>=1MB`, `<500KB`, `>100&<1MB` |
| **Exchange ID**, **Connection ID** | One exchange by its full id, or every exchange on one connection, inbound or outbound |
| **Time Range**       | The last 5 minutes to 7 days (default the last hour), or a **Custom Range** with **From Date** and **To Date**, pre-filled with the last ten hours; both are required and From must precede To |

A field that does not parse shows its error and disables **Refresh**
("Fix validation errors first"). The badge on the collapsed panel shows
how many filters are active, and the collapsed header keeps the time
range, the row count and the **Clear**, **Pause** and **Refresh** icons.
Filters apply to the live stream too, so a filtered view keeps filling
with matching exchanges only. Live matching on **Body** uses the first
kilobyte of each body and skips pending rows; press **Refresh** for a
full search. A query that takes longer than five seconds is abandoned
with "Query timed out. Try a shorter time range or fewer filters."

When any filter is active the query is capped to the tenant's most recent
rows (**Max Scan Rows** in the tenant's
[**Monitor**](app:/tenants/{tenant}?tenants_tab=settings) settings, set
by a tenant admin, one million by default). If the cap cut the window
short, a notice under the panel says from when, and links to
[search](search.md) for the full history.

## Bodies

A body is recorded as the bytes pass through, without slowing the
forwarding. Up to the installation's inline threshold (64 KiB unless
`ALTERNERA_PROXY_BODY_INLINE_THRESHOLD_BYTES` says otherwise) it is
stored in the database with the exchange. Beyond that the default is to
keep the first 64 KiB and count the rest: the record is marked
**truncated** with the true total size, and the client still receives the
whole response.

### Storing and downloading large bodies

For domains listed under **Large Payload File Storage**
in the tenant's
[Configuration](app:/tenants/{tenant}?tenants_tab=settings) tab (tenant
admins) the body is spilled to a file instead, and the expanded row
offers **Download full content**. The row's **Actions** menu adds a host
or domain to that list with **Store large payloads `api.example.com`**
or **Store large payloads `*.example.com`**, named like the passthrough
items below. On the monitor the menu ends with **Extract cert from
host**, which opens the tenant's SSL Verification tab with the host and
port filled in
([adding a CA from a host](certificates.md#adding-a-ca-by-upload-or-from-a-host)).

A body larger than the tenant's **Max Body Size** (100 MiB by default)
keeps only its first **Max Body Size** bytes, in a file or within the
inline 64 KiB as above; the record is marked **truncated** with the true
total size, and the client still receives the whole body. A request that
creates or updates a mock (the `ALTERNERA-PROXY-TEST-*` headers, see
[mocks](mocks.md)) keeps its whole response body whatever the limit,
because the mock is built from it. A
compressed body is decompressed before storage so that it can be searched,
and the size column marks it as stored decompressed.

Expanded bodies get **Prettify** and **Raw** for JSON, XML and HTML,
**Expand nested** (then **Raw nested**) for JSON that embeds JSON, and a
copy button; header and query-parameter lists have **Copy all**. An XML
body with a `DOCTYPE` declaration is shown as it was recorded, not
prettified. A binary body shows a hex preview of its first kilobyte and a
download link.

```json
{
  "url": "http://www.example.com/get",
  "headers": {
    "Host": "www.example.com",
    "User-Agent": "curl/8.7.1"
  },
  "origin": "203.0.113.7"
}
```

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
  header, whatever its capitalisation; shown only when the request had
  one), the **Proxy User** the
  connection authenticated as, the **Auth Method** that admitted it and
  the **Auth IP** when an address-based method did.
- **Transport** — **Protocol Flow** ("Client → HTTP/2 → Upstream
  HTTP/1.1", with a **bridge** badge when the two sides differ,
  "WebSocket (upgraded)" for a 101, "— (no upstream)" when the proxy
  answered itself), **ALPN Protocol**, the **HTTP/2 Stream** id, the
  direction, a **Reverse Site ID** for inbound traffic, the
  [termination](#terminated-exchanges), and the inbound and outbound
  connection ids with **Show →** buttons that switch to the
  [Connections](app:/monitor?monitor_tab=connections) tab.
- **Test Execution** — when a test matched: its name, type, priority and
  result, the assertion results in a **Request assertions** and a
  **Response assertions** group (a spy has both, a mock only the first),
  each with its own "N passed, M failed" and the expected and actual
  values, the **Test ID** with **Edit**, and the **Execution ID** with
  **Show**.
- **Request Content** — **Headers**, **Trailing Headers**, **Query
  Parameters** and the request body.
- **Response Summary** — **Status**, **Responded At**, **Body Size**.
- **Timing** — **Response Time** (request arrival to the start of the
  response), **Time To First Byte** (arrival to the moment the proxy
  had the response head: the upstream's, a mock's or a step's answer;
  not when it sent anything), **Request Body Received** (arrival to the last
  request-body byte; absent for bodyless requests), **Test matching**
  (how long the proxy took to decide which mock or spy, if any, answers
  the request, every lookup added together; the tooltip says how it was
  answered: compiled, interpreted, or no host tests when no test names
  the host; absent when a pipeline answered first), **Metadata** and
  **Retries** (upstream attempts before this response; shown only when
  there were any). **Metadata** is what the proxy noted about the
  exchange as it handled it, shown only when there is something: which
  parts of it a pipeline step wrote a secret into (**Secrets written
  to**: URL, request headers or body, response headers or body,
  variables), how its bodies went through the pipelines (**Body**: held
  whole or streamed, per side, and spooled to disk when a held body was
  larger than the spool threshold), whether a mock or a spy was its
  test (**Test**) and where its pipelines' time went (**Pipeline time**).
  Exchanges recorded before this field existed show none.
- **Pipelines** — when pipelines applied: **Applied Pipelines**, the
  pipelines that matched, with the evaluation mode (**COMPILED** or
  **INTERPRETED**), the pipelines' time and the compiled pipelines
  version. The time comes in three parts: **matching** (finding the
  tenant's pipelines and matching them), **request** (the steps on the
  request head and body) and **response** (the steps on the response
  head and body, After and On error included). The time the proxy
  waits for a held body is in none of them. When steps waited on calls
  outside the proxy, **of which outbound** follows: the part of request
  and response spent waiting on a Request step's calls (every attempt
  and redirect, failed calls too) and on fetching an auth profile's
  token, the called services' time rather than the proxy's. A Call step
  to another pipeline is not outbound in itself; the Request steps of the
  pipeline it calls are. Last comes the
  steps' **reductions**, the work every pipeline's steps did as the
  Erlang VM counts it, which does not change with the machine's load
  (matching is not in it). Each step also records its
  own time and reductions in the execution. Exchanges recorded before the split show
  the request-head time alone: matching and the request-head steps.
  **Show** beside the time opens the flow of the innermost pipeline
  that ran, the last that still exists, on its **Executions** tab with
  this exchange's execution selected, whatever time range that tab was
  on. **All steps** beside it opens the
  [pipeline executions](#the-pipeline-executions), with each pipeline's
  steps and the reason for any skipped one; when no pipeline of the
  exchange exists any more, **Show** opens those and **All steps** is not
  offered. Each pipeline is listed by name,
  in the order it ran, with its id, **Show** (its flow on **Executions**
  with this exchange's execution selected) and **Edit** (the pipeline
  editor, which previews against this exchange: [**Linked exchange**](pipelines.md#previewing-against-the-recorded-exchange)).
  A pipeline deleted since keeps the name it last had, marked **deleted**,
  and its **Show** opens its
  [flow as it ran on this exchange](pipelines.md#a-pipeline-as-it-ran), at
  the revision the exchange recorded; one with no recorded revision has no
  **Show**.
  See [executions](pipelines.md#executions). **Outcome** says what a pipeline
  did to the upstream and whether its On error ran, naming the pipeline
  and the step ([what happened to the upstream](#what-happened-to-the-upstream)).
  Under the list, [**Changes**](#what-the-pipelines-changed) shows what
  they did to it.
  On an exchange without a response the group sits at the foot of the
  **Response** column.
- **Response Content** — **Headers**, **Trailing Headers** and the
  response body.

When a pipeline's [body transformation](pipelines.md#body-transformations)
rewrote a body, that body gets an **After pipelines** / **Before
pipelines** switch: **After pipelines** (shown first) is the body the
pipelines turned it into, masked the same way as the recorded body but
without a peek button or **Raw**; **Before pipelines** is the body as the
client or the upstream sent it — for an exchange a mock answered, the
mock's own body. A body after the pipelines is stored by the same rule as
the recorded body (see [Bodies](#bodies)): beyond the inline threshold it
is kept whole only for a domain under **Large Payload File Storage**; for
any other host the switch shows its first 64 KiB, under the same
truncation warning the recorded body gets, with its full size. Only its
first 64 KiB is kept for any host, too, when it is larger than the
recording size limit or larger than 32 MiB on a tenant that redacts
bodies (see the redaction limit below), and the warning says which. A
body after the pipelines that could not be stored says why it cannot be
read.

The request method and headers are the ones forwarded, after the
pipelines; the URL and the `Host` header are the ones the client sent,
because mocks and searches match on the address the client asked for.
When a pipeline's request steps sent the request elsewhere (another host,
port, scheme, path or query, or another `Host`), the exchange also
records where it went: **Forwarded To** (`forwarded_url`) and, when the
`Host` sent differs from the client's, **Forwarded Host**
(`forwarded_host`). Both are empty on an exchange no pipeline moved, on a
reverse-proxied one whose site sends it to its upstream as configured, and
on a mocked one, which is never forwarded. When a pipeline changed the
head, the exchange also keeps the
request as the client sent it (`original_request`), with its headers
redacted and masked like the recorded ones; the
[pipeline preview](pipelines.md#previewing-against-the-recorded-exchange)
starts from it. The response headers are the ones returned to the
client, including the `Content-Length` or `Transfer-Encoding` and the
`Connection` the proxy wrote when it built the head itself (a mock, a
pipeline's answer, a body a pipeline rewrote or held for a spy, a failure
of its own); on HTTP/2 a mock or an answer carries a length too, an
upstream's response only when the upstream sent one, and no response
carries a `Connection`. When a pipeline changed them, the exchange also keeps the headers
as the upstream (or the mock that answered) sent them
(`original_response`), redacted and masked the same way, and the preview
starts its response from those. **Create Mock** builds the mock from
those headers and the body before the pipelines, because a mock's answer
goes through the response steps again when it is served.

The **Actions** menu sits in the header of the **Response** column, so
a row has to be expanded before it is reachable. It offers **Replay**
(see [replaying an exchange](replay.md)) for HTTP exchanges, and, once
the exchange has a status code, **Create Mock** and **Create Spy**, both
pre-filled from the exchange. The two are offered to a Test Admin or an
Administrator only
([who may create a test](tests.md#who-may-create-a-test)). **Create
Pipeline** opens the pipeline editor on a pipeline that matches requests
like this one ([starting from a recorded
exchange](pipelines.md#starting-from-a-recorded-exchange)); it is
offered to an Administrator only.

### The pipeline executions

**All steps** in an expanded exchange's **Pipelines** group opens
**Pipeline Executions**: every pipeline
that ran on the exchange, drawn the way they ran. What they share is said
once at the top: the method, when it ran, the engine time against the
evaluation time, the **Reductions** of every pipeline's steps together,
the **Evaluation Mode** badge, the exchange and request
IDs with copy buttons, and how the steps ended (the step and pipeline
that answered, an error, the On error that handled it).

Below, each pipeline is a card with its name, priority, step count, its
own steps' reductions and an **Edit** link to the editor. A pipeline that a Continue passed on to sits
inside the card of the one before it, between that pipeline's **Before**
and **Implementation** steps and its **After** steps, since the After
steps ran on the response on its way back out. Each section is folded
under its name and its steps' ids; the innermost card, the card of the
pipeline that answered and any section with a failed step are unfolded.
The chevron beside a card's name collapses the card to its header: its
own steps and details hide, while the pipelines inside it stay, so the
outer pipelines can be folded away around the one you are reading.
The answering card is marked **answered**, and **Details** on a card
holds the pipeline's description, the execution ID and the pipeline ID.
**View pipeline** at the bottom of the window opens the innermost
pipeline's [flow](pipelines.md#the-flow-view), the one that most often
made the response, previewing against this exchange; each card's
**Pipeline** link does the same for its pipeline. Beside the cards,
below them on narrower screens, is
[what the pipelines changed](#what-the-pipelines-changed).

The open window is kept in the address as a `pipeline_executions`
parameter naming the exchange, on the monitor and in
[Search](search.md) alike: reloading the page opens it again and
**Back** closes it. An exchange that is gone, belongs to another tenant
or had no pipeline run on it opens the page without the window.

### What the pipelines changed

**Changes on this exchange** shows what the pipelines did to an exchange,
in the **Pipelines** group of its expanded row (labelled **Changes**,
under **Applied Pipelines**), and beside the pipelines' cards in the
[pipeline executions](#the-pipeline-executions) **All steps** opens:

- the request method, URL and headers before and after, from
  `original_request`. The exchange's own URL and `Host` header are the
  ones the client sent, so the URL and `Host` after the pipelines are the
  ones it records it was forwarded to (**Forwarded To**, **Forwarded
  Host**). An exchange recorded before those were kept takes the URL the
  pipeline executions recorded, and as `Host` that URL's host when a
  pipeline moved the request elsewhere. Without executions the address
  comes from the upstream connection the request was sent on, and the
  panel says that a changed path or query is not recorded; when neither
  is available it says the forwarded URL is not recorded;
- the response headers before and after, from `original_response`. On an
  exchange recorded before those were kept, the headers the steps set or
  removed are listed with the values as returned. `Connection`,
  `Keep-Alive`, `Content-Length` and `Transfer-Encoding` are not listed:
  the proxy writes them for the connection and the body, never a step;
- the request and response bodies as a line diff when a pipeline rewrote
  them, with the full bodies behind **Show full bodies**. A JSON body is
  pretty-printed on both sides and its lines are paired without their
  indentation, so a step that wraps the body in a new array or object
  shows only the lines it added, and an element added to or removed from
  an array is shown as one block. **Show raw diff** compares the bodies
  as they were sent instead (key order, spacing and escapes included),
  for a JSON or XML body whose raw diff reads differently. When the body
  before the rewrite was stored only in part, the reason is shown instead
  of a diff. When the body after it was kept only in part (its host is not
  under **Large Payload File Storage**, or it is over one of the limits
  above), the panel diffs the starts that
  were kept, at most the first 64 KB of each body, and says so under the
  diff: a rewrite that changed the body's length moves where the cut
  falls, so the end of that diff marks the cuts, not a change. When the
  body after it was not kept at all, the panel says so;
- who made the response, when no upstream sent it as it came back: a
  line at the top of **Response** says it was answered from the
  [response cache](caching-and-store.md#the-response-cache), by a
  pipeline's step (a Respond, or an On error that answered) without
  calling the upstream or in place of its response, or by the proxy with
  the [pipeline error answer](pipelines.md#the-error-answer) because a
  step failed and nothing answered it. Such a response is a change even
  when no header or body row shows: the client did not get the
  upstream's response.

With several pipelines on one exchange this is their net effect.

The panel is read from what the exchange itself records, so it shows
even when the pipelines do not record executions, and on a row expanded
the moment the exchange completes. The executions, when they are
recorded, add why a body was not rewritten (a step that was skipped or
failed); on an exchange recorded before `original_request` was kept they
also give the URL before and after, and name the step that answered or
failed. An exchange whose pipelines changed nothing it records shows
**No changes**.

Every value here is redacted and masked, for an Administrator too, and
there is no **Show value** button: use the one in the exchange's own
headers and bodies. A masked header, query parameter or body field that a
pipeline changed still shows as changed: the mask token is struck through
and shown again as the new value, and a body whose change lies only in
masked text says so instead of showing a diff.

### Calls a pipeline made

A pipeline's Request step sends its call through the proxy's forward
side, so the call is recorded as an exchange of its own, linked to the
exchange whose pipeline made it. An expanded exchange links the two:

- on a call, the **Called by pipeline** group on the right shows the
  method and path of the exchange that made it (`GET
  /translate-sapi/v1/translate/supported-languages`) and the first eight
  characters of its id; when that exchange is no longer recorded, the
  link says **Called by** and the id alone. It opens that exchange on its
  own, expanded, through the **Exchange ID** filter; the other filters
  are cleared.
- on an exchange whose pipeline made calls, **N calls** on the **Calls**
  line of the **Pipelines** group, under **Outcome**, counted when the
  row is expanded. It opens a new browser tab with the
  [HTTP](app:/monitor?monitor_tab=http) tab listing those calls under a
  **Calls of** chip above the table, with no other filter, in the
  exchange's tenant, on a **Custom** range from the minute before the
  exchange to a day after it, so an old exchange's calls are there too.
  The chip's **×** removes the filter (**Clear Filters** does too); the
  tab you came from stays as it was.

The chip's filter is the `parent_exchange_id` parameter of the monitor's
address, so `/monitor?monitor_tab=http&parent_exchange_id=` followed by
an exchange's full id opens its calls directly. It applies to the live
stream like the other filters. In [search](search.md) the same link is
the **Called By (Exchange ID)** field, which takes a full id.

### Traces

Every exchange belongs to a **trace**: the client's exchange and every
call its pipelines made, at any depth, share one trace id. A call whose
own forward-side pipeline makes another call is in the same trace as the
exchange that started it, so the trace is the whole chain, where
**Called by** is one step of it. A replay that fetched a token first, and
the token request, share a trace too.

The trace id is in the W3C Trace Context format: 32 hexadecimal digits.
An exchange that starts a trace uses its own id, so the trace id of a
client exchange no pipeline call is part of is that exchange's id
without its dashes. When the client sends a valid `traceparent` header,
the exchange joins the client's trace instead, so the proxy's recordings
line up with the client's own tracing. The header is only read: the
request reaches its upstream as the client sent it. An invalid
`traceparent`, or two of them, is ignored.

The **Transport** group of an expanded exchange shows its trace, after
the pipeline-call links: **Trace** and the id, with a copy button, and how
many exchanges the trace has. An exchange alone in a trace of its own id
shows none, since that id is its own exchange id; one that joined a
client's trace shows it even alone. When the trace has more than one,
**Show trace** opens the trace over the table, which stays as it was
behind it: its filters, its rows and the expanded exchange. The window lists the trace's
exchanges as a tree, each call under the exchange that made it, with its
method, URL, status and response time, and a bar showing when it ran
within the trace and for how long. **(this exchange)** marks the one it was
opened from. A click on an exchange shows its details in the window, with
**Request Summary** open and the other sections closed until you open them;
several can be open at once. **Open** closes the window and opens that
exchange in the table instead. The trace is looked up within 60 minutes
either side of the exchange it was opened from, so a client that reuses one
`traceparent` for hours shows the exchanges of those two hours. A call whose caller is no longer kept, because retention
removed the older exchange, is shown under **… older exchange no longer
retained**. The window lists at most 200; past that it says so, and
**Show all N in the table** lists the whole trace in the
[**HTTP**](app:/monitor?monitor_tab=http) table under a **Trace** chip,
with the other filters cleared; the chip's **×** removes it.

The chip's filter is the `trace_id` parameter of the monitor's address,
which takes the 32 digits, the id with dashes, or a whole `traceparent`
value. In [search](search.md) the same filter is the **Trace ID** field.

The open trace window is kept in the address too, as a `trace` parameter
naming the exchange it was opened from. Reloading the page opens the
window again on the same trace, **Back** closes it, and the address opens
it for anyone else who can read that tenant's traffic. An address whose
exchange is gone, belongs to another tenant or is alone in its trace opens
the monitor without the window.

A pipeline's calls can carry the trace to the services they call, as a
`traceparent` header, so those services' logs can be matched to the
proxy's recordings: see **Send a traceparent on pipeline calls** in
[tenant settings](tenant-settings.md#recording) and the Request step's
**Send traceparent** ([pipelines](pipelines.md)). The header names the
call's own exchange as its parent, so a service's log of it leads back
to the call's row. It is off by default. A reverse site can give the
requests it forwards one too: see **Send traceparent** in
[reverse proxy](reverse-proxy.md#trace-and-timing-headers). On the
forward proxy, the client's request is never given one.

### Passing a host or domain through

The **Actions** menu names the host it acts on. For an exchange to
`api.example.com` it offers **Passthrough `api.example.com`** and
**Passthrough `*.example.com`** (with "and example.com itself" under
it), each after a confirmation. In **Record All** mode the first adds
the exact host to the tenant's **Passthrough Hosts**, which matches that
host only. The second takes the registrable domain (`example.com` for
`api.example.com`) and adds two entries, `example.com` and
`*.example.com`: the domain and every host below it. An IP address has
no domain, so for one only the first entry is shown. In **Record
Selected** mode the same two entries remove from the **Recorded Hosts**
instead: the first every entry that matches the host (a `*.` entry above
it included), the second the domain, its `*.` entry and every entry for
a host below it. **Store large payloads `*.example.com`** writes the same two
entries to the file-storage domains. The host list syntax is on
[tenant settings](tenant-settings.md#recording). A
passed-through HTTPS host is tunnelled without interception; a
plain-HTTP request to one is still forwarded but no exchange is written.
Both count on the [Passthrough tab](monitor-tabs.md#passthrough), whose
own **Actions** menu
[starts recording the host again](monitor-tabs.md#recording-a-passthrough-host-again).
These entries, like **Store large payloads**, change the tenant's
settings, so they work for tenant admins only: every member sees them,
and anyone else gets "Failed to update the passthrough hosts" (or
"Failed to update recorded list", "… file storage domains").

## Retention

Recorded data lives in partitions by tenant and time period (weekly by
default; daily and monthly periods are gated by `advanced_retention`).
Retention is set per tenant under the tenant's
[**Storage**](app:/tenants/{tenant}?tenants_tab=storage) tab (tenant
admins), in periods: one value for every table, or with
`advanced_retention` separately for HTTP exchanges, WebSocket sessions
and messages, pipeline executions, test executions, passthrough statistics,
certificate errors, performance metrics and inbound and outbound
connections. The default is 4 weeks, `0` keeps data forever, and the
installation bounds the range. A cleanup job runs every three hours and
drops whole partitions past their retention, together with any body
files they referenced. See
[storage and retention](storage-and-retention.md).

## Masking

Header values, query parameters and body fragments that match the
tenant's masking lists (**Data Masking Settings** in the
[Configuration](app:/tenants/{tenant}?tenants_tab=settings) tab, for
tenant admins: masked headers, masked query parameters and body
patterns) are replaced by the mask token when displayed, in red
monospace so a masked value is recognisable as one. Masking changes only
what is shown: the exchange is stored in full. **Allow filtering on masked
data** ([tenant settings](tenant-settings.md#masking))
decides whether a search may still match the hidden values; off, the
default, every search treats them as absent, at some cost in search
time. Use masking to keep tokens and personal
data out of screenshots and off shared screens, and away from the
members and API keys that have no need of them.

WebSocket message payloads are masked the same way, when they are shown
on the [**WebSocket Messages**](app:/monitor?monitor_tab=websocket_messages)
tab; the stored payload is the full one.

### Who sees the recorded values

Masking applies wherever recorded data leaves the server: the monitor
and search, a body download, the JSON:API and the MCP tools, and a
test's stored headers and bodies read over the API. It is lifted for
whoever acts as an Administrator of the tenant
([roles](members-and-proxy-users.md#roles)), since an Administrator
configures the lists and could empty them, and for the members and API
keys an Administrator has given
[**May see masked values**](members-and-proxy-users.md#may-see-masked-values).
Below, "an Administrator" includes them:

- **In the web application** an Administrator still sees masked values
  first, and looks at one value at a time. Next to each masked header,
  query parameter and WebSocket session URL, and beside the controls
  of a body or WebSocket payload that has masked parts, is an eye
  button, **Show value**. It shows that value in place and turns into
  **Hide value**. A shown value is masked again when its row is
  collapsed, when the list is filtered, paged or refreshed and when the
  tenant is switched, so a screen is never left unmasked. Other members
  do not get the button, and the recorded value is not sent to their
  browser.
- **An Administrator's searches match the recorded values** whatever
  **Allow filtering on masked data** says: whoever may read a value has
  nothing to guess.
- **A body download** is the stored file for an Administrator. For
  anyone else the body is decompressed if it was stored compressed,
  masked by the body patterns and then sent; when it cannot be
  decompressed and the tenant has body patterns, the download is
  refused.
- **An API key** reads recorded values when both the key and its owner
  may: each by the **Administrator** role or by **May see masked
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

A binary body is never masked, for anyone: the patterns are written for
text.

## Redaction

Redaction removes data before the exchange is stored. A redacted value is
gone from the record and cannot be recovered; the upstream still receives
the original request. Enable it under **Data Redaction Settings** in the
tenant's [Configuration](app:/tenants/{tenant}?tenants_tab=settings) tab
(tenant admins), with its own header, query-parameter and body-pattern
lists, separate from masking. A redacted query parameter is redacted in
every URL the exchange keeps: the one the client asked for, the one a
pipeline sent the request to, and the request as it was before the
pipelines. A WebSocket session's handshake headers, query and URL are
redacted the same way.

A pipeline's [Configuration step](pipelines.md#the-configuration-plugin)
can add header names, query parameters and body patterns (for the
request or the response body) for the exchanges it matches, even while
the tenant's redaction is off, and can turn recording off for them
(**Record exchange**).

A secret a pipeline step sends (`{{secret.NAME}}`, see
[pipelines](pipelines.md#tenant-variables-and-secrets)) is recorded as
its reference wherever the step put it, whether redaction is on or off:
the proxy puts the value in only as it writes the request to the
upstream, after the recording has taken the request; the tenant's lists
still apply to everything else. The exchange's **Metadata** says which
parts a step wrote a secret into, and
[**Secret Written To**](search.md#advanced-search) finds them.

A body spilled to a file and larger than 32 MiB is redacted a chunk at a
time, so it is never held in memory as a whole, and the file keeps the
redacted bytes. Three things follow on a tenant with body redaction
patterns. Such a body that is compressed is not kept: it cannot be
redacted without inflating it, and the exchange says its body could not
be captured. A smaller compressed body that cannot be inflated is not kept
either: one cut at a size limit, one that decodes past 32 MiB, or a corrupt
one. On such a tenant a compressed body is inflated for redaction even when
response decompression is off. The same goes for one the redaction could not finish, such as
one with a single matched value of more than 8 MiB. And a match of about
1 MiB or more that needs a closing character, such as a very long quoted
JSON value, can be missed. A body after the
pipelines that large is not kept at all. A secret that must never reach
disk should be kept out of recording by scope — ignore the host, or switch
the tenant to **Record Selected**. A text WebSocket message is redacted in full before
it is stored, whatever its size; a binary message is stored as sent.

Continue with [the other monitor tabs](monitor-tabs.md) or
[pipelines](pipelines.md).
