---
title: The other monitor tabs
section: Basics
order: 3
summary: WebSocket sessions and messages, connections, passthrough hosts, SSL errors and the metrics graphs.
verified: "0.1.0"
---

The **HTTP** tab is covered in [recording and the monitor](recording.md).
The other tabs of the **Live Monitor** page show the rest of what the
proxy records. They share the mechanics of the HTTP tab: rows stream in
live and can be paused, the **Filters** panel narrows the list, the
**Time Range** selector (last 5 minutes to 7 days, or a custom range)
bounds every query, and expanded rows, filters and the pause state live in
the page URL so a link reproduces the view.

## WebSocket sessions

A session row is written when a client's upgrade to WebSocket completes
and updated while the connection lives. The **WebSocket Statistics**
panel counts **Active Sessions**, **Total Sessions**, **Messages Sent**
and **Messages Received** for the window.

| Column           | Shows                                                        |
|------------------|--------------------------------------------------------------|
| **Connected At** | When the upgrade completed                                   |
| **URL**          | The `ws://` or `wss://` URL the client opened                |
| **Status**       | `connected`, `connecting` or `closed`, with a live dot while open |
| **Upstream Host**| The server the proxy relays to                               |
| **Duration**     | Open time, still counting for an active session              |
| **Messages**     | Messages relayed in each direction                           |
| **Bytes**        | Bytes relayed in each direction                              |

Filters: **URL**, **Upstream Host**, **Inbound Conn ID** (every session
on one inbound connection) and **Status** (**Active** or
**Disconnected**).

An expanded session shows **Session Details** (session id, client,
protocol, upstream, connect and disconnect times, **Close Code** and
**Close Reason**, and the **Instance** that carried it), **Traffic**
(messages and bytes per direction) and **Headers & Metadata** (the
upgrade request's query parameters and headers).

Two fields appear only when recording fell behind the traffic.
**Messages Not Recorded** counts messages the relay carried while the
tenant's recording rate limit had flipped it into passthrough; they still
count towards the session's bytes but not towards its message counts.
**Recording Stopped** names the reason recording ended for the session,
for example a `permessage-deflate` stream that could not be inflated or
one that exceeded the decompression ceiling. The relay is unaffected in
both cases: only the recording stops.

## WebSocket messages

Every completed text or binary message is recorded with its direction,
size and a captured prefix of its payload. Control frames are consumed
by the relay and are not recorded as messages.

| Column              | Shows                                                       |
|---------------------|-------------------------------------------------------------|
| **Timestamp**       | When the message completed                                  |
| **URL**             | The session's URL                                           |
| **Direction**       | **Client → Server** or **Server → Client**                  |
| **Size**            | The message's true size, even when the payload was truncated|
| **Session**         | A link to the session                                       |
| **Seq**             | The message's sequence number within the session            |
| **Payload Preview** | The first bytes of the payload                              |

Filters: **URL**, **Payload** (text in the payload), **Min Size** and
**Max Size**, **Session ID**, **Direction** and **Type** (**Text**,
**Binary**, **Close**, **Ping**, **Pong**). The list shows 20 messages
per page, newest first, with **Previous** and **Next** below it; the page
size is fixed.

An expanded message shows **Message Details** (ids, timestamp, sequence,
direction, **Message Type**, **Opcode**, **Flags**, and the session's URL,
query parameters and headers) and the **Payload** with its size. Payloads
are stored inline up to the tenant's inline threshold (64 KiB by default)
and the remainder is counted, so a large message shows a truncated prefix
with its total size.

Masking is applied to WebSocket payloads before they are written, so what
you see is what was stored; the tenant's redaction patterns do not apply
to WebSocket traffic. See [masking](recording.md#masking).

## Connections

The tab has two sub-tabs. **Inbound** lists connections from clients to
the proxy; **Outbound** lists connections from the proxy to upstreams.
The **Connection Statistics** panel shows **Active** connections,
**Requests**, **Data Transferred** and **Avg Handshake** (TLS
negotiation time) for the sub-tab.

Inbound columns: **Connected**, **Type** (HTTP, HTTPS, HTTP/2, WebSocket
or Passthrough), **Client IP**, **Target Host**, **TLS** (the version
negotiated with the client), **To proxy** (**plain**,
**TLS** or **mTLS** — how the client reached the proxy port itself, see
[TLS to the proxy](connecting-clients.md#tls-to-the-proxy)),
**Handshake**, **Duration**, **Status** and **Close Reason**.

Outbound columns: **Connected**, **Pool** (HTTP/1 or HTTP/2), **Host**,
**Type**, **TLS**, **Handshake**, **Duration**, **Status** and **Close
Reason**.

Filters: **Target Host** / **Host**, **Connection ID**, **Close Reason**,
**Status** (**Active** / **Closed**) and, on the inbound side, **Type**
and **Proxy User**; on the outbound side, **Pool Type**.

An expanded row shows **Connection Details** (addresses, close reason,
**Closed By**, the HTTP/2 **GOAWAY Code**, the **Instance**), **Client
Identity** (inbound: **Auth Method**, **Proxy User**, **To Proxy** and
the **Client Cert Fingerprint** when a client certificate was presented),
**Traffic** (requests, bytes, HTTP/2 stream limits, **Streams Refused**;
outbound: **Connection Reuses**) and **TLS Details** (**TLS Version**,
**Cipher Suite**, **ALPN Protocol**, **SNI Hostname**, **Handshake
Duration**, **Session Resumption** and the certificates on each side).

From an exchange's expanded row, the links under **Transport** open the
inbound and outbound connection it travelled on.

## Passthrough

A passthrough host is one the proxy tunnels without interception, so no
exchange is recorded for it: hosts on the tenant's ignored list, every
host not on the recorded list in **Record Selected** mode, plain-HTTP
hosts that are proxied but not recorded, HTTPS connections that fell
back to a tunnel because interception failed, and HTTP requests served
while the tenant's recording rate limit was at its ceiling (forwarded in
full, only the exchange row is skipped). The proxy keeps aggregate
statistics instead of exchanges.

The **Passthrough Traffic Statistics** panel splits the window into
**HTTPS Passthrough** (connections and bytes), **HTTP Passthrough**
(requests, average response time, requests per second and a status-code
breakdown), **HTTPS Fallback** (count, rate and **Failure Reasons** such
as a failed certificate generation or handshake) and **Rate Limited**
(HTTP requests the proxy served but did not record because a rate limit
was at its ceiling, with their share of all HTTP passthrough). A manual
recording pause is not a rate limit and is not counted here, and neither
are WebSocket messages: those show as **Messages Not Recorded** on their
session.

The table below lists hosts with **Last Accessed**, **Host**, **Type**,
**Connections**, **Requests** and **Traffic**. Filters: **Host**, **Type**
(**HTTPS**, **HTTP**, **Fallback**) and **Reason** (**Rate Limited**,
**Normal**). Each row's menu starts recording the host again: it adds the
exact host or its whole domain to the recorded list, or removes it from
the ignored list, depending on the tenant's recording mode.

## SSL errors

A row is recorded for every TLS handshake that fails on either leg, so a
client that rejects the tenant's CA and an upstream whose certificate the
proxy will not accept both show up here.

| Column            | Shows                                                          |
|-------------------|----------------------------------------------------------------|
| **Timestamp**     | When the handshake failed                                      |
| **Direction**     | **Upstream** (proxy to server) or **Client** (client to proxy) |
| **Host**, **Port**| The peer                                                       |
| **Error Type**    | The class of failure                                           |
| **Error Message** | The TLS alert or verification error                            |

Filters: **Host**, **Error Message**, **Inbound Conn ID** and
**Direction**.

An expanded row shows **Error Details** (the **Full Error Message**, the
**HTTP Exchange ID** when the failure belongs to a recorded exchange, and
the **Instance**) and **Certificate Information** with the **Server
Certificate** the peer presented, when one was received.

Upstream verification failures are usually fixed under the tenant's
**SSL Verification** tab — by trusting a private CA or, for a known host,
skipping verification — see [SSL verification](certificates.md#ssl-verification).
Client-side failures almost always mean the client does not trust the
tenant CA; see [trusting the tenant CA](connecting-clients.md#trusting-the-tenant-ca).

## Metrics [pro]

The **Metrics** tab exists only when the installation is licensed for the
`metrics` feature (see [licensing](reference-licensing.md)). There is no
per-tenant toggle: unlicensed, the collector is not started, no
snapshots are written and the tab is not shown.

Hot paths emit telemetry events; a collector aggregates them in memory
and writes a snapshot every 60 seconds. Nothing on a request path waits
for the collector. The tab reads those snapshots for the selected time
range and labels every section with its source: **aggregated** sections
cover every instance sharing the database, while sections badged with a
node name are that node's live process state and do not follow the time
range or the node filter.

The cards, top to bottom:

- **Traffic** — **Total Requests**, **Requests/sec**, **Peak
  Requests/sec** and the **HTTP/1.1 / HTTP/2** split, plus response
  outcomes by class.
- **Speed** — latency cards (avg, p50, p95, p99, max) for **Total
  Request Time**, **HTTP/1.1 Pool Checkout**, **HTTP/2 Connection
  Acquire**, the **Client TLS Handshake**, **Upstream TLS Handshake** and
  **Reverse Proxy Handshake**, and the **Authentication**, **Routing
  Rules** and **Test Matching** stages.
- **Front Doors** — handshakes and refusals at the secure ingress, the
  reverse-proxy listener and connection admission.
- **Outbound Connections** — HTTP/2 connections opened, closed and
  failed, streams opened and refused, bridge decisions and pool
  checkouts on a full pool.
- **Adaptive Systems**, **Instance Health**, **Pool Statistics**,
  **Current Pool Configuration** and **Pools by Host** — live readings
  from the node that served the page.
- **WebSocket** — sessions opened and closed, upgrade failures and
  latency, messages and bytes per direction.
- **Recording Pipeline** — per-buffer queue depth (min, avg, max) and
  error counts. There is no drop counter, because recording applies
  backpressure and never drops rows.

The timeline chart plots one series at a time, chosen from the picker:
**Req/sec**, **Response Time**, **Errors**, **WebSocket**, **TLS
Handshake**, **Recording Queue**, **Queues**, **Pools**, **Stream
Budget**, **Memory / Window**, **CPU**, **Runtime Memory** and **Ports /
Processes**. The current minute is appended as a provisional bucket and
refreshed every five seconds unless the window is paused or a custom
range is set. When more than one node wrote rows in the window, a node
picker beside the time range narrows the timeline and the aggregated
tiles to that node.

Per-tenant snapshots follow the tenant's performance-metrics retention
setting; installation-wide snapshots follow the installation default.
See `docs/METRICS.md` in the source tree for the full description of
what each series measures.

## Screenshots

![Monitor websocket](images/monitor-websocket-light.png#gh-light-mode-only)
![Monitor websocket](images/monitor-websocket-dark.png#gh-dark-mode-only)

![Monitor websocket messages](images/monitor-websocket-messages-light.png#gh-light-mode-only)
![Monitor websocket messages](images/monitor-websocket-messages-dark.png#gh-dark-mode-only)

![Monitor connections](images/monitor-connections-light.png#gh-light-mode-only)
![Monitor connections](images/monitor-connections-dark.png#gh-dark-mode-only)

![Monitor passthrough](images/monitor-passthrough-light.png#gh-light-mode-only)
![Monitor passthrough](images/monitor-passthrough-dark.png#gh-dark-mode-only)

![Monitor ssl errors](images/monitor-ssl-errors-light.png#gh-light-mode-only)
![Monitor ssl errors](images/monitor-ssl-errors-dark.png#gh-dark-mode-only)

![Monitor metrics](images/monitor-metrics-light.png#gh-light-mode-only)
![Monitor metrics](images/monitor-metrics-dark.png#gh-dark-mode-only)
