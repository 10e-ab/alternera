---
title: Replaying an exchange
section: Traffic control
order: 14
summary: Send a recorded request again, as it was, edited or prepared by a pipeline, and save it to send later.
verified: "0.9.0"
---

Replay sends a recorded request again, as it was or edited, through the
proxy (so pipelines, mocks and recording apply) or straight to the
upstream. After this page you can replay an exchange or a pipeline's
request, edit what goes out or have a pipeline prepare it, save the
request to send again later, and read what came back.

## Replaying an exchange

Every HTTP exchange in the [monitor](recording.md#the-http-tab) and in
[search](search.md#simple-search) has an **Actions** menu with
**Replay**; WebSocket upgrades and CONNECT tunnels do not offer it. A
pipeline's pages offer it on the requests that pipeline ran on
([replaying from a pipeline](#replaying-from-a-pipeline)).

Replaying needs the `developer` or `tenant_admin` role, as creating a
mock does: a replay sends recorded credentials, runs the tenant's
pipelines, mocks and spies, and can create or delete tests, so a
`log_viewer` gets no **Replay** item. The role is checked again on every
**Send**; someone who has lost it is refused and nothing is sent.

Replay opens as a [Workbench](workbench.md) tab
named after the method and path, with the recorded request on the left
and an empty response panel on the right. Switching tabs or minimising
the Workbench keeps your edits and the response, and a send still
running finishes there. Reloading the page reopens the request as
recorded; **Close** closes the tab and drops the edits.

**Send** also goes with Cmd+Enter on a Mac and Ctrl+Enter on Windows and
Linux, from anywhere in the Replay (the button's tooltip names the keys),
and does nothing while a send is running or the URL is empty. Before the
first send, the send icon in the empty **Response** column sends too.

### Replaying from a pipeline

The [flow's Executions](pipelines.md#executions-in-the-flow) offer
**Replay this request…** in the **Execution** panel and a send icon on
the selected row. **Send request** in the flow's heading, in every
layout, sends the picked execution while the Executions tab is shown,
and on any other tab, or with nothing picked, opens a chooser with two
tabs: **Recent**, the connected exchange and the five newest executions
of the last day, and **Examples**, the pipeline's
[examples](#trying-an-example); **New request** and **All executions**
are below both. It opens on Recent, or on Examples when nothing is
recorded and the pipeline has examples. In the [pipelines
list](app:/pipelines) a row's send icon, or **Send a request…** in the
table's **Actions** menu, opens the same chooser. A private pipeline
offers none of these, since no request reaches it, and neither does an
exchange that is no longer stored, except the connected one while the
pipeline keeps its copy.

It is the same screen, with the pipeline named above the request. A
warning says what the send does: a method other than GET, HEAD or
OPTIONS **reaches the real upstream**, and so does everything a draft
calls.

**Run** picks what the request goes through:

- **Live pipeline**: what is live now. A reverse site's exchange runs in
  its site's environment.
- **Last saved version**: every pipeline as last saved, released or not
  ([Saved](variables-and-auth-profiles.md#saved-and-live)).
- **Unsaved changes**, while there are any: the pipeline with its open
  draft's changes as they are when you send, and the live pipelines around
  it. Nothing is saved. A draft with errors, or one that switches the
  pipeline off or makes it private, is refused with the reason and
  nothing is sent.
- **Draft in request**, one for each open request that holds a draft of
  the pipeline, or of a pipeline it calls, at any depth: the request's
  drafts as last saved. The line under Run names them. A pipeline the
  request has no draft of runs as it is live. On the draft's own page it is
  **This draft**, and the one Run starts on. A draft that switches the
  pipeline off or makes it private is refused with the reason, and so is a
  send when the request's drafts changed since you looked. The request's
  drafts of pipelines that may run around this one are named
  too, since they run when the request goes through them. For a new request
  to a reverse site, the site in the URL decides what is live, and so which
  drafts a send can reach. A pipeline whose
  name a script puts together while it runs can't be found in advance, so a
  request that drafts only that one is not listed.
- **Environments**: any other of the tenant's
  [environments](variables-and-auth-profiles.md#environments) that runs on
  this installation, where licensing covers them.

On the pipeline's own pages Run starts on the environment the exchange
ran in, else on the live pipeline. Opened with **Send through** it starts on
the live pipeline, or on the request's drafts from a draft
([Private pipelines](pipelines.md#private-pipelines)). A token the request fetches for an
auth profile is that environment's. A send through a draft is always
recorded. A direct send runs no pipeline, so it has no Run. A pipeline
that was never saved has to be saved once first; saved switched off, it
can be tried with the unsaved change that switches it on.

An exchange replayed from the monitor has **Environment** in place of
Run, beside **Record this replay**: **None** (Live) or one of the
environments, starting on the one the exchange ran in; a reverse site's
exchange goes back in through its site, which decides.

An exchange that ran a [draft](work.md#calling-a-draft-from-outside) has
**Run** as well. It starts on that draft, in the environment the exchange
ran in, and no token is needed; pick **What is live** to compare. When a
draft that ran was made live or discarded, or its request is closed, the
tab says that the draft is gone and what runs instead. A call that was refused for its Alternera-Draft header is replayed
without the header, and the tab says what it runs. Its body was not
recorded: write it again under **Body**, or clear it, before you send. A
pipeline that prepares the request does not write it for you.

After a recorded send through the proxy the **Response** column says
what the pipeline did. Either a **Pipeline** section shows its revision,
its time and its steps under the chevron, with **Show on the flow** to
pick the replay on Executions and the diagram (the Replay tab stays open
to send again); or it says the pipeline did not run on the request (an
edited path or host can stop it matching), naming any pipeline that ran
instead; or it says the run was not found yet, with a link to the
pipeline's Executions. When more than one pipeline ran, **Pipelines that
ran** lists them, each under the one that called it, marked **Draft** or
with what else ran: **Live**, **Last saved** or **Live in** an environment.
What an Async step starts runs on its own and is not in the list. The new execution carries a **replay** badge, and
its panel says **Replay of** the time of the exchange it repeats, as a
link while the list offers that exchange.

#### From the stored copy

A pipeline keeps a copy of the exchange it is connected to. Once the
exchange is gone, the same entries open from the copy, and the
pipeline's name is followed by **from the stored copy of** the time it
was taken. The replay goes as HTTP/1.1, and its execution still says
which exchange it repeats.

The copy holds what was recorded, so redacted values are not real:

- A header or query param holding `[REDACTED]` starts unchecked, with a
  note; type a value to send it. With **Re-authorize** on, the auth
  profile supplies `Authorization`. A send that would still carry
  `[REDACTED]` is refused.
- A body the copy cut at 64 KB, a body with `[REDACTED]` in it, or a
  body the copy has no text of cannot go as recorded. A warning on the
  **Body** tab says which, and **Send** is refused until you edit the
  body or use **Clear body**. A body locked by masking can only be
  cleared.

#### A new request

**New request**, in the list a send icon or the flow's **Send request**
opens, opens a tab named **New request** and the pipeline, with no
headers and no body. The method is the first one the pipeline's method
condition allows, else GET. The URL has the pipeline's host and the path
of its path condition, over https except at a reverse site with no
certificate, which takes only http; a reverse site's pipeline sends
through the site. A wildcard host leaves `<host>` in the URL and a path
template its `{id}`, and **Send** is refused until they are filled in.
What the pipeline did shows as for a replay, without **Replay of**.

### Trying an example

**Try** on an [API example](api-definitions.md#examples) opens a tab
named **Try** and the example's operation and key, with the example's
request filled in: the operation's method, the base path and the path
with the example's path values, its query, headers and cookies (as one
`Cookie` header) and its body, the body's media type as `Content-Type`.
A required parameter the example leaves out takes the parameter's
`example`, else its schema's first `examples` entry, else its `default`.
A box above the request names the example, its summary and anything
left for you to fill in: a required parameter with no value (its
`{name}` stays in the URL), a style Try does not write, a body
given only as an external URL, which the proxy does not fetch. Try
writes a value in its parameter's style: a list in OpenAPI's default
style, or in a query `pipeDelimited` or `spaceDelimited`, and an object
in `simple`, `form` or, in a query, `deepObject` (`filter[size]=3`); an
object inside an object, or another style, is left for you.

From the definition's Examples or Drift tab, or the example's own tab,
the host is the definition's first host without a wildcard; with none,
`<host>` stays in the URL. From a pipeline (the **Examples** tab of the
chooser a send icon in the [pipelines list](app:/pipelines) or the
flow's **Send request** opens, or an operation's examples pill in the
flow's **API** section; the tab holds the first twenty examples of the
operations the pipeline implements or wraps, each operation's in the
order set for them, and its link to the rest opens the definition's row
on the APIs tab) the host and scheme are the pipeline's, as for a new
request, and what the pipeline did shows as for a replay. **Send** is
refused while `<host>` or a `{name}` is in the URL. Nothing of the
example is masked: you wrote it.

A box named **Expected** lists the responses the example expects, each
as its status and media type. After **Send** it checks what came back
against them, each check in words:

- **As expected** or **Not expected**: the status is one the example
  lists (an exact status, else a range such as `4XX`, else `default`),
  the content type is that response's media type, and the body fits the
  operation's schema for that status (a misfit names how many places and
  the first).
- **Note**: whether the body is the example's value, and if not, the
  first few places it differs. A live answer rarely repeats an example
  word for word, so this is never a failure.

### What you can edit

- The method and the URL.
- **Send via**: **Through proxy** (the default) or **Direct to
  upstream**. An exchange that came in by a reverse site offers
  **Through the reverse site** in place of **Through proxy**.
- **Record this replay**: in proxy mode, whether the replay is stored as
  a new exchange. A reverse site's exchange has no such box; the
  tenant's recording decides.
- Query parameters, headers and the body, on three tabs. Each parameter
  and header row can be disabled or removed; **Add query param** and
  **Add header** append a row. **Find in body** over the body marks
  every match of what you type (any case; **Enter** and
  **Shift**+**Enter** step through them). A header's name field suggests the
  proxy's own `alternera-test-*` headers, such as
  `alternera-test-id` to address a mock or spy, then the common
  request headers, each with a line saying what it is.
- When an [auth profile](variables-and-auth-profiles.md#auth-profiles)
  matches the host, the screen names it and
  offers **Re-authorize before sending (replaces recorded Authorization
  header)**, on by default: it fetches a token and writes it over the
  recorded credential. Once unticked the box stays unticked while you
  edit the URL; a URL whose host no profile matches removes the option.
  The token is fetched in the environment the replay runs in, so
  `{{VARS}}` in the profile resolve from that environment's
  [variables](variables-and-auth-profiles.md#variables) before the
  global ones.

### Preparing the request with a pipeline

This and [saving a request](#saving-a-request) are there once a tenant
admin has turned on **Simulator** under the tenant's
[Features](tenant-settings.md#features); it is off from the start.

Some requests cannot be sent twice as they are: the upstream refuses an
order number it has seen, or the recorded token has expired. Above the
request, choose how it is sent:

- **As recorded** (the default): the request in the form, the same every
  time. It starts as the request the client sent, before any pipeline
  changed it.
- **Prepared by a pipeline**: a [private
  pipeline](pipelines.md#private-pipelines) you pick runs on the request
  just before each send, and what comes out is sent. What its steps
  leave alone is sent as recorded.

The pipeline is an ordinary one, built in the pipeline editor; **New
pipeline** opens an empty one, to be switched to private there, and
**Open in the pipeline editor** the one you picked. Everything
before its Continue runs, and with no Continue its own Implementation
steps too. After does not run here; it does in a
[simulation's run](simulations.md#requests-that-depend-on-each-other). It runs as last saved, with the
variables and stores of the environment the replay runs in; a direct
send runs in none, so only the global ones apply. For a value
that must be new every time, use a Script step with `uuid()` or a Store
step that increments a number.

Until there is a response, the right column shows **What will be sent**.
A preview uses nothing up: a counter shows its next number, and a step
that calls something outside is not run. **Refresh** runs it again after
you saved the pipeline. If the pipeline fails, or answers by itself,
nothing is sent and the column says why. The same goes for a body larger
than the [body inspection
cap](tenant-settings.md#body-inspection-cap), or the pipeline's own
[body limit](pipelines.md#body-size) if that is larger, when a step reads
or writes the body.

If an admin turns off Pipelines, a request set to be prepared is not
sent, and the screen says so. Choose **As recorded** to send it without
the pipeline.

A recording may hold `[REDACTED]` in place of a password or a token. The
screen lists those fields and says which ones the pipeline fills in. A
request that would still carry `[REDACTED]` in a header or the URL is
not sent. In the body it stops a saved request and a pipeline's copy;
any other recording is sent with it, so check the list first.

A secret variable the pipeline writes shows as its reference, such as
`{{secret.TOKEN}}`, here and in the recording; the upstream gets the
value. **Re-authorize** runs after the pipeline, so its token wins; if
the pipeline sent the request to a host the auth profile does not match,
nothing is sent.

While the tenant masks recorded values, only someone who [may see
them](recording.md#who-sees-the-recorded-values) can prepare a request
with a pipeline, since a step could copy a masked value to where it is
shown.

### Saving a request

**Save request** keeps the request under a name, with its edits, how it
is sent and its pipeline, so that you can send it again by hand. A query
parameter you switched off is not kept. It is
listed on the [**Saved requests**](app:/tests?tests_tab=saved_requests) tab
of the Tests page, and opens in Replay from there. **Save changes**
saves later edits.

A saved request is a copy: it stays when the recording is cleaned away,
and keeps the credentials the recording held, encrypted, until you
delete it. They are masked on screen as in any replay. A body can be up
to 1 MiB.

### Replacing a masked value

Masked values stay masked. Whoever may see the recorded values
([who that is](recording.md#who-sees-the-recorded-values)) has an eye
button, **Show value**, on each masked header and query row, which turns
the row into an ordinary field, and one beside a locked body, which
shows and unlocks it; hiding the body again locks it and discards the
edits. The response shown after a send has the same buttons.

For everyone else a masked header or query value shows as the mask token
in a disabled field, and the replay sends the recorded value, which
never leaves the server. To send a fresh value instead (a current
session cookie, a new token), press the pencil button on a masked header
row ("Override — send a new value instead of the recorded one") and
type it; the same button discards the override. Query parameters have
no override.

Such a viewer's replay sends the recorded values only where they were
recorded for: the recorded scheme, host and port, on any path. Change
the host and **Send** is refused, naming the recorded host, until every
masked header is unchecked or overridden and every masked query
parameter is taken out of the URL; a body with masked content cannot be
sent elsewhere at all. Whoever may see the values replays anywhere.

A body that contains maskable content, a binary body, or a body over
1 MiB is read-only and sent as recorded; the screen says which. A
compressed request body is inflated for editing (up to 10 MiB) and
compressed again to match the `Content-Encoding` header being sent. A
request body the tenant's body limit truncated replays only the stored
part.

### What is sent

**Through proxy** loops the request back through the local proxy,
attributed to the exchange's tenant by a single-use internal token. It
is authenticated, processed by [pipelines](pipelines.md#how-pipelines-nest)
and [mocks and spies](mocks.md#mock-responses), and recorded if the box
is ticked. The replay uses the original inbound protocol (HTTP/1.1 or
HTTP/2), keeps header names in their recorded casing (the original wire
order is not recorded, so the order may differ), and keeps the recorded
`Host` and `User-Agent`. When you edit the host in the URL, `Host`
follows it (with the port, when not the scheme's default); a `Host` you
changed on the **Headers** tab stays as you set it. `Content-Length` is
recomputed; `Transfer-Encoding`, `Connection`, `Proxy-Authorization` and
the other hop-by-hop headers are dropped. `ALTERNERA-*` headers
are sent like any other, so an `ALTERNERA-TEST-ID` reaches the mock
or spy it names. The recorded headers that make the proxy act
(`ALTERNERA-TEST-CREATE`, `-TEST-UPDATE`, `-TEST-DELETE` and
`ALTERNERA-SCENARIO-EXECUTION-ID`) start unchecked: tick one to
send it.

A value a pipeline step sent from a
[secret variable](pipelines.md#tenant-variables-and-secrets) was
recorded as its reference (`Bearer {{secret.TOKEN}}`). A replay through
the proxy runs the pipeline again, and a step that sets that header or
field writes the reference afresh, which the proxy resolves on the way
to the upstream. A reference only the recorded text holds is sent as
that text, as a client's own `{{secret.NAME}}` is; a direct replay sends
every reference as text.

**Through the reverse site** sends a reverse site's exchange back in by
the reverse listener, as an ordinary client of the site, so the site's
pipelines run on it as on the original. The listener must be on; the
replay says so when it is not. The URL's host, and a `Host` header if
the replay has one, must name one of this tenant's sites: a replay
edited to another name is refused.

**Direct to upstream** sends straight to the origin: no pipelines,
mocks, spies or recording. The connection is verified with the tenant's
[SSL verification](certificates.md#ssl-verification) settings and
refused for
[private or loopback targets](blocked-upstream-addresses.md#which-addresses-are-refused).
A reverse site's exchange records the public URL, which leads back to
the proxy, so a direct replay goes to the upstream the site names,
keeping the path and query, as HTTP/1.1 with `Host` set by the site's
host header policy. A site that only answers has no upstream, and the
replay says so. A URL edited to a host that is not a site of this tenant
goes where it says.

### The result

**Send** turns into **Cancel** while the request runs, for up to two
minutes. The response panel then shows the status, the time taken, a
note (*recorded as a new exchange*, *replayed through the proxy — not
recorded* or *sent directly to upstream — not recorded*) and the
response **Headers** and body, masked and pretty-printed as in an
exchange view. A recorded replay appears in the
[monitor](app:/monitor?monitor_tab=http) as a new exchange. The panel
shows the first 100 KB of a text body and says "Preview truncated" under
it; a recorded replay's exchange holds the rest. A response
body over 32 MiB is not read to its end: the replay stops with an error
that says so. The same limit applies to an auth profile's token
response.

**Save as example** beside the response opens a new
[API example](api-definitions.md#save-as-example) of the operation the
request was for, filled in from the request as sent and its response.

Drag the line between **Request** and **Response** to change their
widths. **Headers**, **Body** and **Pipeline** each fold at their
chevron and share the column; drag between two open ones to move height
from one to the other. **Pipeline** starts folded. A double-click on a
line resets it. The layout is remembered in this browser for every
Replay.

### Reproducing a failing request with a change

1. Find the failing exchange in [Search](app:/search), by status, URL
   or time, and expand it.
2. **Actions → Replay**, leaving **Through proxy** and **Record this
   replay** at their defaults.
3. Change what you suspect: disable a header, edit the body, or replace
   an expired credential with the pencil button
   ([replacing a masked value](#replacing-a-masked-value)) or
   re-authorization.
4. **Send** and read the response beside the request.
5. The recorded replay is a new exchange at the top of the
   [monitor](app:/monitor?monitor_tab=http); expand it next to the
   original to compare, and replay the new exchange for the next
   attempt.
