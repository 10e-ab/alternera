---
title: Recording and the monitor
section: Basics
order: 2
summary: What an exchange contains, how to read the HTTP tab, and how long recorded data is kept.
verified: "0.1.0"
---

Every request that passes through the proxy is recorded as an
**exchange**: the request head and body, the response head and body,
timing, and the connection it travelled on. The monitor shows them as
they arrive.

## The monitor

The **Live Monitor** page has one tab per kind of traffic:

- **HTTP** — exchanges, newest first. Click a row to expand it.
- **WebSocket Sessions** and **WebSocket Messages** — upgraded
  connections and the messages inside them.
- **Connections** — inbound and outbound connections with TLS details.
- **Passthrough** — hosts that are tunnelled without interception.
- **SSL Errors** — handshakes that failed and why.
- **Metrics** — throughput and latency graphs; shown only when the
  installation is licensed for metrics.

The tabs other than HTTP are described in
[the other monitor tabs](monitor-tabs.md). All of them share the time
range and the pause state, which live in the page URL: a reload, a shared
link or the back button restores the same view.

Rows stream in live through a buffer that batches them, so under heavy
load they arrive a few hundred milliseconds apart rather than one at a
time and the page stays responsive. The **System Statistics** panel at
the top of the HTTP tab shows that buffer at work: **Rate** (messages per
second), **Queue** (rows waiting in the buffer and in the page's inbox),
**Skipped** (rows dropped from the display, never from the database) and
**Protection**, which turns amber when a recording rate limit has flipped
the tenant into passthrough and red when the circuit breaker is open.

## The HTTP tab

The list shows 20 exchanges per page, newest first. New rows are only
inserted on page 1; on a later page a banner counts them and offers
**Go to Page 1**.

| Column        | Shows                                                                 |
|---------------|-----------------------------------------------------------------------|
| **Timestamp** | When the request arrived, in your timezone                            |
| **URL**       | The URL without its query string (the query is in the expanded row)   |
| **Method**    | The HTTP method                                                       |
| **Status**    | The status code, or **Pending** while the response is still open      |
| **Dir**       | **OUT** for forward-proxy traffic, **IN** for reverse-proxy traffic; only present when the reverse proxy is enabled for the installation |
| **Protocol**  | Client protocol → upstream protocol, e.g. HTTP/2 → HTTP/1.1           |
| **Time**      | Response time; a live counter while the exchange is pending           |
| **Size**      | Request and response body sizes; a marker when a body was truncated or stored decompressed |
| **Rules**     | Whether routing rules acted on the exchange, with the evaluation mode and time |
| **Test**      | Whether a test matched, and whether its assertions passed             |

**Timestamp**, **URL**, **Method**, **Status** and **Time** sort the
list. Narrow columns are hidden on small screens.

### Live updates and pausing

**Pause** freezes the list at the moment you press it. Pausing is stored
in the URL as a timestamp, so every query the page runs while paused —
a tab switch, a reconnect, a page change — stays bounded to that instant
and nothing recorded later leaks in. **Resume** clears it; while paused,
the filter bar counts the updates waiting.

Two personal preferences on [your account page](your-account.md#personal-settings)
change this: **Auto-pause live updates when expanding rows** pauses when
you expand a row and resumes once the last expanded row is collapsed,
and **Pause live updates when window loses focus** (on by default)
pauses while the browser tab is hidden. **Refresh**
re-runs the current query.

### Direction

With the reverse proxy switched on for the installation, every exchange
carries a direction: outbound traffic that a client sent through the
forward proxy, or inbound traffic that arrived at one of the tenant's
[reverse-proxy sites](reverse-proxy.md). The **Dir** column and the
**Direction** filter (**Outbound (forward)** / **Inbound (reverse)**) tell
them apart; an inbound exchange's expanded row also names the site.

## Filtering exchanges

The **Filters** panel above the list narrows what is shown. Filters
combine: an exchange must satisfy every field you fill in. A bar
separates alternatives in the text fields, so `google|microsoft` matches
either.

| Field                | Matches                                                             |
|----------------------|---------------------------------------------------------------------|
| **Methods**          | Any of the ticked methods                                           |
| **URL**              | A substring of the full URL                                         |
| **Body**             | Text in the request or response body                                |
| **Headers**          | Text in a header name or value                                      |
| **Query Params**     | Text in the query string                                            |
| **Status**           | Exact codes or a class, e.g. `200|404|5xx`                          |
| **Protocol (Server)**, **Client Protocol** | HTTP/1.x, HTTP/2 or unknown on either leg     |
| **Direction**        | Forward or reverse traffic (reverse proxy installations only)       |
| **Min Time (ms)**, **Max Time (ms)** | Response time bounds                                |
| **Request Size**, **Response Size** | Body size expressions such as `>100&<1MB`            |
| **Exchange ID**, **Connection ID** | One exchange, or every exchange on one inbound connection |
| **Time Range**       | The last 5 minutes to 7 days (default the last hour), or a **Custom Range** with **From Date** and **To Date** |

The badge on the collapsed panel shows how many filters are active and
**Clear Filters** removes them all. Filters apply to the live stream too,
so a filtered view keeps filling with matching exchanges only. Live
matching on **Body** uses the first kilobyte of each body; press
**Refresh** for a full search.

When column filters are active the query is capped to the tenant's most
recent rows (**Max Scan Rows** in the tenant's **Monitor** settings, one
million by default). If the cap cut the window short, a notice under
the panel says from when, and links to [search](search.md) for the full
history.

## Bodies

A body is recorded as the bytes pass through, without slowing the
forwarding. Up to the inline threshold (64 KiB by default) it is stored
in the database with the exchange. Beyond that the default is to keep the
first 64 KiB and count the rest: the record is marked **truncated** with
the true total size, and the client still receives the whole response.
For domains listed under **Large Payload File Storage** in the tenant's
Configuration tab the body is spilled to a file instead, and the expanded
row offers **Download full content**. The row's **Actions** menu adds a
host or domain to that list with **Store Large Payloads (Host)** or
**(Domain)**.

A body larger than the tenant's **Max Body Size** (100 MiB by default) is not stored at all; the exchange is still recorded. A
compressed body is decompressed before storage so that it can be searched,
and the size column marks it as stored decompressed.

Expanded bodies get **Prettify** and **Show raw** for JSON, XML and HTML,
**Expand nested JSON strings** for JSON that embeds JSON, and a copy
button. A binary body shows a hex preview of its first 256 bytes.

```json
{
  "url": "http://httpbin.org/get",
  "headers": {
    "Host": "httpbin.org",
    "User-Agent": "curl/8.7.1"
  },
  "origin": "203.0.113.7"
}
```

## Exchange detail

Clicking a row expands it into a **Request** and a **Response** column.
Each group can be collapsed, and collapsed groups are remembered in the
URL.

- **Request Summary** — **Exchange ID** (with a copy button), **URL**,
  **Method**, **Requested At** and **Body Size**.
- **Client** — **Client IP**, **User Agent**, the **Proxy User** the
  connection authenticated as, the **Auth Method** that admitted it and
  the **Auth IP** when the method was `ip`.
- **Transport** — **ALPN Protocol**, the **HTTP/2 Stream** id, the
  direction, a **Reverse Site ID** for inbound traffic, and links to the
  inbound and outbound connection rows on the Connections tab.
- **Applied Routing Rules** — the rules that matched, with the
  evaluation mode (**COMPILED** or **INTERPRETED**), the total rule engine
  time and the compiled rules version. **Show** opens every rule
  execution for the exchange; **Edit** opens the rule. See
  [writing rules](writing-rules.md#executions).
- The test that matched, when one did, with a link to its execution.
- **Request Content** — **Headers**, **Trailing Headers**, **Query
  Parameters** and the request body.
- **Response Summary** — **Status**, **Responded At**, **Body Size**.
- **Timing** — **Response Time** (request arrival to the start of the
  response), **First Byte Sent** (arrival to the first byte of the
  response head), **Request Body Received** (arrival to the last
  request-body byte; absent for bodyless requests) and **Retries**
  (upstream attempts before this response).
- **Response Content** — **Headers**, **Trailing Headers** and the
  response body.

The **Actions** menu on the row offers **Replay** (see
[replaying an exchange](replay.md)), **Create Mock**, **Create Spy** and,
when probes are enabled, **Create Probe** — all pre-filled from the
exchange. **Ignore Host** and **Ignore Domain** add the host to the
tenant's ignored hosts, after which it is tunnelled without interception
or recording; in **Record Selected** mode the same entries read **Stop
Recording Host** and **Stop Recording Domain**.

## Retention

Recorded data lives in partitions by tenant and time period (weekly by
default; daily and monthly periods need the `advanced_retention` licence).
Retention is set per tenant under the tenant's **Storage** tab, in
periods, separately for HTTP exchanges, WebSocket sessions and messages,
rule executions, test executions, passthrough statistics, certificate
errors, performance metrics and inbound and outbound connections. The
default is 4 weeks, `0` keeps data forever, and the installation bounds
the range. A cleanup job runs every three hours and drops whole
partitions past their retention, together with any body files they
referenced. See [storage and retention](storage-and-retention.md).

## Masking

Header values, query parameters and body fragments that match the
tenant's masking lists (**Data Masking Settings** in the Configuration
tab: masked headers, masked query parameters and body patterns) are
hidden when displayed. Masking changes only what is shown: the exchange
is stored in full, and anyone with access to the data can still read the
original values. **Allow filtering on masked data** decides whether a
search may still match the hidden values. Use masking to keep tokens and
personal data out of screenshots and off shared screens.

WebSocket message payloads are the exception: they are masked before they
are written, so the stored payload is already the masked form.

## Redaction

Redaction removes data before the exchange is stored. A redacted value is
gone from the record and cannot be recovered; the upstream still receives
the original request. Enable it under **Data Redaction Settings** in the
tenant's Configuration tab, with its own header, query-parameter and
body-pattern lists, separate from masking.

Body redaction has one limit: a body spilled to a file and larger than
32 MiB is stored exactly as the upstream sent it, because it is never
held in memory as a whole. A secret that must never reach disk should be
kept out of recording by scope — ignore the host, or switch the tenant to
**Record Selected**. Redaction does not apply to WebSocket payloads.

Continue with [the other monitor tabs](monitor-tabs.md) or
[writing rules](writing-rules.md).

## Screenshots

![Monitor http](images/monitor-http-light.png#gh-light-mode-only)
![Monitor http](images/monitor-http-dark.png#gh-dark-mode-only)

![Monitor http filters](images/monitor-http-filters-light.png#gh-light-mode-only)
![Monitor http filters](images/monitor-http-filters-dark.png#gh-dark-mode-only)

![Monitor exchange detail](images/monitor-exchange-detail-light.png#gh-light-mode-only)
![Monitor exchange detail](images/monitor-exchange-detail-dark.png#gh-dark-mode-only)
