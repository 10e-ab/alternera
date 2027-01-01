---
title: The other monitor tabs
section: Basics
order: 4
summary: WebSocket sessions and messages, connections, passthrough hosts, SSL errors and the metrics graphs.
verified: "0.9.0"
---

The [**HTTP**](app:/monitor?monitor_tab=http) tab is covered in
[recording and the monitor](recording.md). This page describes the other
tabs of the [**Live**](app:/monitor) page: what each records,
its columns, filters and expanded rows, and what you can do from a row.

The tabs work like the HTTP tab ([live updates and
pausing](recording.md#live-updates-and-pausing),
[filtering exchanges](recording.md#filtering-exchanges)): rows stream in
live, 20 to a page, and new rows land on page 1 only, where a later page
shows a **Go to Page 1** banner; **Pause** stops every tab at once; the
**Time Range** selector bounds every query; text filters apply 300 ms
after you stop typing and accept `a|b` for either; a query over five
seconds is abandoned with a "query timed out" notice. Expanded rows,
filters, the page and the pause state live in the page URL, so a link
reproduces the view. Each tab's filters have URL keys of their own, so a
filter set on one tab never narrows another, and switching to a tab
reloads it from the URL, dropping a filter typed but not yet applied.

Some differences from the HTTP tab:

- On clustered instances the live rows come from every instance, but the
  Passthrough and Metrics tabs' live updates come from the instance your
  browser is on. Instances that are not clustered stream only their own
  rows; the others' appear on a reload.
- A filter, sort or time range change, **Clear**, and opening a tab from
  another one (a connection's traffic buttons, **View Messages**) start
  over on page 1. The Metrics tab's **Pools by Host** table keeps its
  page in the URL too.
- The [longest range](recording.md#how-long-a-range-live-shows), 30 days
  or, with hourly partitions, 24 hours, is the same on every tab.
- The tenant's **Max scan rows** cap applies to the WebSocket and SSL
  Errors tabs whenever a filter is active, not to Connections or
  Passthrough.
- Auto-pause on expanding a row applies to the WebSocket Messages tab,
  as to the HTTP tab, and to no other.

`G` followed by `1` to `9` switches tabs from the keyboard (see
[keyboard shortcuts](getting-started.md#keyboard-shortcuts)).

## WebSocket sessions

The [**WebSocket Sessions**](app:/monitor?monitor_tab=websocket) tab
writes a session row as **connecting** when a client starts an upgrade
to WebSocket, marks it **connected** when the upgrade completes, and
updates it while the connection lives. The **WebSocket Statistics**
panel counts **Active Sessions**, **Total Sessions**, **Messages Sent**
and **Messages Received** for the window, narrowed by the URL, Status
and Upstream Host filters. It is read from the database when the list
loads and again every 30 seconds, like the HTTP tab's panel (see
[how the cards refresh](recording.md#how-the-cards-refresh)).

| Column           | Shows                                                        |
|------------------|--------------------------------------------------------------|
| **Connected At** | When the upgrade started                                     |
| **URL**          | The `ws://` or `wss://` URL the client opened, without its query string |
| **Status**       | `connected` (green pulsing dot), `connecting` (yellow) or `closed` |
| **Upstream Host**| The server the proxy relays to                               |
| **Duration**     | Open time, computed when the row is drawn; it does not tick  |
| **Messages**     | Messages relayed in each direction                           |
| **Bytes**        | Bytes relayed in each direction                              |

Filters: **URL**, **Upstream Host**, **Inbound Conn ID** (every session
on one inbound connection, as a full id) and **Status** (**Active**,
which is connecting or connected, or **Disconnected**).

An expanded session shows **Session Details** (the session's **ID**,
which its messages carry, the recorder's session id and the URL, each
with a copy button, status, duration, client, protocol, upstream, connect and
disconnect times, **Close Code** and **Close Reason**, and the
**Instance** that carried it), **Traffic** (messages and bytes per
direction), **Headers & Metadata** (the upgrade request's query
parameters and headers, masked by the tenant's masking lists as an HTTP
exchange's are, and a collapsible metadata block) and a
**Connection** line whose **Show →** opens the inbound connection on the
[Connections](app:/monitor?monitor_tab=connections) tab. **View
Messages** switches to the
[WebSocket Messages](app:/monitor?monitor_tab=websocket_messages) tab
with the session id already in its filter.

The URL is shown without its query string. Its copy button and the row's
tooltip carry the whole URL, with the values of the query parameters the
tenant masks replaced by the mask.

Two fields appear only when recording fell behind the traffic.
**Messages Not Recorded** counts messages the relay carried while the
tenant's recording rate limit had flipped it into passthrough; they still
count towards the session's bytes but not towards its message counts.
**Recording Stopped** names the reason recording ended for the session,
followed by the direction: `malformed_frame` (a frame that breaks the
WebSocket framing rules), `invalid_control_frame` (a ping, pong or close
frame over 125 bytes or split in parts), `reserved_opcode` (a frame type
the protocol does not define), `orphan_continuation` (a continuation
frame with no message to continue), or for a `permessage-deflate` stream
`pmd_inflate_error` (it could not be inflated) or `pmd_inflate_ceiling`
(it exceeded the decompression ceiling). A message whose last part never
arrives is still listed, with what was captured of it, marked truncated.
By default the relay is unaffected in every case: only the recording stops, the session carries
on and what follows is not recorded, which is the gap this field names.
A tenant that turns on
[**Close a WebSocket session when its recording stops**](tenant-settings.md#recording)
has the session closed at that point instead; the client sees the
connection close, and the session's **Recording Stopped** still names
the reason.

Sessions older than the live window are found on the
[Search](app:/search?search_type=websocket_sessions) page's **WebSocket
Sessions** type, described in
[searching recorded traffic](search.md#websocket-sessions). It lists a
session by the time it opened, where this tab also keeps one that was
still open during the window.

## WebSocket messages

The [**WebSocket Messages**](app:/monitor?monitor_tab=websocket_messages)
tab records every completed text or binary message with its direction,
size and a captured prefix of its payload. Control frames are consumed
by the relay and are not recorded as messages.

| Column              | Shows                                                       |
|---------------------|-------------------------------------------------------------|
| **Timestamp**       | When the message completed                                  |
| **URL**             | The session's URL                                           |
| **Direction**       | **Client → Server** or **Server → Client**                  |
| **Size**            | The message's true size, even when the payload was truncated|
| **Session**         | The first characters of the session id; hover for the whole id |
| **Seq**             | The message's sequence number within the session            |
| **Payload Preview** | The first bytes of the payload, or **(empty)** / **[Binary data]** |

Filters: **URL**, **Payload** (text anywhere in the stored payload; live
rows are matched on their preview only), **Min Size** and **Max Size**
(one comparison each, such as `>100`, `>=1MB` or `<500KB`; a bare number
means at least that many bytes for Min and at most for Max), **Session
ID** (the full id), **Direction** and **Type** (**Text** or **Binary**).

An expanded message loads on demand and shows **Message Details** (ids,
timestamp, sequence, direction, **Message Type**, **Opcode**, **Flags** —
**Masked**, **Compressed**, **Fragmented** or **None** — and the
session's URL, query parameters, headers and metadata) and the
**Payload** with its size and the same **Prettify**, **Raw**, **Expand
nested**, copy and find (**Find in payload**) controls as an HTTP body. Payloads are stored the way
HTTP bodies are ([bodies](recording.md#bodies)): inline up to the
installation's inline threshold (64 KiB unless
`ALTERNERA_BODY_INLINE_THRESHOLD_BYTES` says otherwise); beyond it
in a file for a host under **Large payload file storage**, and otherwise
truncated to the first 64 KiB with the rest counted, so a large message
shows a prefix and its total size. A message over the tenant's
**Max WebSocket message size** keeps only its first 64 KiB, whatever the
host. With more than 20 rows expanded, the next live insert collapses
them.

The tenant's body masking patterns apply to a payload when it is shown,
and its redaction patterns when it is written, as for an HTTP body; the
session's headers and query parameters shown with a message are masked
too ([masking](recording.md#masking),
[who sees the recorded values](recording.md#who-sees-the-recorded-values)).

Messages older than the live window are found on the
[Search](app:/search?search_type=websocket_messages) page's **WebSocket
Messages** type, described in
[searching recorded traffic](search.md#websocket-messages).

## Connections

The [**Connections**](app:/monitor?monitor_tab=connections) tab has two
sub-tabs. **Inbound** lists connections from clients to the proxy;
**Outbound** lists connections from the proxy to upstreams.
The sub-tab buttons sit at the top of the filter card. Expanded rows are remembered
per sub-tab; the page is not, and switching sub-tab starts the other list
on page 1. A filter both sub-tabs offer carries over when you switch.
The **Connection Statistics** panel shows **Active** connections (green,
amber above 100, red above 1000), **Requests**, **Data Transferred** and
**Avg Handshake** (TLS negotiation time; a dash without TLS rows) and
**Post-quantum** (the share of TLS connections whose key exchange was
post-quantum, see [Key exchange](#key-exchange)) for the sub-tab,
narrowed by its filters. It is read from the database when
the list loads and again every 30 seconds (see
[how the cards refresh](recording.md#how-the-cards-refresh)). There is
no scan cap on this tab.

Inbound columns: **Connected**, **Type** (HTTP, HTTPS, HTTP/2, WebSocket
or Passthrough), **Client IP**, **Target Host**, **TLS** (the version
negotiated with the client; a dash for plain), **Key Exchange** (see
[Key exchange](#key-exchange)), **To proxy** (**plain**,
**TLS** or **mTLS** — how the client reached the proxy port itself, see
[TLS to the proxy](connecting-clients.md#tls-to-the-proxy)),
**Handshake**, **Duration** (ticking in yellow while the connection is
open), **Status** (a pulsing **Active** or **Closed**; a live close
updates the row even under a **Status: Active** filter) and **Close
Reason** in words.

Outbound columns: **Connected**, **Pool** (HTTP/1 or HTTP/2), **Host**,
**Type** (the scheme, `http` or `https`), **TLS**, **Key Exchange**,
**Handshake**, **Duration**, **Status** and **Close Reason**.

On a narrower window the columns that matter least step aside so the host
keeps room: **Key Exchange** shows from 1024 pixels wide, **TLS** and
**Duration** from 1280, **Handshake** and **To proxy** from 1536, and the
inbound **Close Reason** from 1800 (the outbound one from 1536). Expand a
row to see every one of them.

Filters: **Target Host** / **Host**, **Connection ID** (the numeric id
shown in an inbound row's details, which finds inbound rows only, or a
full UUID), **Close Reason** (matched against the raw reason), **Status**
(**Active** / **Closed**), **Key exchange** (**Post-quantum**,
**Classical**, which includes TLS 1.2, **TLS 1.2** alone, or **No TLS**)
and, on the inbound side,
**Type** (with **All
HTTP** for the three HTTP kinds together) and **Client**; on the
outbound side, **Pool Type**.

An expanded inbound row shows **Connection Details** (connection id,
local and client addresses, target, first request after connect, idle
time at close, close reason, **Closed By**, the HTTP/2 **GOAWAY Code**,
the **Instance**), **Client Identity** (**Auth Method**, **Client**,
**To Proxy** and the **Client Cert Fingerprint** when a client
certificate was presented; the group is omitted when nothing was
identified), **Traffic** (requests, bytes in each direction, the
client's **Client Max Streams** and **Client Window Size** for HTTP/2,
and **Streams Refused** with its reasons on a closed HTTP/2 connection)
and **TLS Details** (**TLS Version**, **Cipher Suite**, **Key
Exchange**, **Client Offered**, **ALPN Protocol**, **SNI Hostname**, **Handshake Duration**, **Session
Resumption** as **Resumed (abbreviated handshake)** or **Full
handshake**, the proxy's certificate subject, fingerprint and validity
and the client's certificate subject, issuer and fingerprint; a plain
connection reads **No TLS (plain HTTP connection)**). An outbound row
adds **Proxy Offered**, **TCP Connect**, **Connection Reuses**, the upstream's **Max
Concurrent Streams** and **Initial Window Size**, and the server
certificate's subject, issuer, fingerprint, validity, **Subject Alt
Names** and **Key**.

### Key exchange

The key exchange is how the two ends of a TLS connection agreed on the
keys that encrypt it. Traffic recorded today can be stored and decrypted
later by anyone who breaks that exchange, so a classical exchange is the
part of TLS a future quantum computer threatens first. A post-quantum
exchange mixes a classical group with ML-KEM, a method designed to
resist that.

The **Key Exchange** column says in a word how each TLS connection
stands: **Post-quantum** (sky) or **Classical** (orange; a
classical TLS 1.3 group, or any TLS 1.2 connection, since TLS 1.2 has no
post-quantum exchange). A connection recorded before the proxy kept the
group, or a connection without TLS, leaves it empty. Hover the pill for the group's
name, which the expanded row's **Key Exchange** field also shows, such as
`X25519MLKEM768` (X25519 together with ML-KEM-768).

**Client Offered** says whether the client offered a post-quantum group
at all (**Post-quantum**) or only classical ones (**Classical only**).
It is shown where the proxy reads the client's hello before answering:
reverse sites and passthrough tunnels. A client listed as **Classical
only** needs an update on its side before its connections can be
post-quantum.

The proxy offers the post-quantum group first on both legs, and an
upstream or client that supports it gets it. The outbound side shows
which of your upstreams do not.

An outbound row's **Proxy Offered** field lists the groups the proxy's
hello offered that upstream, best first, such as `X25519MLKEM768, x25519,
…`. When the policy requires post-quantum and is enforced, it lists
only the post-quantum groups, and under **Classical only** only the
classical ones; in report-only mode the list is not narrowed. It is read
from the connection itself, so it shows what the upstream was given to
choose from when the connection was made. A connection recorded before
the proxy kept the list leaves it out.

When the tenant's [key exchange policy](certificates.md#post-quantum-key-exchange)
requires post-quantum in report-only mode, a connection that was not
gets an amber **Would refuse** pill beside its key exchange, and its
expanded row a **Policy** field saying so. It says what the policy was
when the connection was made, not what it is now.

### Following a connection

Each row ends with buttons that open the related lists filtered to that
connection: **HTTP Traffic** on both sides, plus **WebSocket Sessions**
and **SSL Errors** on an inbound row. From an exchange's expanded row,
the **Show →** links under **Transport** come back the other way.

Connections older than the live window are found on the Search page's
[**Inbound Connections**](app:/search?search_type=inbound_connections)
and [**Outbound Connections**](app:/search?search_type=outbound_connections)
types, described in
[searching recorded traffic](search.md#inbound-connections). They list a
connection by the time it opened, where this tab also keeps one that was
still open during the window.

## Passthrough

The [**Passthrough**](app:/monitor?monitor_tab=passthrough) tab lists
the hosts the proxy tunnels without interception, so that no exchange is
recorded for them: the tenant's passthrough hosts, every host not on
the recorded list in **Record selected** mode, plain-HTTP hosts that are
proxied but not recorded, HTTPS connections that fell back to a tunnel
because interception failed, and HTTP requests served while the tenant's
recording rate limit was at its ceiling (forwarded in full, only the
exchange row is skipped). The proxy keeps aggregate statistics instead
of exchanges.

The **Passthrough Traffic Statistics** panel splits the window into four
cards, each with an empty message when it has nothing to show:
**HTTPS Passthrough** (badge **Ignored**; connections and bytes each
way), **HTTP Passthrough** (badge **Ignored**; requests, average
response time, requests per second and a status-code breakdown),
**HTTPS Fallback** (badge **MITM Failed**, amber from a 5 % fallback
rate and red from 10 %; count, rate and **Failure Reasons** — in
practice **No active ca** or **Certificate generation failed**) and
**Rate Limited** (badge **Not Recorded**, amber above 10 requests and
red above 100; the HTTP requests the proxy served but did not record
because a rate limit was at its ceiling, their **% of Total** HTTP
passthrough and the **Rate Limit Reasons**; rate limits are
[gated](tenant-settings.md#rate-limits) by `rate_limiting`, so the card
stays empty on a tenant that never had them). A manual recording pause is
not a rate limit and is not counted here, and neither are WebSocket
messages: those show as **Messages Not Recorded** on their session. The
cards freeze while the monitor is paused.

The table below lists hosts with **Last Accessed**, **Host** (with a
badge per type seen: **HTTPS** green, **HTTP** blue, **Fallback**
yellow), **Type**, **Connections**, **Requests**, **Traffic** and, on a
wide window, **Fallbacks** (the host's fallback share, yellow, amber
from 5 % and red from 10 %). **Traffic** is the host's bytes over the
selected time range, ↑ from the client towards the host and ↓ back from
it; a tunnel is not decrypted, so these are raw TLS bytes, handshake
included, and a tunnel's bytes count once it closes. **Last Accessed**,
**Host** and **Connections** sort the table, most connections first by
default, and it pages 20 hosts at a time with numbered pages and a
"Showing N of M hosts" count. The sort is kept in the URL with the
filters and the page. A tenant keeps at most 1,000 hosts of each type a
minute; traffic to further hosts in that minute is counted under the
host **(other hosts)**.
Filters: **Host**, **Type** (**HTTPS**, **HTTP**, **Fallback**; a host
seen with several types matches any of them) and **Reason** (**Rate
Limited**, **Normal**); **Clear** is enabled by any of them.

### Recording a passthrough host again

Each row's **Actions** menu starts recording the host again. In
**Record selected** mode it offers **Record Host** and **Record Domain**:
the first adds the exact host to the recorded hosts, the second the
host's domain and every host below it (`example.com` and
`*.example.com`). In **Record all** mode it offers **Record Host** alone, which removes
from the passthrough hosts every entry the host falls under: the exact
host and a `*.domain` entry above it. Removing only the exact host
records that host and nothing else. A `*.domain` entry also covers the
domain's other hosts, so when one is among them **Record Host** first
asks, naming the entries it will remove and saying that the other hosts
under that entry will be recorded too; cancel leaves the list as it is.
To keep the rest of the domain passed through, list those hosts in
**Passthrough hosts** on the **Recording** card of the tenant's
[**Settings**](app:/tenants/{tenant}?tenants_tab=settings) section before
removing the `*.domain` entry.
Either way it changes the tenant's settings and so needs the tenant
admin role.

## SSL errors

The [**SSL Errors**](app:/monitor?monitor_tab=ssl_errors) tab records a
row for every TLS handshake that fails on either leg, so a client that
rejects the tenant's CA and an upstream whose certificate the proxy will
not accept both show up here.

| Column            | Shows                                                          |
|-------------------|----------------------------------------------------------------|
| **Timestamp**     | When the handshake failed                                      |
| **Direction**     | **↑ Upstream** (proxy to server) or **↓ Client** (client to proxy) |
| **Host**, **Port**| The peer                                                       |
| **Error Type**    | The class of failure, see below                                |
| **Error Message** | The TLS alert or verification error                            |

Upstream error types are **Unknown CA**, **Hostname Mismatch**,
**Expired**, **Not Yet Valid**, **Self-Signed**, **Chain Invalid** and
**Revoked**. Client-side ones are **Client: Unknown CA**, **Client: Bad
Certificate**, **Client: Expired**, **Handshake Timeout**, **Protocol
Version**, **Cipher Mismatch** and **Client Cert Rejected** (a client
certificate the proxy port did not accept, see [client
certificates](connecting-clients.md#client-certificates)). Anything else
is **Unknown**.

Not every client says "unknown CA" when it does not trust the tenant's CA,
so **Client: Unknown CA** also covers the two common ways a client rejects
the proxy's certificate without saying why. Java clients send
`certificate_unknown`, recorded as *Client rejected the proxy's certificate
(certificate_unknown)*. A TLS 1.3 client such as `curl` sends an alert the
proxy cannot read, recorded as *Client aborted the TLS 1.3 handshake after
receiving the proxy's certificate; its alert could not be read
(bad_record_mac)*. Both messages say the cause is most often an untrusted
CA, and the fix is the same as for an outright unknown CA. A client that
closes the connection without any alert stays **Unknown** (*Connection
closed during SSL handshake*). For any other alert, the message says
whether the client sent it or the proxy raised it.

Filters: **Host**, **Error Message**, **Inbound Conn ID** (a full id) and
**Direction** (**All**, **Upstream** or **Client**). They apply as you
type, without the 300 ms wait.

An expanded row shows **Error Details** (the **Error ID** with a copy
button, **Occurred At**, the copyable host and port, the **Full Error
Message**, the **HTTP Exchange ID** when the failure belongs to a
recorded exchange, and the **Instance**), a **Connection** line whose
**Show →** opens the connection, and **Certificate Information** with the
**Server Certificate** the peer presented as a collapsible PEM with a
copy button and its **Certificate Chain**, when one was received.

Errors older than the live window are found on the
[Search](app:/search?search_type=ssl_errors) page's **SSL Errors** type,
described in [searching recorded traffic](search.md#ssl-errors). When
the **Max scan rows** cap shortens this tab's list, the notice above it
links there.

### Fixing an upstream error from the row

An expanded **Upstream** row carries an **Actions** menu with the three
usual remedies, so the tenant's
[**Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification)
section (tenant admins) is rarely needed:

- **Skip Verification for Host** adds the host to the tenant's skip list
  (see [SSL verification](certificates.md#ssl-verification)). It is not
  offered for a **Revoked** certificate.
- **Import Certificate** saves the certificate the upstream presented as
  an upstream CA named "<host> CA Certificate", described "Imported from
  SSL error". Offered only when the certificate was captured.
- **Extract Cert from Host** connects to the host again, fetches its
  certificate and saves it the same way. Offered only to a `tenant_admin`
  of the tenant, since the connection leaves from the proxy's own host.

The two that save a certificate only help a tenant that verifies with
its own list: upstream CAs are consulted in **Verify with Custom CA
Certificates** mode and ignored in the default system-bundle mode, where
**Skip Verification for Host** is the remedy
([when an upstream's certificate is not trusted](certificates.md#when-an-upstreams-certificate-is-not-trusted)).

Each of them deletes the error row once it succeeds, returns the list to
page 1 and confirms with a toast.

### Fixing a client-side error

Client-side failures almost always mean the client does not trust the
tenant CA; see
[trusting the tenant CA](connecting-clients.md#trusting-the-tenant-ca)
and [troubleshooting HTTPS](troubleshooting-https.md#the-client-refuses-the-proxys-certificate).

## Metrics [pro]

The [**Metrics**](app:/monitor?monitor_tab=metrics) tab exists only when
the installation is licensed for the `metrics` feature (see
[licensing](reference-licensing.md)). There is no per-tenant toggle:
unlicensed, the collector is not started, no snapshots are written and
the tab is not shown.

Hot paths emit telemetry events; a collector aggregates them in memory
and writes a snapshot every 60 seconds. Nothing on a request path waits
for the collector. The tab reads those snapshots for the selected time
range and labels every section with its source: **aggregated** sections
(blue badge) cover every instance sharing the database and reload at
most once a minute, the **Hosts** table badged **recorded, all
instances** (indigo) is read from the recorded connections on the
Connections and WebSocket tabs, and sections badged **<node>, live**
(green) are that node's process state and do not follow the time range.
A section with rows but nothing in the window says **no activity in this
window**; one that has never written a row says **No data yet**.
**Refresh** re-reads everything and the header shows **Last updated**.

### Nodes

When more than one instance wrote rows in the window, a node picker
beside the time range (**All nodes** plus each node) narrows the timeline
and the aggregated tiles to that node. The live sections cannot follow
it: picking another instance frames them in amber as **<node>, live —
not filtered**, because live state can only be read on the instance
serving the page, and the **Current minute** cards are hidden until the
picker is back on this instance or all nodes. The **Hosts** table cannot
follow it either: recorded connections carry an instance id, which is
only a node name when `INSTANCE_ID` is unset, so under another node the
table keeps covering every instance and its badge says **not filtered**.

### The cards

The cards, top to bottom:

- **Traffic** — **Total Requests**, **Requests/sec**, **Peak
  Requests/sec** and the **HTTP/1.1 / HTTP/2** split, plus response
  outcomes by class; a 1xx tile (**WebSocket upgrades (101)**) appears
  only when there were any.
- **Hosts** — one row per upstream host:
  - **Connections** alive in the range;
  - bytes **Sent** to the host, **Received** from it and their
    **Total**;
  - the **Protocols** that carried them (HTTP/1.1, HTTP/2, WebSocket,
    Passthrough, plus TLS when any of them was encrypted).

  The rows are the recorded connections: intercepted upstream
  connections, passthrough tunnels and WebSocket sessions, so a host
  that is both an API and a socket endpoint is one row with both
  protocols. How they are counted:
  - A connection counts when it was open at any point in the range, and
    its bytes are its lifetime total.
  - An HTTP connection or a passthrough tunnel writes them when it
    closes, so an open one is counted with no bytes yet; a WebSocket
    session's bytes are refreshed every second while it is open.
  - Bytes are the connection's bytes on the wire, not request bodies.

  If the table could not be read it says so instead of showing an empty
  table. The table sorts by total bytes, searches by host, pages 10
  hosts at a time and keeps the search, the sort and the page in the
  URL.
- **Speed** — these rows:
  - **Total Request Time** with avg, p50, p95, p99 and max;
  - **HTTP/1.1 Pool Checkout** with p50 and p95 (how long a request
    waited for a free upstream connection; it climbs when a pool is too
    small for its load);
  - **HTTP/2 Connection Acquire**, **Client TLS Handshake**, **Upstream
    TLS Handshake** and **Reverse Proxy Handshake** with p95 (the last
    two only when they had samples);
  - a **Samples** row and the **Worst minute P95**;
  - the **Authentication**, **Pipelines** and **Test Matching** stages
    under **Stage overhead** (the **Proxy Overhead** graph on
    [the timeline](#the-timeline) plots them per minute). The
    **Pipelines** stage is only the time before the upstream call; the
    **Pipelines** card below has the rest.

  Request counts, **Samples** and each average are exact. Each
  percentile and maximum is counted in steps of about 19% (four to a
  doubling of the time), so it is accurate to within that step; the TLS
  and reverse proxy handshake figures are computed from every handshake
  and are exact.
- **Pipelines** — what the pipelines cost the exchanges they applied
  to:
  - **Exchanges with pipelines** counts them, with their share of all
    requests.
  - **Executions written** counts the execution records saved for them.
  - **Match**, **Request** and **Response** give the average, P95 and
    worst minute's P95 of the three parts of an exchange's
    [pipeline time](recording.md#the-pipelines-group), a held body's
    decoding and encoding included.
  - **Outbound** is the part of request and response the steps spent
    waiting on calls outside the proxy (Request steps and token
    fetches), averaged over the same exchanges, those without a call
    counting 0.
  - **Reductions** is not a time: the work the steps did per exchange,
    every phase's (a Script's own process included), as the Erlang VM
    counts it. It does not change with the machine's load, so it is the
    figure to compare across builds or after changing a pipeline;
    **Instance Health**'s reductions per request is the whole node's
    work, pipelines and all.

  **Per pipeline** lists each pipeline that applied in the range, with
  these columns:
  - **Matched**: how many exchanges it matched.
  - **Failed**: how many of its executions failed.
  - **Timeouts**: how many times its steps ran past their timeout (its
    tooltip splits them as below).
  - **Async runs**: the runs its Async steps started.
  - **Async full**: the Async steps that found no free slot (its tooltip
    splits them into failed and skipped; see
    [Async runs](tenant-settings.md#async-runs)).
  - **Async failed**: the runs of its Async steps' own steps that
    failed. Such a run is counted apart: in neither **Matched** nor
    **Failed**, nor in the times below.
  - **Request avg**, **Request p95**, **Response avg** and **Response
    p95**: its own steps' time. These four times leave out the work
    around the steps, which the exchange shares between its pipelines
    and which is in the figures above.
  - **Reductions avg** and **Reductions p95**: its steps' reductions per
    exchange.
  - **Executions**: the executions written for it.

  Each p95 there is the worst minute's in the range, since a percentile
  cannot be rebuilt across minutes. A pipeline deleted since keeps the
  name it had, marked **(deleted)**; one deleted before its name was
  recorded shows as **Deleted pipeline** and the start of its id. The
  table searches by name, sorts by any column (most matched first by
  default), pages 10 pipelines at a time, and keeps the search, the sort
  and the page in the URL.

  **Step timeouts**, under it, appears when a step ran past its timeout
  in the range: one row per pipeline, step, plugin and phase, with how it
  was **Stopped** and how many times, most first, at most 50 rows.
  - **Killed by the watchdog** is a step that could not stop itself: the
    proxy ended it and the request failed with `timeout`, whatever the
    step's error policy. A killed step's exchange is not in **Matched**,
    since what its pipeline did before the kill is lost with it
    ([timeouts](pipelines.md#timeouts-and-the-deadline)).
  - **Stopped at its timeout** is a step that ended itself at its time
    (Script, Request, Call, For each), after which its error policy
    decided.
- **Front Doors** — handshakes and refusals at the secure ingress
  (including client-certificate and plaintext refusals and the relay
  preamble), the reverse-proxy listener (accepts, completed handshakes,
  handshake and unattributed refusals) and connection admission
  (rejections, accept-worker rejections, refusals and quota rejections).
  Rows carry a scope chip, since the card mixes installation-wide and
  this-tenant counters, and a **Current minute** block shows the live
  counters.
- **Outbound Connections** — HTTP/2 connections opened, closed and
  failed, streams opened and refused, bridge decisions (allowed and
  refused), send queue overflows and drain failures, and **HTTP/1.1 Pool
  Pressure** with checkouts on a full pool and checkout samples.
- **Adaptive Systems** — live, three readings:
  - the **H2 Inbound Window** against available and total RAM;
  - the **Stream Budget** (active, budget, initial and reclaimed; red
    when the budget is below its initial value or anything was
    reclaimed);
  - **Held for pipeline bodies**: the bytes of request and response
    bodies held in memory for pipelines' body steps across the instance
    against its limit (**off** when there is none), and the open holds.
    A body that would pass the limit is not held, which fails the body
    steps of a pipeline set to Refuse and lets the body through
    untouched for one set to Bypass
    ([body size](pipelines.md#body-size)).

  Steps, and bodies on HTTP/1.1 connections, wait in line for memory
  first:
  - **Waiting** is the line now;
  - **Waited** is how many got their memory after a wait since the proxy
    started (with the average and the longest wait);
  - **Refused** is how many were turned away, by reason: the wait ran
    out, the line was full, or they could not wait (a body on an HTTP/2
    connection).
- **Instance Health** — CPU (normal, dirty CPU and dirty IO
  schedulers), host load per core, **Reductions** (the rate so far this
  minute and the cost per request, which waits for 100 requests in the
  minute), **Runtime Memory** (total,
  processes, binary, ETS) against its **Ceiling** (the container limit or
  host total), ports and processes against their limits, sockets, and
  sockets per open connection. Live; "unavailable" until two samples
  exist.
- **Pool Statistics** and **Pools by Host** — live pool readings from
  the node that served the page; Pools by Host searches, sorts and pages
  10 hosts at a time, and keeps the search, the sort and the page in the
  URL.
- **Current Pool Configuration** — the tenant's pool settings as
  configured, not a live reading.
- **WebSocket** — sessions opened and closed, upgrade failures and
  **Upgrade Latency**, messages and bytes per direction (a tenant with
  WebSocket recording off still reports sessions and bytes, not message
  counts).
- **Recording Pipeline** — per-buffer queue depth (min, avg, max) and
  error counts for the HTTP exchange, connection, WebSocket message,
  WebSocket session and test execution buffers, installation-wide, a **Database
  Queue Time** card and **DB Queue Timeouts** tiles for the traffic and
  main pools, and a **Current minute** block. There is no drop counter:
  a full buffer makes traffic wait, unless the database is away and the
  tenant's **Database outage** setting says otherwise.

### The timeline

The timeline chart draws one graph at a time, chosen from the picker:
**Req/sec**, **Response Time**, **Errors**, **WebSocket**, **TLS
Handshake**, **Proxy Overhead**, **Pipelines**, **Recording Queue**, **Queues**,
**Pools**, **Stream Budget**, **Memory / Window**, **Body Memory**, **CPU**,
**Reductions**, **Runtime Memory** and **Ports / Processes**. **Proxy Overhead** draws one line
per stage (authentication, pipelines, test matching): the average time
each took per minute before the upstream call, with its p95 in the
tooltip and a gap for a minute with no requests. **Pipelines** draws
match, request, response and outbound (within request and response): the average time per exchange a pipeline
applied to, with the p95 in the tooltip and a gap for a minute with no
such exchange. A graph can hold several lines, toggled in its legend, and a
caption under it says what the lines measure. It plots one-minute
buckets (the **1m buckets** chip) for this tenant or the installation
(the scope chip). The current minute is appended as a hollow,
provisional bucket and refreshed every five seconds unless the window is
paused, a custom range is set, another node is picked or the chart is
collapsed with its chevron (collapsing stops live appends; expanding
reloads). Drag on the chart to zoom into a time range: the selection
becomes a **Custom Range** in the URL. **Zoom out**, under the chart,
steps back through the ranges earlier zooms left, one at a time, back to
a preset that follows the clock again; picking a range from **Time
Range** or typing dates forgets those steps. The chosen graph and node
are URL parameters, so a link reproduces the view.

Per-tenant snapshots follow the tenant's performance-metrics retention
setting; installation-wide rows follow the installation default
(`PERFORMANCE_METRICS_RETENTION_DEFAULT_WEEKS`) and are pruned by the
data-cleanup job. A row is stamped with the start of its minute, so a
bucket at 10:04 is the traffic between 10:04 and 10:05.

### Reading the figures

**What a request is.** **Total Requests**, **Requests/sec**, the response
classes and the timings count HTTP exchanges, split by the protocol the
client spoke. A WebSocket upgrade is one of them: it counts as a request
with the duration of its handshake and lands in the 1xx tile, or in the
4xx or 5xx class when it was refused. The session it opens is not a
request. Relayed frames appear only on the **WebSocket** card and graph,
and how long a session stayed open is in no timing.

**A terminated exchange is counted, not timed.** A
[terminated exchange](recording.md#terminated-exchanges) adds to
**Total Requests** and to its response class, but its duration is left
out of **Total Request Time** and the **Response Time** graph: it
measures how long the tear-down took, not how long anyone waited for a
response.

**Two P95 figures.** A percentile over a time range cannot be computed
from per-minute rows, so the **Speed** card shows two numbers. The p95
beside each timing is the average of the per-minute p95s, weighted by how
many samples each minute had, so a quiet minute does not pull it as hard
as a busy one. **Worst minute P95** is the single worst minute in the
range. Read the first as the typical figure and the second as the
incident: far apart, they say a short stretch was much slower than the
rest.

**Four TLS handshakes, never added together.** **Client TLS Handshake**
is the proxy's handshake with the client inside a CONNECT tunnel,
**Upstream TLS Handshake** is the proxy dialling an upstream, **Reverse
Proxy Handshake** is the reverse-proxy listener, and the secure-ingress
handshakes are on **Front Doors**. The time to open the TCP connection is
excluded from the client and upstream figures, so the two compare
directly, and a plaintext upstream adds no sample.

**CPU is the runtime's schedulers, not the host.** The **CPU** graph
plots, per minute, the average share of time each scheduler class spent
working. The classes saturate independently, which is why they are
separate lines: **normal** carries ordinary request work, **dirty CPU**
runs long native calls, which is where TLS and other crypto land, and
**dirty IO** runs native calls that wait on the disk, such as recording
writes, body files and log output. A proxy doing a lot of TLS can be
pinned on dirty CPU while normal reads as idle. Network sockets appear in
none of the three. **Load per core**, on the right-hand axis, is the
host's own figure and counts everything on the machine, including the
database or another instance. A minute with fewer than two samples, such
as the first after a start, is drawn as a gap, not as 0 %.

**Reductions count work, not time.** A reduction is the runtime's own
unit of work, roughly one function call. The **Reductions** graph plots
the rate per second and, on the right-hand axis, the cost per request:
the minute's reductions divided by the requests every tenant served on
the node. No clock is involved, so a busy host or another program on the
machine does not move it, which makes the cost per request the steadiest
figure for comparing two builds; lower is better. Work done in native
code is undercounted, TLS encryption above all, so a TLS-heavy load
costs more than the figure says. Pipeline steps that run their work
outside the VM (WebAssembly steps such as JavaScript and Lua, Camel and
Command steps) are left out of the count as well: a **!** after a
pipeline reductions figure, or after the node's, says that exchanges in
the range ran such steps, and its tooltip says how many. The cost per request is drawn only for
a minute with at least 100 requests: the node's background work divided
by a handful of requests reads as a cost they never had. A minute
recorded before the proxy counted reductions is a gap, not a 0.

**Sockets are not connections.** A TLS connection holds more than one
port, so a healthy proxy sits well above one socket per connection. Watch
the trend of sockets per open connection on **Instance Health**, not the
value: a ratio that climbs while connections stay flat is a leak, a high
but flat ratio is TLS working normally. The **Ports / Processes** graph
shows the slope long before the
[port notification](system-notifications.md#what-raises-one) fires. The
port, process and memory limits are on the card and not on the graphs,
because a limit orders of magnitude above the reading would flatten every
line.

**Body Memory** draws the memory held for pipelines (their bodies and
what their steps reserve) against the limit in force, dashed, which
falls while the machine runs short of memory; and on its right-hand axis
the longest the waiting line got in each minute and the steps and bodies
refused in it. Held running along the limit while Waiting rises is a
proxy busy but keeping up; Refused rising means requests got 503 (or
502 on the response side).

**Two memory graphs, two ceilings.** **Memory / Window** shows the
*host's* available RAM, because that is what sets the HTTP/2 inbound
window; the window is drawn as steps because it moves between fixed
tiers. **Runtime Memory** shows what the proxy process itself holds,
and the **Ceiling** on **Instance Health** is the limit it is bound by:
the container's memory limit where one is set, the host's total
otherwise. Inside a container the two disagree, and **Runtime Memory**
against its ceiling is the one to trust, since the host figure overstates
the headroom the process has. On **Runtime Memory**, binary is request
and response bodies and TLS buffers, and is where a leak shows first.

**Is recording keeping up?** Read three things in order. The database
lines of the **Queues** graph are checkouts waiting for a connection; a
rising line is the first sign. **Database Queue Time** on **Recording
Pipeline** is how long they waited, and rises next. **DB Queue
Timeouts** is the only one that means work was lost: a checkout that
timed out returned an error to its caller, and because it fails fast it
barely moves the queue-time percentiles. A non-zero traffic-pool figure
usually means the recording writers are using the whole pool; an
installation administrator can raise it with `TRAFFIC_POOL_SIZE`.
Queue depths are sampled whether or not this tab is open, so an incident
nobody watched can still be read afterwards.

**All nodes.** With several instances, each minute is one point per
graph, and how the nodes combine depends on the figure. Counts and
queues are summed, as are **Pools**, **Runtime Memory** and **Ports /
Processes**, and **Body Memory** (each node has a budget of its own).
**Memory / Window** takes the lowest node and **Stream
Budget** the most constrained budget, since free RAM does not add up
across machines. **CPU** takes the busiest node: two nodes at 60 % are
not a cluster at 120 %. **Reductions** adds the nodes' rates together,
and its cost per request is all nodes' reductions over all nodes'
requests. On the tenant graphs, **Req/sec**, **Errors**
and **WebSocket** add the nodes together. **Response Time** and **TLS
Handshake** average across nodes weighted by how many requests or
handshakes each node timed, and their P95 lines, and the Response Time
max, are the worst node's for that minute, since a percentile cannot be
added up. The hollow current-minute point is the instance serving the
page alone, and is replaced by the all-node figure once the minute is
saved.
