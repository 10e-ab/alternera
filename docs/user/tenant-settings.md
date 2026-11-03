---
title: Tenant settings
section: Tenant administration
order: 30
summary: The tenant page, what each group of tenant settings controls, where it is edited, and how settings history works.
verified: "0.1.0"
---

A tenant's settings decide what the proxy records, which protocols it
speaks and how long data is kept. This page walks through the tenant
page and its settings groups; the field-by-field tables are on the
[settings reference](reference-settings.md).

## The tenant page

The [tenant page](app:/tenants/{tenant}), `/tenants/<id>`, is what the
navbar's **Admin** link opens. It opens for a member whose membership
carries the `tenant_admin` role and is not disabled; anyone else lands
on the monitor with "You don't have permission to access this tenant
page". An installation without the `multi_tenant` gate has one tenant,
and its admin account is that tenant's admin.

The header shows the name, an **Active** or **Disabled** pill, the
creation time in UTC and four counts: **Members** (every membership,
whatever its role), **Proxy Users**, **Requests** and **Tests**. The
counts fill in a moment after the page opens. Requests is the database's
catalogue estimate for the tenant's own tables, the same figure the
[Storage](app:/tenants/{tenant}?tenants_tab=storage) tab shows, so it
moves when the tables are analysed rather than on every request.

A banner under the tab bar, on every tab, says **No active CA — HTTPS is
100% passthrough** while the tenant has no active CA certificate; see
[certificates](certificates.md#tenant-ca).

### Super-admin controls [pro]

A super admin on an installation with `super_admin_bypass` opens every
tenant page without a membership. Without that gate a super admin is
admitted only through a `tenant_admin` membership of their own, and then
without the super-admin buttons. Roles are described under
[members and roles](members-and-proxy-users.md#members-and-roles).

Super admins with the gate also get **Disable Tenant** / **Enable
Tenant** and **Delete Tenant**. Disable refuses the tenant's traffic and
the API requests for it from the next request and closes its open proxy
connections; API keys and proxy users keep their own enabled state, so
Enable restores their access as it was. Delete asks for confirmation and refuses while the tenant is still
enabled or still holds members, environments, variables, tests, pipelines,
saved searches, auth profiles, API keys, certificates or
reverse sites; proxy users and all recorded traffic go with it. With the
`multi_tenant` feature **← Back to Tenants** returns to the admin page's
[Tenants](app:/admin?admin_tab=tenants) tab, and while you are here the
navbar's **Admin** link comes back to this tenant.

### The tabs

The tabs, with their `?tenants_tab=` ids and the gate that hides them:

| Tab                 | id                    | Shown when                |
|---------------------|-----------------------|---------------------------|
| [Configuration](app:/tenants/{tenant}?tenants_tab=settings) | `settings` | always (the default) |
| [API & Integration](app:/tenants/{tenant}?tenants_tab=api) | `api` | `multi_user` |
| [Tenant Members](app:/tenants/{tenant}?tenants_tab=members) | `members` | `multi_tenant` |
| [Proxy Users](app:/tenants/{tenant}?tenants_tab=proxy) | `proxy` | always |
| [Certificates](app:/tenants/{tenant}?tenants_tab=certificates) | `certificates` | always |
| [SSL Verification](app:/tenants/{tenant}?tenants_tab=ssl_verification) | `ssl_verification` | always |
| [Client Certificates](app:/tenants/{tenant}?tenants_tab=client_certificates) | `client_certificates` | always |
| [Reverse Sites](app:/tenants/{tenant}?tenants_tab=reverse_sites) | `reverse_sites` | `reverse_proxy` |
| [Variables](app:/tenants/{tenant}?tenants_tab=variables) | `variables` | `variables` |
| [Authorization](app:/tenants/{tenant}?tenants_tab=authorization) | `authorization` | `auth_profiles` |
| [Notifications](app:/tenants/{tenant}?tenants_tab=notifications) | `notifications` | always |
| [Storage](app:/tenants/{tenant}?tenants_tab=storage) | `storage` | always |
| [History](app:/tenants/{tenant}?tenants_tab=history) | `history` | `version_history` |

No tab is hidden by role; what a tab lets you change is. Tabs that do
not fit collapse into a **More** menu. Without its gate, the id of
**Reverse Sites**, **Variables** or **Authorization** in the URL leads
to **Configuration**, whatever rows the tenant still holds; the rows are
kept. The id of another gated tab without its gate
shows an empty page, and an unknown id shows "Unknown tab".

## Settings groups

The [**Configuration**](app:/tenants/{tenant}?tenants_tab=settings) tab
starts with three buttons: **Export All** (tests, pipelines and settings as
a ZIP), **Export Settings** and **Import**
([export and import](import-export.md#exporting)). Below them each
card edits one slice of the settings with its own **Edit**
button; a save writes only that card's fields and toasts "Settings
updated successfully". Only one card is open at a time, **Cancel** or
Escape closes it, and opening another card discards unsaved edits. A
refused save keeps the card open with the reason in a red box above the
form. Some groups are edited on other tabs:

| Group            | Edited on                                       |
|------------------|-------------------------------------------------|
| Basic            | **Basic Information** card                      |
| Masking          | **Data Masking Settings** and **Data Redaction Settings** cards; what the assistant may read on the **Assistant** card ([assistant](assistant.md#what-the-agent-may-read)) |
| Recording        | **Proxy Settings** and **Large Payload File Storage** cards |
| Protocol         | **Proxy Settings** card; verification fields on the [**SSL Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification) tab |
| Retention        | **Retention Policies** card on the [**Storage**](app:/tenants/{tenant}?tenants_tab=storage) tab |
| Rate limits      | **Rate Limiting** card (gated)                  |
| Connection pool  | **Connection Pool Tuning** card                 |
| Storage          | **Storage & Buffer Tuning** card                |
| Monitor          | **Monitor & Search** card                       |
| Pipeline store   | **Store and cache** card; a store's own settings on the [**Stores**](app:/pipelines?pipelines_tab=stores) tab of Pipelines |
| Connection quota | No card; the `update_tenant_connection_quota` MCP tool or the API |
| Testing          | **Testing & Auto-Mock** card; the tests default on the **Tree views** card |
| Tree views       | **Tree views** card                             |
| Reverse proxy    | [**Reverse Sites**](app:/tenants/{tenant}?tenants_tab=reverse_sites) tab (gated) |

Every write from the page authorises the `tenant_admin` role and goes
through the tenant's general update action, except the **Reverse Sites**
switch, which uses the reverse-proxy group's own.
The MCP settings tools write one group each — `update_tenant_basic`,
`update_tenant_masking` and so on through `update_tenant_reverse_proxy`
— through the group's own action, which is what the
[settings history](#history) records as the action name. The
[export](import-export.md#exporting) carries every group except Basic:
the tenant's name and disabled flag never leave with a settings file.

### Gated groups and a licence lapse [pro]

On a licensable installation the installation's
[License card](admin-users-and-tenants.md#the-licence-key) sits at the
bottom of the tab, below every settings card, editable only by a super
admin and read-only for everyone else.

Five sets of fields are gated by licensing: the rate limits
(`rate_limiting`), the protocol bridging policy and its explicit bridge
list (`protocol_bridging`), per-table retention with the partition
interval and cleanup cadence (`advanced_retention`), the staleness
knobs (`advanced_staleness`) and **Allow filtering on masked data**
(`masking_access`, see [Masking](#masking)). The **Rate Limiting** card
is not rendered without its feature unless the tenant still stores a
limit; the other gated fields are hidden or disabled inside their card.
One more gate is a validation rather than a field gate: turning
`reverse_proxy_enabled` on needs `reverse_proxy`.

The gate only refuses a change that moves a field *away from* its
default, so after a licence lapse a write that puts a field back to its
default still goes through and a downgraded tenant is never locked into
settings it can no longer edit. What a lapse does to the values
already stored differs: per-table retention, the cleanup cadence and
the partition interval stop applying until the feature is back, while
stored rate limits and a stored bridging policy stay in force. For as
long as one of them is stored the page shows it read-only with a notice:
the **Rate Limiting** card comes back without its **Edit** button and
with **Reset to defaults**, which turns rate limiting off, removes every
limit and clears the persisted-counter flags; the protocol card shows
the stored policy with **Reset bridging policy**, which allows all
bridging again and empties the explicit bridge list. Both ask for
confirmation, neither value can be set again without the feature, and
once everything is back at its default the card or the item is gone.
`update_tenant_rate_limits`, `update_tenant_protocol`, the JSON:API and
an import do the same. In `update_tenant_rate_limits` a limit set to
`null` is removed and a limit the call leaves out is not changed, so
name each stored limit. The MCP tools and the importer strip the
gated fields that are not at their default and apply the rest, noting
what they dropped only in the server log; the one exception is
`update_tenant_rate_limits`, which refuses the whole call with "Rate
limiting requires a license". A [history restore](#history) is not
stripped: a version that carries a gated value the licence no longer
covers fails as a whole.

## Basic

### Renaming a tenant

The [**Basic Information**](app:/tenants/{tenant}?tenants_tab=settings)
card holds the tenant's **Name** — required, at most 255 characters and
unique across the installation — and shows the **Tenant ID** read-only.
The `disabled` flag belongs to the same group but is flipped by
**Disable Tenant** / **Enable Tenant** in the
[page header](#the-tenant-page). Fields:
[Basic](reference-settings.md#basic).

## Masking

Masking hides values when they are shown; redaction removes them before
the exchange is stored.
[**Data Masking Settings**](app:/tenants/{tenant}?tenants_tab=settings)
takes header names, query parameter names and body regex patterns, one
per line, with the installation's defaults as placeholders and a **Load
Defaults** button that fills the three boxes from them. Masking applies
to everything that shows recorded data, for everyone who does not act
as an Administrator of the tenant; see
[who sees the recorded values](recording.md#who-sees-the-recorded-values).
A body stored on disk (above the installation's inline threshold,
`ALTERNERA_PROXY_BODY_INLINE_THRESHOLD_BYTES`) is masked whole before its
1 KB preview is cut.

The switch **Allow filtering on masked data** decides whether a search
may still match the hidden values. Off, the default, every search and
filter treats a masked value as absent: the header, query-parameter and
body filters of [search](search.md) and its timeline, the all-fields box,
a URL compared whole, the filters of the monitor's HTTP and WebSocket
Messages tabs (live rows included), the MCP search tools and the API's
exchange search. Nobody can confirm a hidden value by searching for it
and reading the row count. A masked header's *name* still matches, since
the screen shows it; the text a body pattern matches is left out whole,
key included. On, a search matches the stored values whether they are
shown or not. The switch does not bind whoever may see the recorded
values ([who that is](recording.md#who-sees-the-recorded-values)),
whose searches always match them.

The switch needs the `masking_access` gate. Without it the switch is
shown on and disabled with the note "Every search matches the recorded
values. Keeping masked values out of search is not covered by
licensing, so this setting cannot be changed.", a stored value is left
as it is and ignored, and the rest of the card saves as usual.

Off costs search time, which the card's info box says too. A body search
applies every body pattern to each row that contains the search term, so
it takes longer the more rows contain the term: measured on a busy
tenant's day of traffic with the default patterns, about as long as
before for a distinctive term and about three times as long for a single
letter. Header and query-parameter searches cost less. Turn the switch
on only when everyone who can search the tenant may see the hidden
values.

Because the database applies the body patterns for search, a body
pattern is limited to regular-expression syntax the database reads the
way the screen does: literals, `.`, character classes such as `[^"]` and
`[^&\s]`, `\s \d \w`, groups, `|`, greedy `* + ? {n,m}`, a leading
`(?i)` and a leading `^`. The form refuses anything else and names what
it found: `\b`, `$`, `\S \D \W`, lazy quantifiers such as `*?`,
lookarounds and backreferences. The shipped defaults fit. A pattern
saved before this check existed is still applied on screen, but search
may not exclude everything it masks: the card lists such patterns under
the body patterns, and tenant admins get a notification, until the list
is edited and saved.

A pattern is given a fixed amount of work per body. One that needs more
on some body — nested repetition such as `(a+)+` is the usual cause —
has hidden nothing there, so that whole body is shown as the mask value,
stored as `[REDACTED]` when it is a redaction pattern, and left out of
search. The log names the pattern.

**Data Redaction Settings** has the same three lists behind **Enable
permanent data redaction**. While the switch is off the lists are
locked, **Load Defaults** is disabled and the card says so; the shipped
defaults for redaction are empty, so on a stock installation Load
Defaults clears the boxes. Redacted values are stored as `[REDACTED]`.
Mask when a screenshot must not show a token; redact when the value must
never reach the database. A secret a pipeline step sends from a
[secret variable](pipelines.md#tenant-variables-and-secrets) never
reaches it either way: it is recorded as its reference. See [masking](recording.md#masking) and
[redaction](recording.md#redaction). A pipeline's
[Configuration step](pipelines.md#the-configuration-plugin) can add to
the redaction lists for the exchanges it matches, whether the switch is
on or off.

The group also holds what the in-app assistant may read of recorded
traffic (`assistant_data_access`: config only, masked or unmasked;
config only by default), set on the **Assistant** card under **What it
may read of recorded traffic**; see
[the assistant](assistant.md#what-the-agent-may-read). Fields:
[Masking](reference-settings.md#masking).

## Recording

The recording mode and host lists sit at the bottom of the
[**Proxy Settings**](app:/tenants/{tenant}?tenants_tab=settings) card.
**Record All** records everything except the **Passthrough Hosts**, which
pass through without TLS interception or recording — use it for
certificate-pinned apps and telemetry endpoints; **Record Selected**
records only the **Recorded Hosts**. Only the list for the current mode
is shown; the other keeps its value. A host entry takes one of three
shapes:

- `example.com` matches that host only, not `www.example.com`;
- `*.example.com` matches every host below `example.com`, at any depth,
  but never `example.com` itself;
- both lines together cover the domain and every host below it, which
  is what the monitor's **Passthrough `*.example.com`** action writes.

Names are compared without regard to case or a trailing dot. An entry
may name a port (`example.com:8443`) and then matches only requests to
that port. Any other wildcard (`api-*.example.com`, `*`) or a regular
expression is refused when the settings are saved, with the entry named.
The **Large Payload File Storage** card lists domain
patterns, in the same syntax, whose bodies above the inline threshold
(64 KB unless the installation sets
`ALTERNERA_PROXY_BODY_INLINE_THRESHOLD_BYTES`) are written to files
instead of being truncated at that size. A pipeline's
[Configuration step](pipelines.md#the-configuration-plugin) can replace
the list for the exchanges it matches (**Large bodies**), and can turn
recording off for them (**Record exchange**).

**Database outage**, the radio group under **Recording Mode** on the
**Proxy Settings** card, decides what the tenant's traffic does while
the recording database is unreachable and a recording buffer is above
its high mark; below the high mark nothing differs between the three
choices. **Hold traffic** (the default) holds the traffic until the
database returns, so nothing goes unrecorded. **Pass traffic
unrecorded** lets the traffic through unrecorded, counts what was shed
and raises a notification saying how many when the database returns.
**Refuse traffic** passes nothing: requests are refused with a 503 and a
`Retry-After` before any upstream is dialled, so clients see a quick
refusal instead of a stall; what is already in flight is shed as under
**Pass traffic unrecorded**. The card shows the choice as **Database
outage**. Over the API and the MCP tool `update_tenant_recording` the
field is `database_outage_policy` with the values `hold`, `pass` and
`refuse`; the default is `hold`.

**Close a WebSocket session when its recording stops**, the checkbox
below the host list on the **Proxy Settings** card (off by default),
decides what happens to a WebSocket session when its recording stops: a
malformed frame, or compressed data that inflates past the recorder's
ceiling.
Off, the proxy keeps relaying the session and the rest of it goes
unrecorded; the session row names the reason under **Recording Stopped**
(see [WebSocket sessions](monitor-tabs.md#websocket-sessions)). On, the
proxy closes the session at that point, so nothing is relayed that was
not recorded; the client sees the connection close. The card shows the
choice as **WebSocket recording stop**. Over the API and the MCP tool
`update_tenant_recording` the field is
`websocket_close_on_recording_stop`. Fields:
[Recording](reference-settings.md#recording).

**Send a traceparent on pipeline calls**, the next checkbox (off by
default), makes the calls a pipeline's Request step makes carry the
exchange's trace as a W3C `traceparent` header, so the services they call
can match their logs to the proxy's recordings
([traces](recording.md#traces)). A Request step's own **Send traceparent**
choice overrides it, and a
[Configuration step](pipelines.md#the-configuration-plugin) can replace it
for the requests its pipeline matches. The setting leaves the client's forwarded request
alone; a reverse site gives it one with **Send traceparent**
([reverse proxy](reverse-proxy.md#trace-and-timing-headers)).
The card shows the choice as **Pipeline call traceparent**. Over the API
and the MCP tool `update_tenant_recording` the field is
`pipeline_calls_send_traceparent`.

## Protocol

The [**Proxy Settings**](app:/tenants/{tenant}?tenants_tab=settings)
card decides what the proxy will speak. The allowed inbound protocols
pick from **HTTP/1.1 (cleartext)**, **HTTPS/1.1 (TLS)**,
**HTTP/2 (cleartext, h2c)**, **HTTP/2 (TLS, h2)**, **WebSocket (ws)**
and **WebSocket Secure (wss)**; the outbound list has the first four.
Neither list may be empty, ws needs HTTP/1.1 and wss needs HTTPS/1.1,
and a protocol not ticked is refused with a 403 "Protocol not allowed
for this tenant". Saving a change to either list, or to the bridging
policy, clears the tenant's upstream connection pools at once.

### Request body matching and inspection

The [**Proxy Settings**](app:/tenants/{tenant}?tenants_tab=settings)
card also holds the body settings below. The two caps are independent:
they limit different things at different moments.

| Setting | Default | What it limits |
|---------|---------|----------------|
| **Allow body matching** | off | Whether a [body condition](tests.md#body-conditions) of a mock or spy, or of a [pipeline](pipelines.md#body-conditions), is evaluated at all |
| **Allow body transformations** | on (a new tenant) | Whether a pipeline's [body transformations](pipelines.md#body-transformations) are applied |
| **Body matching cap (bytes)** | 65,536 (64 KiB), 1 to 1,048,576 (1 MiB) | The request body read *before* pipelines are applied and a test is chosen, to evaluate a body condition, and the request body a [mock's response script](mocks.md#a-response-script) reads as `req.body` |
| **Body inspection cap (bytes)** | 1,048,576 (1 MiB), 0 to 2,097,152 (2 MiB) | Bodies read *after* a test has matched, for assertions; response bodies recorded on bridged exchanges; bodies a pipeline transforms, unless its [body limit](pipelines.md#body-size) is larger; the largest a pipeline variable may be (never under 64 KiB). Not body conditions |
| **Spool threshold (bytes)** | 1,048,576 (1 MiB), at least 65,536 (64 KiB), at most 1,073,741,824 (1 GiB) | How much of a body a pipeline holds for its body steps stays in memory; the rest is written to disk while the steps run. A pipeline's [Configuration](pipelines.md#the-configuration-plugin) step can set its own |
| **Script cache (scripts)** | 256, 1 to 2,048 | How many [Script](plugin-script.md) steps stay compiled between runs |
| **Pipeline error detail** | None | What the [error answer](pipelines.md#the-error-answer) to a pipeline failure nothing answered names: None, Pipeline or Full |

While **Allow body matching** is off no request body is held back for
matching: a body condition never holds, so a pipeline or test that has
one never matches. While it is on, the proxy first
matches a request on method, host, path, headers and query, and only when
that shows the body decides which pipelines apply or which test matches does
it read the whole request body into memory before applying the pipelines. The
tests are then matched on the same body; it is never read twice. Every
other request streams to the upstream as before. A request with no body
is matched against the empty body.

Reading a body for matching holds it in memory, up to the cap, and the
upstream sees nothing until the client has sent the whole body. It
happens for every request that meets the other conditions of a pipeline
or test with a body condition, so give such a pipeline or test as narrow
a method, host and path as possible.

**Allow body transformations** is on for a new tenant (an older tenant
keeps the value it had) and is the more expensive switch. While it is
off, no pipeline body step runs: a
pipeline whose [Over the limit](pipelines.md#body-size) is Refuse (the
default) fails its first body step with `body_unavailable`, so its On
error answers or the exchange fails closed, and one set to Bypass skips
its body steps and lets every body stream as it arrives
([When the body cannot be held](pipelines.md#when-the-body-cannot-be-held)).
The pipelines' other transformations still apply. Saving the card with
the box unticked while it was ticked asks first when an enabled pipeline
has a body step: the dialog lists the pipelines whose body steps will
fail (Over the limit: Refuse) and those that will skip them (Bypass),
each linking to its editor. **Turn off** saves the card, **Cancel**
saves nothing and leaves the form as you edited it. Disabled pipelines
do not run and are not listed; with no pipeline to list, the card saves
at once.

While it is on, a side whose body steps all stream (a Transform with
only Replace, Append and Prepend, a Script with `each`, a Map over the
root array) is changed as it passes and sent with its length left open.
Any other body step holds the body, up to the body inspection cap or
the pipeline's own body limit, in memory up to the spool threshold and
on disk past it: it is decoded (gzip, deflate, br, zstd), rewritten,
compressed again with its original coding, and only then sent on with a
new `Content-Length`. The upstream, for a request, or the client, for a
response, gets nothing until the whole body has arrived, so such an
exchange loses streaming and gains latency and memory. A body over the
cap, in a coding the proxy cannot decode, a 206 partial response or a
`text/event-stream` response is not held: the pipeline's **Over the
limit** decides, Refuse failing its first body step and Bypass
forwarding the body untouched, and the execution says why. A request
without a body and a HEAD, 204 or 304 response go through as they are.

**Body matching cap (bytes)** is the largest request body read before
matching. A larger body — a `Content-Length` over the cap, or a chunked
or compressed body that grows past it — is not matched on its content:
body conditions do not match for that request, which is matched on the
rest of its head and forwarded. Nothing is truncated or refused, and
recording is not affected. Over HTTP/2 a body without a `Content-Length`
header is not read for matching either. The same cap bounds the body
read for a mock whose response script reads `req.body`; over it the
script gets `nil`. Emptying the box writes the
default back. The cap cannot exceed 1,048,576 bytes (1 MiB), because
the body is held in memory before the request is forwarded; a larger
value is refused when you save. A value stored before this maximum
existed is treated as 1 MiB: the box and the card show 1 MiB, and the
next save of the card stores it.

**Body inspection cap (bytes)** has nothing to do with body conditions.
It limits four things:

- how much of a request body is read for a body assertion of a test that
  has already matched; with a larger body the assertion is evaluated
  without it,
- how much of a response body a spy buffers for its assertions,
- how much of a response body is recorded on an exchange that is bridged
  between HTTP/1.1 and HTTP/2; a larger body is recorded truncated, with
  its full size,
- the largest request or response body a pipeline's body transformations
  rewrite, decoded size included, unless the pipeline's own
  [body limit](pipelines.md#body-size) is larger; a body over the cap
  fails the body steps of a pipeline set to Refuse with `body_too_large`
  and goes through untouched for one set to Bypass.

Emptying the box writes the default back. A value of 0 or less does not
turn the cap off: the inline storage threshold is used in its place.
The cap cannot exceed 2,097,152 bytes (2 MiB), which bounds what one
exchange makes the proxy hold in memory. A pipeline that needs a larger
body sets its own [body limit](pipelines.md#body-size). A larger value
is refused when you save. A value stored before this maximum existed is treated as 2 MiB:
the box and the card show 2 MiB, and the next save of the card stores
it.

**Spool threshold (bytes)** decides where a body a pipeline holds for
its body steps waits while they run: in memory up to the threshold, and
past it in a file in the body storage directory, in the tenant's folder
for the day. The file is not encrypted; once anything is written to it,
only the operating system user the proxy runs as can read it, so keep
the body storage directory itself closed to other users. The file is
removed when the exchange is done; one left by a proxy process that
stopped mid-exchange is removed by an hourly sweep once nothing has read
it for an hour. A lower threshold keeps less in memory per exchange and
writes more to disk. The proxy's limit on the bodies held for pipelines
across all tenants counts a body written to disk only up to the
threshold. Emptying the box writes the default back; a value under
65,536 or over 1,073,741,824 (1 GiB) is refused when you save. A
pipeline's Configuration step can set another threshold for the requests
it matches. If the body cannot be written (a full disk, a folder the
proxy may not write), the steps are skipped and the body goes on
untouched, with `spool failed` in the pipeline's execution; see [body
size](pipelines.md#body-size).

**Script cache (scripts)** is how many Script steps the tenant keeps
compiled. A script is compiled the first time it runs and kept, so later
runs start at once; past the limit, the one used longest ago is dropped
and compiled again on its next run. Each tenant has its own limit, so one
tenant's scripts never push out another's; two tenants running the same
script share one compiled copy. Raise it when the tenant runs more
distinct scripts than the limit. A lower value takes effect the next time
the tenant runs a script that is not kept. Emptying the box writes the
default (256) back; a value under 1 or over 2,048 is refused when you
save.

**Pipeline error detail** decides what the
[error answer](pipelines.md#the-error-answer) tells a client when a
pipeline fails and no try or On error answers. **None** (the default)
gives the error's code, a fixed message (a Fail step's or a script's
`fail(...)`'s own message always), the request id and an upstream's own error code and status.
**Pipeline** adds the pipeline and the step that failed and the error's
own message, for a test tenant whose pipeline authors want to go
straight to the step. **Full** also adds the call a Request step made,
its method and URL with a secret as its reference, and the upstream's
own message. No level shows the upstream's body or any header. The
execution record holds the whole error whatever the level, and the
change is kept in the settings history like any other.

The **HTTP Retry Policy** select offers **Disabled**, **Safe - GET/HEAD
only** (the default), **Idempotent - Standard methods** and **All
Methods**. It decides which requests the HTTP/1.1 forward path re-sends
once, on a fresh connection, when the upstream drops the connection before
answering or a reused connection times out: none, GET, HEAD, OPTIONS and
TRACE, those plus PUT and DELETE, or every method. Only a request without
a body is re-sent. A pipeline's [Configuration
step](pipelines.md#the-configuration-plugin) replaces the policy for the
requests it matches.

**Enable Response Decompression** (on by default) decompresses gzip,
deflate and brotli responses so bodies are readable in the monitor and by
pipelines; decompression stops at the installation's 32 MiB ceiling.

Three bridge selects are always shown: **H2 → H1 Streaming Bridge** and
**H1 → H2 Streaming Bridge** (Auto, Force On or Disabled) and **Bridge
Refusal Action** (an error — 403 when the bridging policy refuses, 502
when a bridge is Disabled — or, for HTTP/2 clients, an `RST_STREAM`
asking them to retry over HTTP/1.1; HTTP/1.1 clients always get a 403). The
**Protocol Bridging** policy — allow all, same version only, upgrades
only, or an explicit list of eight inbound → outbound pairs — appears
only with `protocol_bridging`: bridging between HTTP/1.1 and HTTP/2
itself is never gated, only restricting it is. Three protocol fields
have no card:
`outbound_protocol_preference` (one of the triggers that engages the
H1 → H2 bridge automatically), `inbound_protocol_preference` and
`websocket_enabled`, the last two read by nothing on the request path —
WebSockets are gated by ws and wss in the inbound list. The
verification mode and the skip-verification hostnames belong to this
group but are edited on the
[**SSL Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification)
tab; see [SSL verification](certificates.md#ssl-verification). Fields:
[Protocol](reference-settings.md#protocol).

## Retention

The retention group — the retention per table, the cleanup cadence and
**Compiled versions to keep** — is edited under **Retention Policies**
on the [**Storage**](app:/tenants/{tenant}?tenants_tab=storage) tab.
What each value means, its bounds and defaults, and what is gated are
described under
[retention policies](storage-and-retention.md#retention-policies). The
partition interval is set on the same card but is not part of the
group: `update_tenant_retention` and the export do not carry it.
Fields: [Retention](reference-settings.md#retention).

## Rate limits [pro]

The [**Rate Limiting**](app:/tenants/{tenant}?tenants_tab=settings)
card is shown only when `rate_limiting` is licensed. Behind
**Enable Rate Limiting** it takes a ceiling per second, minute, hour,
day, week and month for HTTP requests and, separately, for WebSocket
messages. An empty box is no limit for that window; the boxes take 1
and up, and enabling with every box empty is refused with "At least one
rate limit must be configured when rate limiting is enabled". At a
ceiling the tenant is not refused: the proxy switches to passthrough,
forwarding without recording, and resumes once the window resets. Every
HTTP request served that way is counted on the **Rate Limited** card of
the monitor's [Passthrough tab](monitor-tabs.md#passthrough); a
rate-limited WebSocket message is dropped from the record with a log
line and no passthrough row. The `persist_*` flags that the group also
carries are stored but not read: the second and minute counters are
always lost on restart and the longer windows always kept. Fields:
[Rate limits](reference-settings.md#rate-limits).

## Connection pool

[**Connection Pool Tuning**](app:/tenants/{tenant}?tenants_tab=settings)
overrides the installation's upstream defaults for this tenant; an
empty box uses the global default, and the read-only list marks such
rows "(global default)". For HTTP/1.1 the proxy reads **Streaming H1
Pool Size** (1–32 connections per upstream host), **Pool Timeout** and
**Idle Timeout**; for HTTP/2 **Max Connections Per Host** (1–50,
default 20 — at the limit new streams share the least-loaded
connection), **Busy Threshold** (0.1–1.0, default 0.8 — the share of a
connection's advertised stream limit at which the proxy opens another
connection), **Fallback to HTTP/1.1** (on by default: with every
connection at the limit and full, the request is served over HTTP/1.1
instead of refused) and the HTTP/2 **Idle Timeout** (10 s to 15 min,
default 30 s); for both, **Read Timeout**, **Upstream Connect Timeout**
and **Min Request Body Rate** (bytes per second, `0` disables; an
upload below it while the proxy is waiting on the client is answered
408 "Request timeout - request body arrived below the minimum rate").
**Inbound Max Concurrent Streams** is rendered disabled with a
"Planned" note; per-tenant enforcement is set installation-wide by
`ALTERNERA_PROXY_INBOUND_HTTP2_MAX_CONCURRENT_STREAMS`. The legacy
HTTP/1.1 pool size and the HTTP/2 call and queue timeouts, retries and
back-off were retired: the columns remain for stored rows, but they are
no longer shown, exported or read.

### Applying pool changes

Saving changes what the card's amber note says: requests arriving after
the save use pools created with the new values, the existing pools
finish the requests they carry and close once idle, and a pool still
busy after 30 seconds is closed anyway, failing the requests in flight
on it. **Force Apply Pools** below the read-only list closes every pool
at once, without the wait. Change these only with a measured reason.
Fields: [Connection pool](reference-settings.md#connection-pool).

## Storage

[**Storage & Buffer Tuning**](app:/tenants/{tenant}?tenants_tab=settings)
holds the two body-size caps: **Max Body Size** and **Max Message Body
Size**, in bytes, up to 500 MiB. Empty means the global default (100 MiB
for both), `0` means no limit. Past the cap an HTTP body stops being
collected for the record: its first **Max Body Size** bytes are kept,
the exchange is marked truncated and forwarding continues (a request
that creates or updates a mock keeps its whole body); a WebSocket message past the cap is still
recorded, cut to the inline threshold and marked truncated. The card
mentions buffer settings but has none; the inline threshold is
installation config, not a field here (see [recording](#recording)).
Fields: [Storage](reference-settings.md#storage).

## Monitor and search

The [**Monitor & Search**](app:/tenants/{tenant}?tenants_tab=settings)
card has two fields. **Max Scan Rows** (1,000 to 10,000,000; default
1,000,000): whenever a monitor tab has a filter set, the query scans newest-first
and stops at this many rows, showing "Filtered search limited to most
recent N rows" with a link to the
[search page](search.md#simple-search). It applies to the HTTP,
WebSocket sessions, WebSocket messages, SSL errors and pipeline executions
tabs, and caps the API's and MCP's reads of the same tables. The HTTP
tab's [statistics cards](recording.md#http-statistics) stop at the same
number of rows, with or without a filter. Lower it on a busy tenant
whose filtered monitor feels slow.

**Search Sort Limit** (1,000 to 10,000,000; default 100,000, or the
installation's `sort_row_threshold`) is the largest result set the
[search page](search.md#the-table) sorts by a column other than
**Timestamp**. A larger set stays in Timestamp order, which reads the
id index; any other order sorts the whole set in the database first, so
raise it only as far as those sorts stay quick on the tenant's traffic.
Fields: [Monitor](reference-settings.md#monitor).

## Store and cache

The [**Store and cache**](app:/tenants/{tenant}?tenants_tab=settings)
card sets the limits of the [pipeline store](caching-and-store.md)
and of response caching. Store entries are kept in memory on each proxy
instance, are not shared with other instances and are lost when the
instance restarts; the limits apply on each instance separately. An
empty field uses the default, shown as the field's placeholder and in
the card as "(default)".

| Field | Range | Default | What it bounds |
|-------|-------|---------|----------------|
| **Default time to live** (seconds) | 0 to 31,536,000 | 300 | Lifetime of an entry whose write names no TTL. 0 keeps the entry until it is evicted, deleted or the instance restarts. |
| **Entries per store** | 1 to 1,000,000 | 10,000 | Entries one named store holds. A write past it evicts the entries read least recently. |
| **Largest value** (bytes) | 1,024 to 16,777,216 | 1,048,576 (1 MiB) | One value. A larger write fails with `store_value_too_large`. |
| **Tenant memory** (bytes) | 1,048,576 to 4,294,967,296 | 67,108,864 (64 MiB) | Memory all of the tenant's stores hold together. |
| **Tenant entries** | 1 to 10,000,000 | 100,000 | Entries all of the tenant's stores hold together. |
| **Largest cached body** (bytes) | 0 to 2,147,483,648 | 52,428,800 (50 MiB) | A response body a cache keeps. 0 turns response caching off. |
| **Spill to file above** (bytes) | 0 to 16,777,216 | 262,144 (256 KiB) | A cached response body above this size is kept in a file instead of memory. |
| **Fill wait** (milliseconds) | 0 to 60,000 | 5,000 | How long a request waits for another request already filling the same cache entry. 0 does not wait. |

The two tenant caps bound every store: a store whose own limit, set on
the [**Stores**](app:/pipelines?pipelines_tab=stores) tab of the
Pipelines page, asks for more gets the cap. A store's own settings come
first, then these, then the defaults
([limits and eviction](caching-and-store.md#limits-and-eviction)).
Fields: [Pipeline store and cache](reference-settings.md#pipeline-store-and-cache).

## Connection quota

`max_concurrent_connections` caps the tenant's open proxy connections;
empty is unlimited and the minimum is 1. The slot is claimed after
authentication, once per connection, and released when the connection
closes; a WebSocket session keeps its slot until the session ends. A
connection over the quota is closed after a 503: a forward-proxy
request answers `503 Service Unavailable - Connection quota exceeded`
with no body, a TLS connection refused at the handshake (client
certificate) or a reverse-proxy listener a bare `503 Service
Unavailable`, and a relay channel nothing at all. An HTTP/2 connection,
forward or reverse, gets `GOAWAY` with `ENHANCE_YOUR_CALM` instead.
There is no card — the
[**Connection Pool Tuning**](app:/tenants/{tenant}?tenants_tab=settings)
card's second help icon links here — set it with
`update_tenant_connection_quota` or the API. Fields:
[Connection quota](reference-settings.md#connection-quota).

A connection meets two limits of the installation before the tenant's
quota, and the forward proxy answers both with `503 Service Unavailable
- Too many connections from your IP`. One source address may hold at
most 1,000 open connections (`ALTERNERA_PROXY_MAX_CONNECTIONS_PER_IP`).
And connections that have not authenticated yet may fill at most half of
the installation's connection limit
(`ALTERNERA_PROXY_MAX_TOTAL_CONNECTIONS`): below that half nothing is
held back, and once it is full each address is admitted only while it
holds less than its share of it, so a few addresses cannot keep everyone
else out. An address that is registered for a proxy user is not held to
a share. A reverse site can carry a cap of its own on top of the
tenant's quota: see "Capping a site's connections" under
[Sites](reverse-proxy.md#sites).

## Testing

[**Testing & Auto-Mock**](app:/tenants/{tenant}?tenants_tab=settings)
groups what shapes tests rather than traffic; the tests tree's default
grouping is on the [**Tree views**](#tree-views) card. **Stripped
Mock Response Headers** names the response headers never copied into a
mock created from an exchange, matched case-insensitively at creation
time only; `set-cookie` by default, because a recorded one would hand a
captured session to whoever hits the mock. Spies keep every header. The
three **Auto-Mock Headers** switches, all on by default, allow the
`ALTERNERA-PROXY-TEST-CREATE`, `-UPDATE` and `-DELETE` request headers;
a switched-off operation is skipped, not refused. They are the tenant's
half of the permission: the headers also need a
[proxy user](members-and-proxy-users.md#creating-a-proxy-user) with
**Test-control headers** switched on.

**Staleness Diff Ignore Rules** and **Assertion Ignore Rules** are the
tenant-wide versions of the per-test rules on
[test staleness](staleness.md#accepting-and-ignoring): exact header
names, `*` header patterns, JSON paths (quote a dotted key as
`$.["@odata.etag"]`), dotted XML paths and text rules written as
`line:N` or a regex. A text rule that is neither is dropped on save with
a log warning; the other kinds are stored as written and a bad path
simply never matches. Saving retires the staleness candidates the new
rules cover. An assertion ignore path added here applies at once;
removing one takes effect on compiled tests only after a recompile. The
five **Staleness Detection** knobs appear only when `advanced_staleness`
is licensed; without it checks run on the defaults ([staleness
settings](staleness.md#automatic-scanning)). The card ends with a
**Supported Proxy Headers** box listing every `ALTERNERA-PROXY-*` request
header the proxy understands ([header-driven tests](tests.md#creating-tests-with-headers)).
Fields: [Testing](reference-settings.md#testing).

## Tree views

The [**Tree views**](app:/tenants/{tenant}?tenants_tab=settings) card
holds one **Default Organize By** per list: the keys its tree view
groups by when the URL names none, comma-separated and in nesting order.
A link that carries its own grouping, a bookmark or a page you return
to, keeps it; the default applies to a bare visit.

- **Tests** — label keys of the [tests tree](tests.md#grouping-and-filtering-the-list),
  default `host, path, method` (a tenant created before `path` was added
  keeps `host, method` until you change it).
- **Pipelines** — label keys of the
  [pipeline tree](pipelines.md#grouping-and-filtering-the-list), or the
  synthetic `host` and `name`; empty by default.
- **Search** — keys of the [Search tree](search.md#tree-view), empty by
  default. One list serves every traffic type: each keeps the keys it can
  group by, in the order given, so `host, status` groups HTTP exchanges
  by host then status and SSL errors by host alone.

Keys the list cannot use (a label no test or pipeline carries, a
dimension the search type lacks) are skipped. When none is left, or the
field is empty, the list keeps its built-in default: `host` for tests
and pipelines (or the first key if nothing carries a host), and the
search type's own pair for Search (`host` and `path` for HTTP
exchanges). The tests default belongs to the Testing group for export,
import and the `update_tenant_testing` MCP tool; the other two are the
Tree views group, written by `update_tenant_tree_views`.
Fields: [Tree views](reference-settings.md#tree-views).

## Reverse proxy

`reverse_proxy_enabled` is the tenant-level switch of the
[reverse proxy](reverse-proxy.md#sites), flipped on the
[**Reverse Sites**](app:/tenants/{tenant}?tenants_tab=reverse_sites)
tab, which shows "Using n of N sites". Turning the switch on
requires the `reverse_proxy` feature ("the reverse_proxy feature is not
licensed for this installation"); turning it off is always allowed.
`max_reverse_sites` (default 10) caps the tenant's sites at creation
time — the API answers 422 "reverse site limit reached" — and has no
field on the page: set it with `update_tenant_reverse_proxy` or the
API. Lowering it below the current count keeps the existing sites;
`0` allows none. Fields: [Reverse proxy](reference-settings.md#reverse-proxy).

## History [pro]

With `version_history` licensed the tenant page has a
[**History**](app:/tenants/{tenant}?tenants_tab=history) tab headed
**Settings History**. Every update of the tenant writes a version
recording the fields that changed and the action that changed them —
`update` for a card saved on this page, `update_reverse_proxy` for the
**Reverse Sites** switch, `update_masking`, `update_retention` and so on
for the MCP tools and the API. The user who
made the change is recorded but not shown. Each row shows the action,
how many fields changed and when, as a UTC timestamp; expanding it lists
the changed fields with their new values, long strings cut at 200
characters.

### Restoring and comparing versions

**Restore this version** inside the expanded row writes those
values back through a normal update — a new version, not a rewind — and
confirms with "Version restored successfully" or "Failed to restore
version". Whether the tenant is disabled is not restored: that stays with
**Disable Tenant** / **Enable Tenant**. Tick two rows and **Compare Selected** shows how the two change
sets differ, oldest first; a third tick replaces one of the two. **Load
more...** fetches the next twenty.
