---
title: Searching recorded traffic
section: Basics
order: 5
summary: Find exchanges across the whole history with filters or a condition tree, group them, and share the search as a link.
verified: "0.9.0"
---

The monitor shows what is arriving now.
[**Search**](app:/search) (`G S` from the
keyboard) finds traffic across everything the tenant still keeps, groups
it, and shares a search as a link. It has no live stream, every query is
bounded by a time range, and the results come from a separate database
pool with a longer statement timeout, so a long search cannot starve the
proxy. Result rows are the monitor's: click one to expand it
([exchange detail](recording.md#exchange-detail)). The
[**Actions** menu](recording.md#the-actions-menu) is the monitor's with
two differences: the **Passthrough** items appear in **Record all** mode
only, and there is no **Extract cert from host**. The **Show →** links
on a connection leave for the monitor's
[Connections](app:/monitor?monitor_tab=connections) tab.

The page searches one traffic type at a time, chosen with the strip
under the heading (see [traffic types](#traffic-types)); the rest of
this page describes the **HTTP** type unless a section says otherwise.
Within a type the page has two modes, switched with the
[**Search**](app:/search?search_tab=simple) /
[**Advanced Search**](app:/search?search_tab=advanced) tabs in the
filter panel, and two result views, **Table** and **Tree**, under the
timeline chart. Switching mode, view or page, sorting and loading a
saved search all run a query; editing a filter or switching type waits
for **Search**.

## Traffic types

The strip between the heading and the timeline picks what is searched:
[**HTTP**](app:/search?search_type=http),
[**WebSocket Sessions**](app:/search?search_type=websocket_sessions),
[**WebSocket Messages**](app:/search?search_type=websocket_messages),
[**Inbound Connections**](app:/search?search_type=inbound_connections),
[**Outbound Connections**](app:/search?search_type=outbound_connections)
[**SSL Errors**](app:/search?search_type=ssl_errors), in the order of
the monitor's tabs, then
[**Pipeline Executions**](app:/search?search_type=pipeline_executions),
which the monitor has no tab for. `G 1` to `G 7` switch from the
keyboard, and the command palette lists all seven. Switching keeps the **Time Range**, the
tenant and the collapsed state of the chart and the panel. A type you
have not searched yet starts empty over the same range, and nothing runs
until you press **Search**. A type you searched earlier comes back as
you left it, without a query: its filters, mode and condition tree, the
sort, the grouping, the expanded rows, the rows found so far (paging on
resumes the scan where it paused), the count and the chart. A **Time
Range** changed on another type stays pending above those results until
you press **Search**. Results of the types not on screen are kept up to
a fixed number of rows, oldest dropped first; a search still running
when you switch is stopped and not kept.

Leaving the page keeps them too. Coming back to
[**Search**](app:/search) in the same browser tab reopens the type you
had on screen with everything it found, and the other types you searched
are still in the strip. The results are held for that browser tab only,
for half an hour after they were last used. A reload starts afresh, and
a link that carries a type's filters (a
[shared search](#sharing-a-search), a deep link or a **Back** step)
restores the results if they were searched with exactly those filters
and runs the search otherwise. After signing out or switching tenant
they are not restored.

Each type has its own simple form, advanced fields, timeline graphs,
tree levels and saved searches (a saved search is listed and loaded only
on its own type); the scan, the time range, the table mechanics and the
sharing rules are the same for all of them.

### HTTP exchanges

The default type, and the one the rest of this page describes: the
`/search` address without a `search_type` means HTTP, as does any link
carrying an `exchange_id`. Rows are exchanges, with the monitor's
columns, the **Actions** menu and the request and response detail.

### WebSocket sessions

[**WebSocket Sessions**](app:/search?search_type=websocket_sessions)
searches the sessions the
[WebSocket Sessions](app:/monitor?monitor_tab=websocket) tab of the
monitor records, over the whole history the tenant keeps. Rows have the
monitor's columns (**Connected At**, **URL**, **Status**, **Upstream
Host**, **Duration**, **Messages**, **Bytes**), and a row expands into
the same **Session Details**, **Traffic** and **Headers & Metadata**.
The inbound connection is named without the monitor's **Show →**, and
**View Messages** opens the
[WebSocket Messages](#websocket-messages) type filtered to the session,
over a custom range from the minute it connected to the minute after it
closed.

A session belongs to a range when it **opened** in it. The monitor tab
also lists a session that opened earlier and was still open during its
window; this type does not, so the table, the timeline and the scan
count the same rows. To find a long-lived session, widen the range back
to when it connected.

The simple form has **URL** (matched on the path before the first `?`,
`|` for alternatives), **Upstream Host** (text anywhere in the host, `|`
for alternatives), **Status** (**Open**, which is connecting or
connected, or **Closed**), **Close Code** (one code or a comma-separated
list, such as `1006` or `1000,1011`), **Inbound Conn ID** and **Session
ID** (one full id each, `|` refused) and **Time Range**. The session id
is the **ID** at the top of an expanded session's details and the id
every message of the session carries.

Advanced search offers **Session ID** and **Inbound Conn ID** (equals,
not equals, contains, does not contain), **URL** (contains and does not
contain on the path; equals and not equals on the whole stored URL),
**Upstream Host** and **Client IP** (contains, does not contain, equals,
not equals), **Upstream Port** and **Close Code** (equals, not equals,
in, not in, greater/less than or equal), **Protocol** (`ws` or `wss`),
**Status** (`connecting`, `connected` or `closed`; equals, not equals,
in, not in), **Close Reason** (contains, does not contain),
**Recording Stopped Reason** and **Instance** (contains, does not
contain, equals, not equals), **Client Port** (equals, not equals, in,
not in, greater/less than or equal) and **Messages Sent**, **Messages
Received**, **Bytes Sent**, **Bytes Received** and **Recording Skipped**
(equals, not equals, greater/less than or equal). A negated
condition on the close code or the close reason keeps the sessions that
have none, which are the ones still open.

The timeline plots **Sessions** (sessions opened per bucket) or
**Bytes** (the bytes those sessions sent and received over their whole
life, whenever they moved; the legend toggles each). **Connected At**,
**Status** and **Upstream Host** sort the table, newest first by
default; the tree's levels are **host** and **path** (the default
grouping), **status** and **close code** (`(open)` for a session without
one), its rows sort by **Time**, **Host**, **Path**, **Status**, **Close
Code** or **Bytes**, and a group's red badge counts the sessions that
closed with a code other than `1000` or `1001`. A link with a
`session_id` opens this type with the id filled in and a custom range of
one hour either side of the moment the session connected.

### WebSocket messages

[**WebSocket Messages**](app:/search?search_type=websocket_messages)
searches the messages the
[WebSocket Messages](app:/monitor?monitor_tab=websocket_messages) tab of
the monitor records, over the whole history the tenant keeps. Rows have
the monitor's columns (**Timestamp**, **URL**, **Direction**, **Size**,
**Session**, **Seq**, **Payload Preview**); a row expands into the same
**Message Details** and **Payload** panes, with **Prettify**, **Raw** and
**Expand nested** on the payload.

The simple form has **URL** (the session's URL, matched on the path
before the first `?`, `|` for alternatives), **Payload** (text anywhere
in the stored payload or its preview, `|` for alternatives), **Size**
(the HTTP form's size syntax: `>100`, `>=1MB`, `<500KB` or `>100&<1MB`),
**Session ID** and **Message ID** (one full id each, `|` refused),
**Direction** (**Client → Server** or **Server → Client**), **Type**
(**Text** or **Binary**) and **Time Range**. Payloads are searchable as
far as they were stored: the inline prefix up to the installation's inline threshold
(see the monitor tab's description), and never a binary or file-stored
payload beyond its preview.

Advanced search offers **Message ID** and **Session ID** (contains, does
not contain, equals, not equals), **URL** (contains and does not contain
on the path; equals and not equals on the whole stored URL), **Payload**
(contains, does not contain), **Direction** and **Type** (equals, not
equals, in, not in), **Payload Size** (equals, not equals,
greater/less than or equal, in whole bytes), **Opcode** (equals, not
equals, in, not in: `1` text, `2` binary, `8` close, `9` ping, `10`
pong) and **Truncated**, **Masked**, **Compressed** and **Fragmented**
(true or false).

The timeline plots **Messages** (a count per bucket) or **Bytes** (the
average, largest and total payload size per bucket); the legend toggles
the three size series. **Timestamp**, **Direction** and **Size** sort
the table, newest first by default; the tree's levels are **host** and
**path** (from the session's URL, the default grouping), **direction**
and **session** (the last characters of the session id), and its rows
sort by **Time**, **Host**, **Path**, **Direction**, **Session** or
**Size**. A link with a `message_id` opens this type with the id filled
in and a custom range of one hour either side of the message, as
`exchange_id` does for HTTP.

### Inbound connections

[**Inbound Connections**](app:/search?search_type=inbound_connections)
searches the client connections the **Inbound** side of the monitor's
[Connections](app:/monitor?monitor_tab=connections) tab records, and
[**Outbound Connections**](#outbound-connections) the proxy's
connections to upstreams: the monitor's two sub-tabs are two types here.
Rows have the monitor's columns (**Connected**, **Type**, **Client IP**,
**Target Host**, **TLS**, **To proxy**, **Handshake**, **Duration**,
**Status**, **Close Reason**), and a row expands into the same details.
Instead of the monitor's buttons, **HTTP Traffic**, **WebSocket
Sessions** and **SSL Errors** are links to those Search types filtered
to the connection, over a custom range from the minute it connected to
the minute after it closed.

A connection belongs to a range when it **opened** in it, as a
[WebSocket session](#websocket-sessions) does; the monitor tab also
lists one that opened earlier and was still open during its window.

The simple form has **Target Host** and **Close Reason** (text anywhere
in the value, `|` for alternatives), **Type** (**All HTTP** for HTTP,
HTTPS and HTTP/2 together, or one type), **Status** (**Open** or
**Closed**), **Connection ID** (the numeric id an inbound row's details
show, or the row's full UUID, the id its exchanges, sessions and errors
carry) and **Time Range**. The client is an advanced condition
here, not a select.

Advanced search offers **Target Host**, **Client IP**, **SNI Hostname**,
**TLS Version**, **ALPN Protocol**, **Cipher Suite**, **Client Cert
Fingerprint**, **GOAWAY Error**, **Close Initiator**, **Auth Method**
and **Instance** (contains, does not contain, equals, not equals),
**Close Reason** (the same four on the raw reason), **Connection UUID**
and **Client ID** (the same four), **Connection ID** (equals, not
equals), **Target Port**, **Client Port** and **Local Port** (equals,
not equals, in, not in, greater/less than or equal), **Type** (the stored names `http`, `https`, `http2`,
`websocket` and `passthrough`; equals, not equals, in, not in),
**Status** (`open` or `closed`), **TLS To Proxy** and **TLS Session
Resumed** (true or false) and **Requests**, **Bytes Sent**, **Bytes
Received**, **First Request After (ms)**, **Idle At Close (ms)** and
**Streams Refused** (equals, not equals, greater/less than or equal; an
empty value matches none of them). A negated condition keeps the rows the
field is empty on: "close reason does not contain idle" lists the
connections still open.

The timeline plots **Connections** (connections opened per bucket) or
**Bytes** (what they sent and received over their whole life, as for
sessions). **Connected**, **Type** and **Target Host** sort the table,
newest first by default; the tree's levels are **host** and **type**
(the default grouping), **status** and **close reason** (`(none)` while
open), and its rows sort by **Time**, **Host**, **Type**, **Status** or
**Bytes**. A link with a `connection_id` opens this type with the id
filled in and, for a UUID, a custom range of one hour either side of the
moment it connected.

### Outbound connections

[**Outbound Connections**](app:/search?search_type=outbound_connections)
searches the **Outbound** side: the proxy's connections to upstreams,
with the monitor's columns (**Connected**, **Pool**, **Host**, **Type**,
**TLS**, **Handshake**, **Duration**, **Status**, **Close Reason**) and
details. **HTTP Traffic** links to the HTTP type filtered to the
connection over its span. The range rule is the inbound one.

The simple form has **Host** and **Close Reason** (text, `|` for
alternatives), **Pool** (**HTTP/1**, **HTTP/2**, **Streaming H1** or
**Streaming H2**), **Status**, **Connection ID** (a full UUID; outbound
rows have no numeric id) and **Time Range**. Advanced search offers
**Host**, **TLS Version**, **ALPN Protocol**, **Cipher Suite**,
**Server Cert Subject**, **Server Cert Issuer**, **GOAWAY Error**,
**Close Reason**, **Connection ID** and **Instance** (contains, does not
contain, equals, not equals), **Port** (equals, not equals, in, not
in, greater/less than or equal), **Pool** (`http1`, `http2`,
`streaming_h1_pool`, `streaming_h2_holder`; equals, not equals, in, not
in), **Type** (`http` or `https`), **Status**, **TLS Session Resumed**
and **Reuse Count**, **TCP Connect Time (µs)**, **Max Streams**,
**Requests**, **Bytes Sent** and **Bytes Received** (equals, not equals,
greater/less than or equal; the connect time in whole microseconds, as
stored).
The graphs are the inbound ones; the tree's levels are **host** and
**pool** (the default), **status** and **close reason**, and its rows
sort by **Time**, **Host**, **Pool**, **Status** or **Bytes**.

### SSL errors

[**SSL Errors**](app:/search?search_type=ssl_errors) searches the failed
TLS handshakes the [SSL Errors](app:/monitor?monitor_tab=ssl_errors) tab
of the monitor records, on both legs, over the whole history the tenant
keeps. Rows have the monitor's columns (**Timestamp**, **Direction**,
**Host**, **Port**, **Error Type**, **Error Message**), and a row expands
into the same **Error Details** and **Certificate Information**. The
remedies menu (**Skip Verification for Host**, **Import Certificate**,
**Extract Cert from Host**) and the connection's **Show →** stay on the
monitor tab: here the expanded row names the inbound connection id
without a button, and the fixes are made from the monitor
([fixing an upstream error from the row](monitor-tabs.md#fixing-an-upstream-error-from-the-row)).

The simple form has **Host** and **Error Message** (text anywhere in the
value, `|` for alternatives), **Error Type** (every type the monitor
tab lists), **Direction** (**Upstream** or **Client**), **Inbound Conn
ID** and **Error ID** (one full id each, `|` refused) and **Time Range**.

Advanced search offers **Host** (contains, does not contain, equals, not
equals), **Error Message** (contains, does not contain), **Port**
(equals, not equals, in, not in, greater/less than or equal), **Direction**
and **Error Type** (equals, not equals, in, not in; the values are the
stored names, such as `upstream`, `client_handshake`, `unknown_ca` or
`alert_bad_certificate`) and **Error ID**, **Inbound Conn ID**,
**HTTP Exchange ID** and **Instance** (equals, not equals, contains,
does not contain). A
new condition starts on **Host**, since the type has no URL.

The timeline plots **Errors** (a count per bucket) or **By Direction**
(upstream and client errors stacked per bucket; the legend toggles
each). **Timestamp**, **Direction**, **Host**, **Port** and **Error
Type** sort the table, newest first by default; the tree's levels are
**host** and **error type** (the default grouping), **direction** and
**port**, and its rows sort by **Time**, **Host**, **Error Type**,
**Direction** or **Port**. A row's time is when the handshake failed, so
a range finds the errors that happened in it. A link with an `error_id`
opens this type with the id filled in and a custom range of one hour
either side of the error.

### Pipeline executions

[**Pipeline Executions**](app:/search?search_type=pipeline_executions)
searches the record each pipeline leaves on an exchange it ran on, the
rows the [**Executions**](app:/pipelines?pipelines_tab=executions) tab of the
Pipelines page shows the latest of, over the whole history the tenant
keeps, and charts them per pipeline. A row shows the **Pipeline** (with
the revision that ran; a pipeline deleted since shows its last name and
**(deleted)**), the **Outcome**, **Processing** (the time spent in that
pipeline's own steps, every phase, including the pipelines its steps
called), **Response** (the response time of the exchange it ran on),
the exchange's **Status** and **Method**, and the **URL**. A row expands
into the Executions tab's details: every step's outcome and **View Exchange**
and **View pipeline**. Table
layouts add **Engine Time** (the whole cascade's time, the same on
every pipeline that ran on one exchange), **Reductions**, **Error
Message**, **Client**, **Usage Plan** and the ids.

Each row also carries the client of the exchange it ran on and the usage
plan the exchange was counted against, as the HTTP type records them (see
[per-client usage](#per-client-usage)).

Response and Status are recorded from this version on: older rows show
`-` there and are left out of the response time graph. Rows written
before the client was copied have no client or plan. A terminated
exchange (a client that hung up, an upstream that broke off) has no
response time either, as on the HTTP type.

The simple form has **Pipeline** (text anywhere in the pipeline's
current name, `|` for alternatives), **Outcome** (**Succeeded** or
**Failed**), **Host** and **URL** (text in the URL before its query,
as on the HTTP type), **Method**,
**Status** (codes or classes such as `200|5xx`), **Processing ≥ (ms)**
(fractions allowed, such as `0.5`), **Revision**, **Error** (text in the
error message), **Client** (the client's name or key, `|` for
alternatives), **Pipeline ID**, **Exchange ID** and **Execution ID**
(one full id each) and **Time Range**. **Open in Search** on the
Executions tab fills them in from its own filters and runs the search.

Advanced search offers **URL** and **Transformed URL** (contains and
does not contain read the path; equals and not equals the whole URL
with masked query values blanked), **Method**, **Status Code**,
**Revision**, **Processing Time (ms)**, **Engine Time (ms)**, **Response
Time (ms)**, **Reductions**, **Succeeded**, **Conditions Matched**,
**Called by a step** (the run of a pipeline a Call step, **For each** or
Script called, not one the request matched), **Error Message**, **Client**, **Usage Plan**, **Usage Plan ID** and
**Execution ID**, **Pipeline ID** and **HTTP Exchange ID**, the client
fields matched as on the HTTP type. A new condition starts on **URL**.

The timeline plots **Executions** (succeeded and failed stacked per
bucket), **Processing Time** or **Response Time** (average, p95 and
maximum per bucket; a bucket with nothing timed is a gap), or
**Reductions** (average, p95 and maximum of the reductions each
execution's steps cost, the BEAM's count of work done, as the
**Reductions** column shows it; a bucket where no step ran is a gap).
A **!** beside the chart's buttons, and after a value in the
**Reductions** column, means steps ran work outside the VM (a
WebAssembly, Camel or Command step) that the count leaves out. Narrow the
search to one pipeline to chart that pipeline alone. **Timestamp**,
**Pipeline** (by revision), **Processing**, **Response** and **Status**
sort the table, newest first by default; the tree's levels are
**pipeline** and **outcome** (the default grouping), **revision**,
**host**, **method**, **status**, **client** and **plan**, and its rows
sort by **Time**,
**Pipeline**, **Processing Time** or **Response Time**. Grouping by
pipeline, then revision, shows how a new revision changed the times and
the failures; grouping by pipeline, then client, shows which clients a
pipeline fails for. A link with an `execution_id` opens this type with the id
filled in and a custom range of one hour either side of it.

## Simple search

[Simple search](app:/search?search_tab=simple) is a flat form, the
monitor's filter panel without its **Direction**, **Termination**,
**Upstream** and **On error** fields (those are the **Direction**,
**Outcome**, **Upstream** and **On Error** conditions of
[advanced search](app:/search?search_tab=advanced)):
**Methods**, **URL**, **Body**, **Headers**, **Query Params**,
**Status**, **Protocol (Server)**, **Client Protocol**, **Min Time
(ms)** / **Max Time (ms)**, **Req Size** / **Resp Size**, **Client**,
**Exchange ID**, **Connection ID** and **Time Range**.
Fields combine with AND; inside a text field a bar separates
alternatives (`shop|api`). The syntax is the monitor's (see
[filtering exchanges](recording.md#filtering-exchanges)): **URL** matches
the path before the first `?`; **Body** searches text bodies stored
inline; **Status** takes codes and `2xx` to `5xx`; the size fields take
`>100`, `>=1MB`, `<500KB` or `>100&<1MB`; **Client** matches the name
a client who signed in had at the time, or its key (see [per-client
usage](#per-client-usage)); **Exchange ID** and
**Connection ID** take one full id each, so `|` is refused there, and a
connection id finds inbound or outbound. A field that does not parse
disables **Search** with "Fix validation errors first". The label of a
field with a value turns amber and the action bar counts them.

**Headers** also matches the forwarding headers a
[reverse site](reverse-proxy.md) dropped from the request, which the
exchange lists under **Headers dropped by the site**.

A value the tenant masks is not matched by **Headers**, **Query
Params**, **Body** or any other text search while **Allow filtering on
masked data** is off, its default: searching for a hidden token finds
nothing, as the screen shows nothing. A masked header's name still
matches. See [tenant settings](tenant-settings.md#masking), which also
explains why such searches take longer. Whoever may see the recorded
values is not bound by the switch, and gets an eye button, **Show
value**, next to each masked value in the results
([who sees the recorded values](recording.md#who-sees-the-recorded-values)).

**Time Range** offers a rolling range from **Last 1 minute** to **Last
30 days** (default **Last 1 hour**), **Today**, **This week** or **This
month**, or **Custom**, pre-filled with the last ten hours; both dates
are required, From must precede To, and a To without seconds is rounded
up to the end of that minute. The ‹ › buttons beside it step to the
window before or after. Dates, the Timestamp column and the chart axis
use your account's display timezone, named next to the status line.

### The scan

Every search reads the time range newest-first in chunks rather than in
one query, so the first page of matches appears quickly however slow the
filter is. The scan pauses as soon as it has a page's worth of matches
and paging forward resumes it; it stops for good after 10,000
accumulated matches. Chunks start at 25,000 rows and adapt to the
database's speed between 10,000 and a million: a chunk that answered in
under two seconds is followed by a larger one, one that took more than
eight by a smaller one, and no chunk contributes more than 500 matches:
a chunk that holds more is continued from the last match it returned, so
none is skipped.

The status line under the panel follows both the scan and the row
count, which the timeline produces once a page is on screen. While the
scan runs it reads *Scanning… ~N rows, N matches*. Before the count
lands a paused scan reads *N matches found (~N rows scanned)* and a
finished one *Searched all ~N rows. N results found.* Once the count is
in, the line reads *Showing N of M results*, also when the scan paused
short of the end of the range: the count says how many there are, and
**Next** fetches more.

### Cancelling a search

A chunk that has not answered after 105 seconds ends the search with
"Search timed out". The database gives up on a single search query after
30 seconds. Whoever runs the proxy sets that limit for every tenant
(`SEARCH_STATEMENT_TIMEOUT_MS`), and the 105 seconds moves with it. **Cancel**, on the panel and on the timeline header,
stops the scan and the row count. After **Cancel** column sorting is
off unless the row count had finished and is under the threshold, and a
column sort in effect goes back to Timestamp (see
[The table](#the-table)). A badge shows the timings: *search
850ms (so far)* for the rows, then the timeline and count, which start
once a page is on screen.

### The table

The table pages 20 rows at a time with **Previous**, **Page N** and
**Next**, and the columns are the monitor's; the **Test** badge here is
a plain pill whose tooltip sends you to the monitor for the details.
**Timestamp**, **URL**, **Method**, **Status**, **Time** and
**Pipelines** sort the list, newest first by default; **Pipelines**
sorts by the time its badge shows, the pipelines' own time on the
exchange (without the time Request steps waited on calls outside the
proxy); re-running **Search** keeps the sort and
collapses the expanded rows. Column sorting is available only when the
matching set is known to hold at most the tenant's **Search Sort
Limit** (see [Monitor and search](tenant-settings.md#monitor-and-search);
100,000 rows unless the tenant or the installation's
`sort_row_threshold` sets otherwise).
Three things can establish that: the timeline's row count; a scan that
reached the end of the range, which then holds every match; and, on a
paused scan with no count coming (the timeline collapsed, or a count
that timed out or failed), the number of rows the tenant has in the time
range, since the matches cannot outnumber them. With a larger result
set, or while none of the three has answered (a paused scan with no time
range never gets the third), only **Timestamp** stays sortable and the
other headers show a dimmed sort icon and a tooltip that says so and
points at the setting. A
chosen sort that turns out too large is put back to Timestamp with the
toast "Sort reset to Timestamp — result set too large for column
sorting."; one that loses its backing because the count was given up and
the time range holds more rows than the threshold, or because the search
was cancelled, is put back with "Sort reset to Timestamp — the size of
the result set is not known, so column sorting is off." A column sort on a scan that
reached the end of the range orders the whole matching set. On a scan
that paused early it orders what has been scanned until the row count
lands; a count under the threshold, or with the timeline collapsed a
time range that holds no more rows than the threshold, then fetches the
whole set in that order with one query until the sort returns to
Timestamp.

### Table layouts

**Columns**, above the table on the left, opens a dialog that chooses
which columns the table shows and in what order. **Shown, in order**
lists the table's columns: drag one by its handle or use its arrows to
move it, and its ✕ to remove it. **Available** lists the others; click
one to add it at the end. Available is sorted by name, so a column you
remove lands in its place there. The table always keeps at least one
column.
Available also lists values the table leaves out by default, such
as an HTTP exchange's **Exchange ID**, **Client IP**, **Client**, **Usage Plan**,
**TTFB**, **Retries**, **Outcome** and **Trace ID**, its pipeline times
(**Pipeline Time**, **Pipeline Match**, **Pipeline Execution** and its
**Pipeline Request** and **Pipeline Response** phases, **Pipeline
Outbound**, **Pipeline Engine**, **Evaluation Mode**), the reductions its
pipelines' steps spent (**Pipeline Reductions**, the BEAM's work counter,
0 when no pipeline applied) and its tests (**Test Matching**, **Test Matching
Mode**, **Test Kind**, **Assertion Failed**, **Test ID**, **Test
Execution**), or a connection's
**Cipher Suite**, **ALPN** and **Requests**; none of them shows on the
built-in columns. Nothing that masking can hide is among them (headers,
query strings and bodies), and a URL column shows the URL without its
query string. Every extra column sorts like the
table's own, under the same **Search Sort Limit** (see [the
table](#the-table)), except **Client** and **Usage
Plan**. A column a layout shows
stays on screen at any window width, where the built-in columns drop
some on narrow windows.

#### Column widths

Widths are set on the table itself: drag a column's right edge, or
double-click the edge to fit the column to its contents; the icon at the
end of the header row clears every width you set. One column, marked
with the arrows in the dialog, fills the width the others leave (URL on
HTTP, Payload Preview on WebSocket messages, the host or the message on
the other types): its width is its minimum, and it grows into whatever
room is left. Dragging its edge narrower than that room gives the room
to the other columns, in proportion, so it keeps the width you dragged
it to. Click the arrows on another column to make it the one, or
on the filling column again to have none fill, in which case the rows
may end short of the window.

The dialog's **When the columns are wider than the window** decides how
the table meets the window:

- **Fit to window** (the default) keeps the whole table in the window:
  every column shrinks in proportion, down to a narrow minimum (a short
  header's width, else 72 pixels with the header shortened to an
  ellipsis, its name shown when you hover over it; 120 for the
  filling column). Dragging a column wider takes the room from the
  others, as far as their minimums allow, and the widths you see are
  what the layout keeps, so a narrower window shrinks them all alike.
  Only when even the minimums do not fit does the table scroll, and then
  a column you gave a width keeps it.
- **Scroll horizontally** keeps every column at the width you gave it, or
  its natural width, and scrolls the table sideways when they do not
  fit.

While the table scrolls sideways its first column stays in view.

#### Saving

The built-in columns are not changed in place: a change to them (a width
dragged, a column shown, hidden or moved, the fit or the fill) makes an
unsaved layout, and the browser keeps nothing. While the columns on
screen differ from the layout, the **Columns** button carries a dot and
a **Save** button appears beside it: on your own layout it writes the
changes into it; on the built-in columns, or a layout someone else
shared, it reads **Save as…** and opens the dialog at **Save as new**.

In the dialog every change shows on the table at once. **Use** keeps
what is on screen (still unsaved until you save it); **Cancel**, the
close button and Escape take back what changed since
the dialog opened, or since a save in it. **Save as new** stores the
columns and widths on screen as a named layout (up to 255 characters),
which **Share with all users in this tenant** makes available to every
member (with the `multi_tenant` feature, as for saved searches).
**Layout** picks between **Built-in columns** and the layouts you saved
and those others shared; a shared layout you did not create can be used
and changed on screen, and saved only as a new layout. On your own
layout, **Save to** writes the changes into it, **Discard changes** goes
back to it and **Delete** removes it after a confirmation. **Use as my
default** makes the layout on screen the one the Search page opens with
for you in this tenant; on the built-in columns it goes back to them.

Each traffic type has its own columns, so a layout belongs to the type it
was saved on: the dialog lists only that type's layouts, and you have a
default per type.

## Advanced search

[Advanced search](app:/search?search_tab=advanced) builds a condition
tree instead of a flat form. The root group holds conditions and nested
groups; each group has an **AND** / **OR** combinator and a **NOT**
toggle that negates the whole group.
**+ Add Condition** (URL contains, until you change it) and **+ Add
Group** extend a group, conditions can be dragged between groups and
reordered within one, and the checkbox on a condition or a nested group
switches it off without removing it: it stays in the tree, dimmed, and
is ignored. A search has at most 100 conditions in all its groups, the
switched-off ones included.

| Field                                   | Operators and value                                  |
|-----------------------------------------|------------------------------------------------------|
| **URL**                                 | contains and does not contain match the path before the first `?`; equals and not equals compare the whole stored URL |
| **Forwarded URL**, **Forwarded Host**   | where a pipeline sent the request ([**Forwarded To**](recording.md#exchange-detail)) and the `Host` it sent: **Forwarded URL** takes the operators of **URL**, **Forwarded Host** contains, does not contain, equals, not equals. An exchange no pipeline moved has neither, so does not contain and not equals keep it |
| **Client IP**                           | contains, does not contain, equals, not equals       |
| **Client**                              | contains, does not contain, equals, not equals — the name the client had when it called, or its key (`client:<client id>`, or `subject:<issuer id>:<subject>` for a token subject mapped to no client). A request that did not sign in has neither, so does not contain and not equals keep it |
| **Usage Plan**, **Usage Plan ID**       | contains, does not contain, equals, not equals — the [usage plan](usage-plans.md) the request was counted against, by its current name or its id. A plan deleted since matches no name, only its id. A request counted against no plan has neither, so does not contain and not equals keep it |
| **Exchange ID**                         | contains, does not contain, equals, not equals       |
| **Connection ID**                       | contains, does not contain, equals, not equals — matches the inbound OR the outbound connection, the way simple search's **Connection ID** box does. Does not contain and not equals keep the exchanges that have no id on that side |
| **Method**                              | equals, not equals, in, not in — GET, POST, PUT, PATCH, DELETE, HEAD or OPTIONS (CONNECT only in simple search); in and not in pick several |
| **Status Code**                         | equals, not equals, greater/less than (or equal), in, not in — in and not in take a comma-separated list |
| **Headers**, **Query Parameters**       | contains and does not contain search the text of the request and response headers, or the query string; equals and not equals take a **Key** and a **Value**: both for an exact pair (header names case-insensitive), the key alone for presence, the value alone for a substring anywhere |
| **Request Body**, **Response Body**     | contains, does not contain, over bodies stored inline |
| **Response Time (ms)**, **Request Body Size**, **Response Body Size** | equals, not equals, greater/less than (or equal). Response time is in milliseconds, whole or fractional (1.5 is 1500 microseconds), and is compared against the stored microsecond value; sizes are whole bytes |
| **Pipeline Time (ms)**, **Pipeline Match Time (ms)**, **Pipeline Execution Time (ms)** | equals, not equals, greater/less than (or equal), in milliseconds like **Response Time**; most values are under a millisecond, so a fraction (0.5) is the usual threshold. Pipeline time is the number the **Pipelines** badge shows: match and execution without the outbound part, the time Request steps spent waiting on calls outside the proxy, so a slow called service does not make a pipeline look slow; 0 when no pipeline applied. Match is host check, lookup and matching, and covers an exchange no pipeline applied to as well; execution is the request and response phases of the applied pipelines, held bodies included, and is 0 when none applied. An exchange recorded with pipelines before the proxy recorded where their time went has the engine's whole request-head time as its match and no execution time, so no execution condition matches it |
| **Pipeline Request Time (ms)**, **Pipeline Response Time (ms)**, **Pipeline Outbound Time (ms)** | equals, not equals, greater/less than (or equal), in milliseconds like **Pipeline Time**. Request and response are the two halves of the execution time, each with its held body; outbound is the part of them the steps spent waiting on calls outside the proxy (Request steps). Each is 0 when no pipeline applied. An exchange recorded with pipelines before the proxy recorded that part has none, so no condition on it matches |
| **Pipeline Reductions**                | equals, not equals, greater/less than (or equal) — the reductions (the BEAM's work counter, not a time) the applied pipelines' steps spent, every phase's and called pipelines' included. 0 when no pipeline applied. An exchange recorded with pipelines before the proxy counted them has none, so no condition on it matches |
| **Pipeline Engine Time (ms)**, **Test Matching Time (ms)** | equals, not equals, greater/less than (or equal), in milliseconds. Engine time is the pipeline engine's whole evaluation of the request head; test matching time is the test decision window, and an exchange whose request never reached test matching has none |
| **Pipeline Evaluation Mode**, **Test Matching Mode** | equals, not equals, in, not in — how pipelines were evaluated (`compiled`, `interpreted`, `interpreted_cached`, `no_host_pipelines`, or `no_host_rules` on older rows) and how the test decision was answered (`compiled`, `interpreted`, `no_host_tests`, `skipped`). Not equals and not in keep the exchanges that have no mode |
| **Answered By**, **Upstream**, **On Error**, **Test Kind** | equals, not equals — who answered instead of the upstream (Pipeline, Cache), what happened to the upstream (Called, Not called, Failed, Replaced), whether a pipeline's On error ran (Answered, Ran) and which test ran (`mock`, `spy`). An exchange with no value has none of the words, so not equals keeps it |
| **HTTP/2 Stream ID**                    | equals, not equals, greater/less than (or equal)     |
| **Test ID**, **Test Execution ID**, **Inbound Connection ID**, **Outbound Connection ID** | contains, does not contain, equals, not equals — the mock or spy that ran, its execution record, and the connection on each side. The negative operators keep the exchanges that have no id |
| **Client Protocol**, **Upstream Protocol** | equals, not equals, in, not in                    |
| **Test Result**                         | equals, not equals, in, not in — success, failure or error of any execution recorded for the exchange, spy or mock |
| **Test Executed**, **Pipelines Applied**    | equals true or false — derived from the exchange's test and applied pipelines, not stored separately: **Test Executed** is true when a mock or spy ran for it, **Pipelines Applied** when at least one pipeline did |
| **Outcome**                             | equals, not equals, in, not in — Completed, Client aborted, Upstream aborted, Proxy refused or Proxy error; **Completed** is an exchange with no termination, which every exchange recorded before outcomes were tracked also reads as. Not equals and not in keep the completed exchanges |
| **Outcome Phase**, **Outcome Reason**   | equals, not equals, in, not in — where a terminated exchange ended (Request body, Awaiting response head, Response body) and the bounded reason the exchange row shows. A completed exchange has neither, so not equals and not in keep it |
| **Direction**                           | equals or not equals Forward or Reverse              |
| **Trailers**                            | the same operators and key/value rules as **Headers**, over the request and response trailer sections instead of the headers; a **Headers** condition never sees a trailer |
| **Dropped Headers**                     | the same operators and key/value rules as **Headers**, over the forwarding headers a reverse site with **Forward headers** on dropped from the client's request (`X-Original-URL`, `X-Forwarded-Prefix` and the like). The key alone finds every client that sent one. A **Headers** condition here reads the headers as recorded and never sees a dropped one |
| **Time To First Byte (ms)**, **Retry Count**, **Response Delivered Bytes**, **Response Advertised Bytes** | equals, not equals, greater/less than (or equal). Time to first byte is in milliseconds like **Response Time**; delivered is what reached the client, advertised is the declared `Content-Length` |
| **Test Assertion Failed**, **Protocol Negotiated**, **HTTP/2 Multiplexed** | equals true or false                 |
| **Reverse Site ID**                     | contains, does not contain, equals, not equals — the reverse-proxy site an exchange came through. The negative operators keep forward exchanges, which have no site |
| **Secret Written To**                   | equals, not equals — a part of the exchange a pipeline step wrote a secret into (URL, Request headers, Request body, Response headers, Response body, Variables), or Any part. An exchange no step wrote a secret into, and one recorded before the proxy noted it, has none, so not equals keeps it |
| **Called By (Exchange ID)**             | equals, not equals — one full exchange id: the calls that exchange's pipeline made ([calls a pipeline made](recording.md#calls-a-pipeline-made)). A value that is not a full id matches nothing; not equals keeps the exchanges no pipeline made |
| **Trace ID**                            | equals, not equals — one trace: 32 hexadecimal digits, the id with dashes, or a whole `traceparent` value. Equals finds every exchange of the trace, the one that started it included ([traces](recording.md#traces)); a value that is none of the three matches nothing |
| **Correlation ID**                      | equals, not equals — the whole value of the tenant's correlation header, in the case it was sent ([correlation IDs](recording.md#correlation-ids)). Not equals keeps the exchanges that have none. Where that header is masked for you, neither finds anything |
| **Simulation Run ID**                   | equals, not equals — the exchanges of one run of a simulation. Offered while a tenant admin has [**Simulator**](tenant-settings.md) on |
| **ALPN Protocol**, **Auth Method**, **Auth IP** | contains, does not contain, equals, not equals — the negotiated ALPN token (`h2`, `http/1.1`), how the client authenticated (on the forward port `basic`, `ip`, `both`, `cert` and its combinations such as `cert+basic`; at a reverse site the sign-in method, such as `api_key` or `jwt`, or `reverse_site` for a client that did not sign in) and the address that IP authentication matched. The negative operators keep exchanges that have no value |
| **Load Test Run ID**, **Load Test Scenario** | contains, does not contain, equals, not equals  |
| **Load Test Protocol**, **Load Test Size** | equals, not equals, in, not in — the protocols and sizes the load-test runner uses |
| **Load Test Door**, **Load Test Pipeline**, **Load Test Pipeline Mode** | equals, not equals, in, not in — the door (forward or reverse), pipeline profile and evaluation mode (interpreted or compiled) of a load run that went through pipelines. Not equals and not in keep traffic that carries no such tag |

Inside a **contains** or **does not contain** value a `|` separates
alternatives, as it does in the simple form: `login|logout` matches a
row holding either. A negated bar value (**does not contain**, or
**contains** under the row's **NOT**) excludes the rows where the field
is empty, which a single-term negation keeps.

The **Time Range** sits above the tree and applies to the whole query.
**Clear** empties the tree; **Search** runs it, as the same chunked scan
simple search uses.

**Cmd+Enter** (**Ctrl+Enter** on Windows and Linux) runs the search in
both modes, with the filter panel open or collapsed and with a filter
field focused.

### Finding one load test's traffic

The load-test runner stamps every request it makes with the run it
belongs to and the shape of the scenario that made it, as
`x-load-test-run-id`, `x-load-test-protocol`, `x-load-test-size` and
`x-load-test-scenario` request headers. A run that goes through
pipelines also sends `x-load-test-door`, `x-load-test-pipeline-profile`
and `x-load-test-pipeline-mode`. The **Load Test** fields match those
headers, so a run id copied out of an exchange's headers —
or out of a runner log — finds the rest of that run's traffic without
typing a header name.

Scenarios 1–5 send their name (`Light load` through `Overload`), which
is why **Load Test Scenario** offers contains as well as equals. Warmup
rounds (`-w`) send `warmup` as their scenario, with the run's protocol,
size and pipeline values, so **Load Test Scenario** equals `warmup`
finds a run's warmup traffic and not equals `warmup` leaves it out. Size
was sent as `x-load-test-payload` before it was renamed; **Load Test
Size** matches both spellings, so older runs stay findable.

### Per-client usage

Every exchange records who called, when the client signed in: at a
[reverse site](reverse-proxy.md#asking-clients-to-sign-in) with an API key,
a token or a client certificate, or at the forward proxy port as a
[client](members-and-clients.md#clients). It keeps the client's **key**
(`client:<client id>`, or `subject:<issuer id>:<subject>` for a token
subject mapped to no client), the **name** the client had then (the
client's display name, or the token's subject) and the [usage
plan](usage-plans.md) the request was counted against. The name stays on
the exchange after the client is renamed or deleted. A client that
did not sign in has no key or name, only its **Client IP**, and still
carries the anonymous plan of a site that counted it.

To see one client's traffic, type its name or key into simple search's
**Client** box; its graphs then count that client's requests, statuses
and response times. To compare clients, switch to **Tree** and add the
**client** level (or **plan**, to group by usage plan): each group counts
its exchanges and its responses of 400 and up. A client refused for its
rate or quota is recorded with its name and plan as well, so **Outcome
Reason** `rate_limited` or `quota_exceeded` and the **client** level
together show who hit their limits. Exchanges recorded before the proxy
kept the client have none. What a client has used of its quota today
and this month is a different number, counted per site: see [seeing and
resetting a client's usage](usage-plans.md#seeing-and-resetting-a-clients-usage).
The pipeline executions of an exchange carry the same client and plan, so
the [Pipeline Executions](#pipeline-executions) type filters and groups by
them too.

An expanded exchange shows them under **Client**, after **Auth IP**:
**Client** (the name, else the reference), **Client ref** with a copy button,
and **Usage Plan**, by the plan's current name, or **(deleted plan)**
for one deleted since (**(plan unavailable)** when the name could not be
read). An expanded execution shows the same rows in its
**Client** group, and the Pipelines page's **Executions** tab has a
**Client** column. In advanced mode **Client** and **Usage Plan** have
the magnifier buttons of [building conditions from a
row](#building-conditions-from-a-row).

### Building conditions from a row

In advanced mode every expanded row grows a pair of magnifier buttons
next to its **URL**, **Method**, **Client IP**, **Client**, **Usage Plan** and **Status**, next to each request header and query parameter, and on the
bodies. **+** appends a condition for that value to the root group and
**−** appends its negation; neither runs the search, so several can be
collected before pressing **Search**. URL and the bodies add a contains
condition (the URL one on the path, which is what the row displays), the
rest add equals.

### Saved searches

**Save** stores the current tree under a name (up to 255 characters) and
an optional description (up to 1,000); the time range is not part of it.
Once a saved search is loaded and then edited, the header shows its name
with *(modified)* and the button reads **Update**, which overwrites it.
**Clear** empties the tree but stays attached to the loaded search;
**New** empties it and detaches. **Load** lists your own saved searches
for the tenant plus those other members shared, each with a **Shared**
badge, its description and when it was last updated; loading one runs it
at once and resets the sort. The trash icon deletes a search after a
confirmation, and only its creator can delete or update it: a shared
search you did not create loads but cannot be changed. **Share with all
users in this tenant** on the save dialog needs the `multi_tenant`
feature. A saved search belongs to the tenant it was saved in.

With a [table layout](#table-layouts) on screen, the save dialog offers
**Open with the table layout "…"**, ticked: loading the search then
selects that layout. The search links the layout rather than copying it,
so a later change to the layout shows in the search. Updating a search
that links a layout while the built-in columns are on screen offers **Keep
opening with its table layout**, ticked; untick it to unlink. A viewer who cannot
read the layout (a personal one, or one that was deleted) keeps their own
columns.

An assistant connected over MCP can list, save, change, delete and run
the same saved searches ([saving a search](mcp.md#saving-a-search)); what
it saves appears under **Load** like any other.

### The timeline

The chart above the filters plots the current query over the selected
range in buckets sized from the range (one second up to a minute, ten
seconds up to ten minutes, one minute under two hours, ten minutes under
twelve hours, an hour under two days, four hours under fourteen days, a
day beyond; the chip names it) and picks the graph from
**Requests**, **Status Codes** (2xx to 5xx as separate series),
**Response Time** (average, P95 and max) and **Body Size** (average and
maximum request and response). The legend entries toggle their series.
Changing the graph does not rerun the search, and a graph you have
already looked at for this search is redrawn from what it loaded rather
than counted again; so is the chart when you expand it after collapsing
it.

### Zooming into a time range

Drag across the chart to
zoom: the selection becomes a custom **From Date** / **To Date** range,
written to the minute, in the filters and the URL, and the search runs
again for it at once. After a zoom, **Zoom out** appears under the chart
and puts back the range the zoom left, one zoom at a time, searching it
again the same way. Setting the range any other way (**Time Range**, the
date fields, the back button) forgets those steps; **Clear** keeps the
range, so it keeps them too. The chart can be collapsed, and its state
is kept in the URL; collapsed, it no longer counts rows (collapsing
stops a count that has not finished), so the status
shows *of M* only once the scan has reached the end of the range, and
column sorting rests on the scan and the time range alone (see
[The table](#the-table)).

## Tree view

**Tree** groups the current page of results in memory. It loads up to
1,000 rows per page instead of 20 so that grouping is meaningful, and
organises them by the keys shown as pills under **Organize by**: by
default **host** then **path**, or the Search **Default Organize By** on
the tenant's [**Tree views**](tenant-settings.md#tree-views) card;
**url**, **method**, **status**, **client** and **plan** can be
added with **+ Add level**, removed with the pill's cross, and reordered
by dragging when there is more than one. Removing every key gives a flat
list. Hosts are lower-cased and an exchange without one files under
**(no host)**. **Sort page by** orders the rows inside the groups by
**Time** (newest first by default), **Host**, **Path**, **URL**,
**Method**, **Status**, **Pipeline match** or **Pipeline execution**
(ascending by default).

A group row shows the key and its value, then under **Errors** how many
responses were 400 and up, and under **Exchanges** the total; a last-level group with a single exchange
is drawn as the row itself. A row shows the timestamp, method, status,
URL without its query string and response time, and expands into the
same detail view as the table, fetched again each time it is opened.
The chevron expands a group one level; when the group's only child is a
level with no value, such as **(no host)** or **(unknown)**, that level
opens with it, down to the first real choice, and a lone row at the
end opens too. Holding Alt (Option on a Mac)
while clicking a group collapses everything open beneath it and leaves
the group itself open; if nothing beneath is open, the same click
expands one more level. On a row it collapses that row and its
siblings. **Collapse all**, shown while anything is expanded, closes the
whole tree. Grouping happens over the loaded page only, so a host with
exchanges on several pages appears on each of them, and switching
between **Table** and **Tree** reloads at the other page size and drops
the other view's expansion.

## Opening one exchange

**View Exchange** on a pipeline execution or a test execution opens
[Search](app:/search) with that exchange's id filled in and a **Custom
Range** of one hour either side of the exchange's own timestamp, and
runs it on arrival, so the preset range cannot hide an older exchange.
**Clear** drops that range together with the id.

## Sharing a search

Everything that defines the view is in the page URL, so copying the
address bar reproduces it for another member of the tenant:

| In the URL                          | What it carries                                           |
|-------------------------------------|-----------------------------------------------------------|
| `search_type`                       | `websocket_sessions`, `websocket_messages`, `inbound_connections`, `outbound_connections`, `ssl_errors` or `pipeline_executions`; omitted for HTTP |
| `search_tab`                        | `simple` or `advanced`                                    |
| the simple filters                  | Each field as its own parameter, e.g. `url=`, `status=`, `methods[]=` |
| `advanced_query`                    | The whole condition tree, encoded as Base64 JSON          |
| `time_range`, `date_from`, `date_to`| The range, including a range set by zooming the timeline  |
| `exchange_id`, `session_id`, `message_id`, `connection_id`, `error_id`, `execution_id` | One exchange, WebSocket session, WebSocket message, connection, SSL error or pipeline execution, with its derived one-hour range; `exchange_id` also selects the HTTP type |
| `tenant_id`                         | The tenant; a member who opens the link is switched to it |
| `search_view`, `search_group_by`, `search_tree_sort`, `search_tree_dir` | Table or tree, the grouping keys (`none` for a flat list) and the sort |
| `search_expanded`, `search_tree_expanded`, `search_tree_exchanges` | Which rows and groups are open: the first fifty of each, as the last twelve characters of their ids |
| `search_sort`, `search_dir`         | The table sort, omitted at the default                    |
| `table_layout`                      | The [table layout](#table-layouts)'s id, or `default` for the built-in columns; omitted when it is your default. A reader who cannot read the layout gets the built-in columns; unsaved changes are not in the URL |
| `timeline_graph`, `timeline_collapsed`, `search_filters_collapsed`, `details_collapsed` | Chart and panel state |

### Keeping a search open

**Open in Workbench** above the results opens the search, with the rows
found, as a [Workbench tab](workbench.md#search-tabs): you can move to
another page, or open a row beside the results, without losing them.

### Linking to one exchange

To point a colleague at a single exchange, expand it on the monitor or
in search, copy its **Exchange ID** from **Request Summary** and send
`/search?exchange_id=<id>`. The link opens search with the id filled in
and a range of one hour either side of the exchange, so it keeps working
after the exchange has left the monitor's live list, for as long as
[retention](storage-and-retention.md#retention-policies) keeps the row.
Add `&tenant_id=<tenant id>` when the reader may be working in another
tenant.

Opening a shared link runs the search it describes, subject to the
viewer's own access, so masked values stay masked. For a query you will
run again, a [saved search](#saved-searches) is shorter than a link and
can be shared with the whole tenant.

Scripts can search too: the MCP tool `search_http_proxy_logs` takes the
text, method, status, size, response-time and date filters of simple
search, and `get_http_traffic_timeline` counts what the same filters
match, in total and per time bucket, as the timeline does (every match in
the range, where a search stops at its limit). Exchanges are readable
through the JSON:API — see
[the MCP tools reference](reference-mcp-tools.md) and
[the JSON:API reference](reference-json-api.md).
