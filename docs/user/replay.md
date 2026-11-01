---
title: Replaying an exchange
section: Traffic control
order: 13
summary: Send a recorded request again, edited or as it was, through the proxy or straight to the upstream.
verified: "0.1.0"
---

## Replaying an exchange

Every HTTP exchange in the [monitor](recording.md#the-http-tab) and in
[search](search.md#simple-search) has an **Actions** menu with
**Replay**. WebSocket upgrades and CONNECT tunnels cannot be replayed
and do not offer it. A pipeline's own pages offer it too, on the requests
that pipeline ran on: see [Replaying from a pipeline](#replaying-from-a-pipeline).

Replaying needs the `test_admin` or `tenant_admin` role, the same as
creating a mock. A replay sends recorded credentials, runs the tenant's
pipelines, mocks and spies, and can create or delete tests, so a
`log_viewer` gets no **Replay** item. The role is checked again on every
**Send**: someone who loses it while the request is open is refused, and
nothing is sent.

Replay opens as a tab in the [Workbench](getting-started.md#the-workbench), named after the
method and path, with the recorded request on the left and an empty response
panel on the right. Move to another tab or minimise the Workbench and it keeps
your edits and the response, and a send still running ends there. Reloading the
page reopens the request as it was recorded. **Close** closes the tab, and the
edits with it. With the Workbench off it opens as a dialog, the
**Replay Request** modal. A value a pipeline step sent from a
[secret variable](pipelines.md#tenant-variables-and-secrets) was
recorded as its reference (`Bearer {{secret.TOKEN}}`). A replay through
the proxy runs the pipeline again, and a step that sets that header or
field writes the reference afresh, which the proxy resolves as it writes
the request to the upstream. A reference only the recorded text holds is
sent as that text, as a client's own `{{secret.NAME}}` is; a replay
direct to the upstream sends every reference as text.

### Replaying from a pipeline

The [flow's Executions](pipelines.md#executions-in-the-flow) offer
**Replay this request…** in the **Execution** panel and a send icon on the
selected row; **Send request** in the flow's heading opens the picked
execution, else the connected exchange, else the last match. In the
[pipelines list](app:/pipelines) a row's send icon, or **Send a request…**
in the table's **Actions** menu, lists the connected exchange and the five
newest executions of the last day, with **New request** and **All
executions** under them. A private pipeline offers none of these: no request
reaches it. Nor does an exchange that is no longer stored, except the
connected one while the pipeline keeps its copy.

On a tenant with [release control](pipelines.md#releases), **Send as release
preview** beside **Record this replay** sends the request as
[preview traffic](pipelines.md#releases), with no token to make or paste. It
starts on when you come from a pipeline and off from anywhere else, and a
direct send cannot use it.

It is the same screen, with the pipeline named above the request (in the title
row of the dialog). A
warning says what the send does: a method other than GET, HEAD or OPTIONS
**reaches the real upstream**, the send runs the pipeline's saved revision,
and an open draft is not live, so Save it first or use Preview.

After a recorded send through the proxy the **Response** column says what
the pipeline did: a **Pipeline** section, with its revision, its time, its
steps under the chevron, and **Show on the flow**, which goes to Executions with the
replay picked and on the diagram, leaving the Replay tab open to send again; or that the pipeline did not run on the
request, since an edited path or host can stop it matching, naming any
pipeline that ran instead; or that the run was not found yet, with a link
to the pipeline's Executions.

The new execution carries a **replay** badge, and its panel says **Replay
of** the time of the exchange it repeats, a link while the list offers that
exchange.

#### From the stored copy

A pipeline keeps a copy of the exchange it is connected to. Once the exchange
is gone, the same offers open from the copy, and the pipeline's name is followed
by **from the stored copy of** the time it was taken. The replay goes as
HTTP/1.1, by the way the pipeline's host takes requests, and its execution
still says which exchange it repeats.

The copy holds what was recorded, so values that were redacted are not real:

- A header or query param holding `[REDACTED]` starts unchecked, with a note.
  Type a value to send it. With **Re-authorize** on, the auth profile supplies
  `Authorization`. A send that would still carry `[REDACTED]` is refused.
- A body the copy cut at 64 KB, a body with `[REDACTED]` in it and a body the
  copy has no text of cannot go as recorded. A warning on the **Body** tab
  says which, and **Send** is refused until you edit the body or use **Clear
  body**. A body locked by masking can only be cleared.

#### A new request

**New request** in the list, or **Send request** in the flow's heading when
nothing is recorded, opens a tab named **New request** and the pipeline, with no headers
and no body. The method is the first one the pipeline's method condition
allows, else GET. The URL has the pipeline's host and the path of its path
condition. It is https, except at a reverse site with no certificate, which
takes only http, and a reverse site's pipeline sends through the site. A
wildcard host leaves `<host>` in the URL, and a path template its `{id}`:
**Send** is refused until they are filled in. What the pipeline did shows as
for a replay; there is no **Replay of**, since nothing is repeated.

**Send** also goes with Cmd+Enter on a Mac and Ctrl+Enter on Windows and Linux,
from anywhere in the Replay. The button's tooltip names the keys. It
does what the button does: nothing while a send is running or the URL is empty.

### What you can edit

- The method and the URL.
- **Send via**: **Through proxy** (the default) or **Direct to
  upstream**. An exchange that came in by a reverse site offers **Through
  the reverse site** in place of **Through proxy**.
- **Record this replay** — in proxy mode, whether the replay is stored
  as a new exchange. A reverse site's exchange has no such box: the
  tenant's recording decides.
- Query parameters, headers and the body, on three tabs. Each parameter
  and header row can be disabled or removed, and **Add query param** and
  **Add header** append a new row. A header's name field suggests common
  request headers and the proxy's own `alternera-proxy-test-*` headers, such
  as `alternera-proxy-test-id` to address a mock or spy.
- When an [auth profile](variables-and-auth-profiles.md#auth-profiles)
  matches the host (gated by `auth_profiles`), the screen names it and offers **Re-authorize before
  sending (replaces recorded Authorization header)**, on by default; it
  fetches a token and writes it over the recorded credential. Once you
  untick the box it stays unticked while you go on editing the URL,
  instead of coming back on at the next match; a URL whose host no
  profile matches removes the option, and nothing is re-authorized. A replay has no environment, so
  `{{VARS}}` in the profile resolve from global
  [variables](variables-and-auth-profiles.md#variables) only.

### Replacing a masked value

Masked values stay masked. Whoever may see the recorded values
([who that is](recording.md#who-sees-the-recorded-values)) has an eye
button, **Show value**, on each masked header and query row, which
turns the row into an ordinary editable field, and one beside a locked
body, which shows the recorded body and unlocks it; hiding the body
again locks it and discards what was edited. The response shown after a
send has the same buttons on its masked headers and its body. Otherwise a header or query value the tenant masks is
shown as the mask token in a disabled field and the replay sends the
recorded value, which never leaves the server. To send a fresh value
instead — a current session cookie, a new token — press the pencil
button on a masked header row ("Override — send a new value instead of
the recorded one") and type it; the same button discards the override.
Query parameters have no override. For a viewer who may not see the
recorded values, the replay sends them only to where they were recorded
for: the recorded scheme, host and port, on any path. Change the host
and **Send** is refused, naming the recorded host, until every masked
header is unchecked or overridden and every masked query parameter is
taken out of the URL; a body with masked content cannot be sent
elsewhere at all. Whoever may see the values replays anywhere. A body that contains
maskable content, a binary body, or a body over 1 MiB is read-only and
sent as recorded; the screen says which. A compressed request body is
inflated for editing (up to 10 MiB) and compressed again to match the
`Content-Encoding` header actually being sent.

If the recorded request body was truncated by the tenant's body limit,
only the stored part can be replayed.

### What is sent

**Through proxy** loops the request back through the local proxy,
attributed to the exchange's tenant by a single-use internal token. It
is authenticated, processed by [pipelines](pipelines.md#how-pipelines-nest),
[mocks and spies](mocks.md#mock-responses), and recorded if the box is
ticked. The replay uses the original inbound protocol — HTTP/1.1 for an
HTTP/1.1 exchange, HTTP/2 for HTTP/2 — keeps header names in their
recorded casing (their original order on the wire is not recorded, so
the order may differ from the original request), and keeps the recorded `Host` and
`User-Agent`. When you edit the host in the URL, the `Host` header
follows it (with the port, when it is not the scheme's default), so the
request goes where the URL says; a `Host` you changed to something else
on the **Headers** tab stays as you set it. `Content-Length` is recomputed for the body you send;
`Transfer-Encoding`, `Connection`, `Proxy-Authorization` and the other
hop-by-hop headers are dropped. `ALTERNERA-PROXY-*` headers are sent like
any other, recorded or added, so a `ALTERNERA-PROXY-TEST-ID` reaches the
mock or spy it names. The recorded headers that make the proxy act —
`ALTERNERA-PROXY-TEST-CREATE`, `-TEST-UPDATE` and `-TEST-DELETE`, and the
scenario run id `ALTERNERA-PROXY-SCENARIO-EXECUTION-ID` — start
unchecked: tick one to send it.

**Through the reverse site** sends a reverse site's exchange back in by
the reverse listener, as an ordinary client of the site, so the site's
pipelines run on it as they did on the original. The listener must be on;
a replay says so when it is not.

**Direct to upstream** sends straight to the origin: no pipelines, mocks,
spies or recording. The connection is verified with the tenant's
[SSL verification](certificates.md#ssl-verification) settings and
refused for
[private or loopback targets](blocked-upstream-addresses.md#which-addresses-are-refused).

A reverse site's exchange records the public URL, which leads back to the
proxy, so **Direct to upstream** goes to the upstream the site names,
keeping the path and query. `Host` follows the site's host header policy
and the request goes as HTTP/1.1. A site that only answers has no upstream,
and the replay says so. A URL edited to a host that is not a site of this
tenant goes where it says.

### The result

**Send** turns into **Cancel** while the request runs; a replay can run for up to two
minutes and can be cancelled. The response panel then shows the status,
the time taken, a note — *recorded as a new exchange*, *replayed
through the proxy — not recorded* or *sent directly to upstream — not
recorded* — and the response **Headers** and body with the same
masking and pretty-printing as an exchange view. A recorded replay
appears in the [monitor](app:/monitor?monitor_tab=http) as a new
exchange. A response body over 32 MiB is not read to its end: the replay
stops with an error that says so. The same limit applies to the response
of a probe and of an auth profile's token request.

Drag the line between **Request** and **Response** to change their widths.
**Headers**, **Body** and **Pipeline** each fold at their chevron and
share the column: drag between two open ones to move the height from one to the
other. **Pipeline** starts folded to its header row; open it for the
steps. A double-click on a line sets it back. Your layout is remembered in this
browser, for every Replay.

### Reproducing a failing request with a change

1. Find the failing exchange in [Search](app:/search) — by status, URL
   or time — and expand it.
2. **Actions → Replay**, and leave **Through proxy** and **Record this
   replay** as they are; both are the default.
3. Change what you suspect: disable a header, edit the body, or replace
   an expired credential with the pencil button
   ([replacing a masked value](#replacing-a-masked-value)) or
   re-authorization.
4. **Send** and read the response beside the request.
5. The recorded replay is a new exchange at the top of the
   [monitor](app:/monitor?monitor_tab=http); expand it next to the
   original to compare the two, and repeat from the new exchange for
   the next attempt.
