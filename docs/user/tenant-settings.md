---
title: Tenant settings
section: Tenant administration
order: 30
summary: The tenant page, what each group of tenant settings controls, where it is edited, and how settings history works.
verified: "0.9.0"
---

A tenant's settings decide what the proxy records, which protocols it
speaks and how long data is kept. This page walks through the tenant
page and its settings groups; the field-by-field tables are on the
[settings reference](reference-settings.md).

## The tenant page

The [tenant page](app:/tenants/{tenant}), `/tenants/<id>`, is what the
sidebar's **Admin** link opens. It opens for a member whose membership
carries the `tenant_admin` role and is not disabled; anyone else lands
on the monitor with "You don't have permission to access this tenant
page". An installation without the `multi_tenant` gate has one tenant,
and its admin account is that tenant's admin.

The header is one line: the name, an **Active** or **Disabled** pill and
the creation date (hover it for the time in UTC). Under it a line of
counts: members (every membership, whatever its role), clients,
requests and tests. Members and clients open their pages here;
requests and tests open the [monitor](app:/monitor) and
[Tests](app:/tests) when this is the tenant you work in, and are plain
counts otherwise. The counts fill in a moment after the page opens.
Requests is the database's catalogue estimate for the tenant's own
tables, the same figure the
[Storage](app:/tenants/{tenant}?tenants_tab=storage) section shows, so it
moves when the tables are analysed rather than on every request.

The **Actions** menu beside the name holds **System settings** (for a
super admin who may open only the Admin page's Email, Allowed addresses
and Assistant pages), **Choose what to export** (the export page, to
tick what goes into the file), **Export
all** (tests, pipelines and settings as a ZIP), **Export settings** and
**Import** ([export and import](import-export.md#exporting)).

A banner above the content, on every page, says **No active CA — HTTPS
is 100% passthrough** while the tenant has no active CA certificate; see
[certificates](certificates.md#tenant-ca).

### Super-admin controls [pro]

A super admin on an installation with `super_admin_bypass` opens every
tenant page without a membership. Without that gate a super admin is
admitted only through a `tenant_admin` membership of their own, and then
without the super-admin actions. Roles are described under
[members and roles](members-and-clients.md#members-and-roles).

Super admins with the gate also get **Disable tenant** / **Enable
tenant** and **Delete tenant** in the **Actions** menu. Disable asks
first, then refuses the tenant's traffic and the API requests for it
from the next request and closes its open proxy connections; API keys
and clients keep their own enabled state, so Enable restores their
access as it was. A member whose current tenant it is is moved, the next
time they open the application, to another enabled tenant they belong
to, and that one stays their current tenant: Enable does not move them
back. Delete asks for confirmation and refuses while the
tenant is still enabled or still holds members, environments, variables,
tests, pipelines, saved searches, auth profiles, API keys, certificates
or reverse sites; clients, the built-in Saved environment and all
recorded traffic go with it. With
the `multi_tenant` feature **Back to Tenants** in the sidebar returns a super admin to the admin
page's [Tenants](app:/admin?admin_tab=tenants) tab, and while you are
here the sidebar's **Admin** link comes back to this tenant.

### The groups

The sidebar lists nine groups. A group is one page with its sections
below each other; under the open group the sidebar lists them and marks
the one in view. Pick one to go to it. A section further down loads when
you come near it. Each section has a `?tenants_tab=` id, so a link opens
its group there:

| Group | Section | id | Shown when |
|-------|-------|----|------------|
| General | [Overview](app:/tenants/{tenant}?tenants_tab=overview) | `overview` | always (the default) |
| General | [Features](app:/tenants/{tenant}?tenants_tab=features) | `features` | always |
| General | [Members](app:/tenants/{tenant}?tenants_tab=members) | `members` | `multi_tenant` |
| General | [Member API keys](app:/tenants/{tenant}?tenants_tab=api) | `api` | `multi_user` |
| General | [History](app:/tenants/{tenant}?tenants_tab=history) | `history` | `version_history` |
| Proxy | [Settings](app:/tenants/{tenant}?tenants_tab=settings) | `settings` | always |
| Proxy | [Privacy](app:/tenants/{tenant}?tenants_tab=privacy) | `privacy` | always |
| Proxy | [Rate limits](app:/tenants/{tenant}?tenants_tab=rate_limits) | `rate_limits` | `rate_limiting`, or stored limits after a lapse |
| Reverse proxy | [Sites](app:/tenants/{tenant}?tenants_tab=reverse_sites) | `reverse_sites` | always |
| Clients | [Clients](app:/tenants/{tenant}?tenants_tab=clients) | `clients` | always |
| Clients | [Tokens](app:/tenants/{tenant}?tenants_tab=tokens) | `tokens` | always |
| Clients | [Usage plans](app:/tenants/{tenant}?tenants_tab=usage_plans) | `usage_plans` | always |
| Certificates | [Domain](app:/tenants/{tenant}?tenants_tab=certificates) | `certificates` | always |
| Certificates | [Upstream identity](app:/tenants/{tenant}?tenants_tab=client_certificates) | `client_certificates` | always |
| Certificates | [Verification](app:/tenants/{tenant}?tenants_tab=ssl_verification) | `ssl_verification` | always |
| Testing | [Auto-mock and staleness](app:/tenants/{tenant}?tenants_tab=automock) | `automock` | always |
| Testing | [Simulator](app:/tenants/{tenant}?tenants_tab=simulator), the [hosts a simulation may call](simulations.md#allowed-hosts) | `simulator` | **Simulator** is on under [Features](#features) |
| Testing | [Variables](app:/tenants/{tenant}?tenants_tab=variables) | `variables` | always |
| Testing | [Authorization](app:/tenants/{tenant}?tenants_tab=authorization) | `authorization` | always |
| Releases | [Environments](app:/tenants/{tenant}?tenants_tab=environments) | `environments` | `environments` |
| Releases | [Git repository](app:/tenants/{tenant}?tenants_tab=git_repository) | `git_repository` | `environments` |
| Operations | [Storage](app:/tenants/{tenant}?tenants_tab=storage) | `storage` | always |
| Operations | [Performance](app:/tenants/{tenant}?tenants_tab=performance) | `performance` | always |
| Operations | [Display](app:/tenants/{tenant}?tenants_tab=display) | `display` | always |
| Operations | [Notifications](app:/tenants/{tenant}?tenants_tab=notifications) | `notifications` | always |
| Assistant | [Settings](app:/tenants/{tenant}?tenants_tab=assistant) | `assistant` | `assistant` (free, on in every edition) |
| Assistant | [Conventions](app:/tenants/{tenant}?tenants_tab=assistant_conventions) | `assistant_conventions` | `assistant` |
| Assistant | [Context](app:/tenants/{tenant}?tenants_tab=assistant_context) | `assistant_context` | `assistant` |
| Assistant | [Recipes](app:/tenants/{tenant}?tenants_tab=assistant_recipes) | `assistant_recipes` | `assistant` |

No section is hidden by role; what one lets you change is. While
[Releases](#features) is off, Environments is in the Testing group. The
ids of the earlier tab bar still work and open the section that holds
what the tab held: `settings` (once **Configuration**) opens **Settings**, and
`reverse_sites` opens **Sites**. A link to the Assistant page's former
sub-tabs (`tenants_tab=assistant&assistant_tab=conventions`) opens the
Assistant group's section of that name. The id of a section this
installation or tenant does not have, because of licensing or a feature
that is off, leads to **Overview**; what the tenant holds is kept. An
unknown id shows "Unknown tab".

### Find a setting

The box over every page, **Find a setting in** and the tenant's name,
finds a setting by its name, its section or what it does: "timeout",
"masked", "retry". The results take the page's place while something is
typed, listed by section, each with its value, **not default** when it
differs from what a new tenant has, and **edited, not saved** when you
have changed it on the page behind. Pick one, or press Enter for the
first, to open its group at the field, which is outlined for a moment.
Empty the box or press Escape to get the page back; what you had typed in
it is still there. Picking a setting in another group asks first when this
one has unsaved changes.

Lists, such as members, clients and variables, are found by name, not by
what is in them. A stored key says only **stored** or **none**. Settings
the tenant does not have, because of licensing or a feature that is off,
are not found.

### Overview

**Overview** holds the [Basic](#basic) settings (the tenant's name, its
slug and its id, with a copy button) and, on a licensable installation, the
installation's [License card](admin-users-and-tenants.md#the-licence-key),
editable only by a super admin and read-only for everyone else.

### Features

[**Features**](app:/tenants/{tenant}?tenants_tab=features) is where a
tenant admin chooses what the tenant uses: Pipelines, Releases, Tests, Resources,
the Simulator, Systems, Specs, Requests, Alerts, the Assistant and the
Observatory. Every feature is on until someone turns it off, except the
Simulator, which is off until someone turns it on. One the installation does not
have shows why
("Not licensed", "Off for this installation") in place of a switch.

A feature that is off is off everywhere in the tenant: its entry leaves
the sidebar, its pages say that it is turned off, its API routes and downloads answer
404, the assistant and other MCP clients lose its tools, and its
background work stops. **Nothing is deleted.** Turning it on again
restores what was there.

When something is active, turning the feature off first says what will
stop. For Pipelines and Tests, which change what happens to traffic, you
also type the tenant's name.

| Feature off | What happens |
|---|---|
| Pipelines | No pipeline runs, whether saved or in a live release. Requests go to their server unchanged. A site with no server behind it answers 404, unless a test answers. Schedules and queue triggers stop, and messages wait in their queues. A simulation run that prepares its requests with a pipeline ends. Releases on an environment's git branch are read once it is on again. |
| Releases | The **Releases** tab goes away from Pipelines, and with it the release columns, the release settings of an environment and the **Git repository** entry. Everything saved is live, as it already was. |
| Tests | Mocks stop answering, so those requests reach the real server. Checks on traffic and scheduled runs stop. |
| Resources | The pages, API and tools go away. Pipelines keep reading the records. |
| Simulator | Off from the start. [Replay](replay.md) sends requests as recorded or edited: it offers no pipeline to prepare them and no **Save request**, and the Tests page has no **Saved requests** and no [**Simulations**](simulations.md) tab. A run that goes is stopped. The monitor has no **Simulation** filter. |
| Systems | The Systems and People pages go away, and mail to a system's address is not taken in. Mail about what is written on a system stops. |
| Specs | The pages go away. Tests linked to scenarios keep running. |
| Requests | Requests, tasks and guest pages go away, and their mail stops. A release that waits for a yes keeps waiting. |
| Alerts | No rule is checked, nobody is told, and "Raise an alert" steps do nothing. |
| Assistant | The same switch as on the [assistant's settings](assistant.md). |
| Observatory | Only hidden here: its runs belong to the installation. |

Releases can only be turned off when it decides nothing about traffic.
While release control is on, or an environment runs a release, the page
says what to change first and offers no way past it, so turning it off
never changes what a request meets. Release control itself is still
switched on the [**Releases**](app:/pipelines?pipelines_tab=releases) tab
([releases](pipelines.md#releases)). With Pipelines off, Releases is off
too.

With Pipelines off, a request to a pipeline with an
[access block](pipelines.md), or to an API that checks access, is refused
with 503 instead of being let past the check. A check that a step inside a
pipeline makes, such as a script, is not made, and the request goes through.

## Settings groups

**Overview**, **Settings**, **Privacy**, **Rate limits**, **Auto-mock
and staleness**, **Performance**, **Storage** and **Display** edit the
tenant's settings in place: every field is editable as soon as the page
opens. A field whose saved value is not the default says **not default**
beside its label. A field you change says **edited** and gets a blue edge
on its left, and a bar appears at the bottom of the window with the
number of unsaved changes, **Review**, **Discard** and **Save**.
**Review** lists each change with the saved value and the new one; for a
list of lines, what was added and removed.
**Save** writes every changed card, each through its own update, and
toasts "Settings saved". A card whose save is refused shows the reason
in a red box at its top, is brought into view and keeps your edits; the cards that saved keep
theirs, the bar names the cards not saved, and the toast says which went
through. A group has one bar for all of its settings, which stays at the
bottom while you scroll or go to another of its sections. Picking another
group while there are unsaved changes asks
**Discard your unsaved changes and open …?** in the bar (**Keep
editing** / **Discard and leave**), and reloading or leaving for another
screen asks the browser's own question.

In **Proxy**, **Testing** and **Operations**, the choice beside the find
box shows **All** of the group, or only the settings **Not default** or
**Unsaved**. The rest is only out of sight: **Save** still writes every
change on the page.

A card that says **Applies at once**, such as **Certificate Verification
Mode**, has no **Save**: each choice in it is saved as you make it.

Under each field is one line of help. **More** opens the longer
explanation and any warning about what the setting costs; a number
field names its default beside its label. Some groups are edited
elsewhere:

| Group            | Edited on                                       |
|------------------|-------------------------------------------------|
| Basic            | **Basic information** card on **Overview**      |
| Masking          | **Data masking** and **Data redaction** cards on **Privacy**; what the assistant may read on the **Assistant** card ([assistant](assistant.md#what-the-agent-may-read)) |
| Recording        | **Recording** and **Resilience** cards on **Settings**; **Large payload file storage** on **Storage** |
| Protocol         | **Protocols and bodies** and **Resilience** cards on **Settings**; verification fields on [**Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification) |
| Retention        | **Retention Policies** card on [**Storage**](app:/tenants/{tenant}?tenants_tab=storage), with its own **Edit** |
| Rate limits      | [**Rate limits**](app:/tenants/{tenant}?tenants_tab=rate_limits) (gated) |
| Connection pool  | **Connection pools** card on [**Performance**](app:/tenants/{tenant}?tenants_tab=performance) |
| Storage          | **Body size limits** card on **Storage**        |
| Monitor          | **Monitor and search** card on [**Display**](app:/tenants/{tenant}?tenants_tab=display) |
| Pipeline store   | **Store and cache** card on **Performance**; a store's own settings on the [**Stores**](app:/pipelines?pipelines_tab=stores) tab of Pipelines |
| Pipeline triggers | **Pipeline triggers** card on **Performance**; the triggers themselves on the [**Triggers**](app:/pipelines?pipelines_tab=triggers) tab of Pipelines |
| Async runs       | **Async runs** card on **Performance**; see [Async runs](#async-runs) |
| Connection quota | No card; the `update_tenant_connection_quota` MCP tool or the API |
| Testing          | [**Auto-mock and staleness**](app:/tenants/{tenant}?tenants_tab=automock); the tests default on the **Tree views** card |
| Tree views       | **Tree views** card on **Display**              |
| Reverse proxy    | [**Sites**](app:/tenants/{tenant}?tenants_tab=reverse_sites) |

Every write from the page authorises the `tenant_admin` role and goes
through the tenant's general update action, except the **Sites**
switch and the token lifetime on **Tokens**, which use the
reverse-proxy group's own.
The MCP settings tools write one group each — `update_tenant_basic`,
`update_tenant_masking` and so on through `update_tenant_reverse_proxy`
— through the group's own action, which is what the
[settings history](#history) records as the action name. The
[export](import-export.md#exporting) carries every group except Basic:
the tenant's name, slug and disabled flag never leave with a settings
file.

### Gated groups and a licence lapse [pro]

On a licensable installation the installation's
[License card](admin-users-and-tenants.md#the-licence-key) sits on
[**Overview**](#overview), below the **Basic information** card, editable
only by a super admin and read-only for everyone else.

Four sets of fields are gated by licensing: the rate limits
(`rate_limiting`), per-table retention with the partition
interval and cleanup cadence (`advanced_retention`), the staleness
knobs (`advanced_staleness`) and **Allow filtering on masked data**
(`masking_access`, see [Masking](#masking)). The **Rate limits** page
is not in the navigation without its feature unless the tenant still
stores a limit; the other gated fields are hidden or disabled inside
their card.

The gate only refuses a change that moves a field *away from* its
default, so after a licence lapse a write that puts a field back to its
default still goes through and a downgraded tenant is never locked into
settings it can no longer edit. What a lapse does to the values
already stored differs: per-table retention, the cleanup cadence and
the partition interval stop applying until the feature is back, while
stored rate limits stay in force. For as long as one is stored the
**Rate limits** page lists the stored limits read-only, with a notice,
instead of fields, with **Reset to defaults**, which turns rate limiting
off, removes every limit and clears the persisted-counter flags. It asks
for confirmation, the limits cannot be set again without the feature,
and once everything is back at its default the page is gone.
`update_tenant_rate_limits`, the JSON:API and an import do the same. In `update_tenant_rate_limits` a limit set to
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

The [**Basic information**](app:/tenants/{tenant}?tenants_tab=overview)
card on **Overview** holds the **Tenant name** — required, at most 255
characters and unique across the installation — its **Slug** (below),
and shows the **Tenant ID** with a copy button. The `disabled` flag
belongs to the same group but is flipped by **Disable tenant** /
**Enable tenant** in the page's [**Actions** menu](#super-admin-controls).
Fields: [Basic](reference-settings.md#basic); the slug is not a setting
and is not listed there.

### The slug

The **Slug** is the short name the installation's own config files use
for the tenant: lower-case letters, digits and dashes, starting with a
letter or digit, at most 63 characters, unique across the installation.
The tenant's id differs from one installation to the next and its name
is free text, so a config that names the slug means the same tenant
everywhere. A new tenant's slug comes from its name (`Acme Café Ltd`
becomes `acme-cafe-ltd`, with `-2` added when that is taken).
Only a super admin changes it, on **Overview** (for anyone else the
field is read-only), and not through the MCP settings tools or a
settings import. A change breaks every config that names the old slug
until that config is changed too.

A plugin host (the Camel and Command steps) belongs to one tenant, and
its configuration names that tenant by slug. A host whose slug no tenant
has does not start, and starts within half a minute of a tenant getting
that slug. A host already running keeps its tenant until it restarts.

## Masking

Masking hides values when they are shown; redaction removes them before
the exchange is stored.
[**Data masking**](app:/tenants/{tenant}?tenants_tab=privacy), on the
**Privacy** page, takes header names, query parameter names and body
regex patterns, one per line, with the installation's defaults as
placeholders and a **Fill in the defaults** button that fills the three
boxes from them (an unsaved change, like any other). Masking applies
to everything that shows recorded data, for everyone who does not act
as an Administrator of the tenant; see
[who sees the recorded values](recording.md#who-sees-the-recorded-values).
A body stored on disk (above the installation's inline threshold,
`ALTERNERA_BODY_INLINE_THRESHOLD_BYTES`) is masked whole before its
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
values: keeping masked values out of search is not covered by
licensing.", a stored value is left as it is and ignored, and the rest
of the page saves as usual.

Off costs search time, which the switch's **More** says too. A body search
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

**Data redaction**, below it, has the same three lists behind **Redact
before storing**. While the box is unticked the lists are locked,
**Fill in the defaults** is disabled and the help line says so; the
shipped defaults for redaction are empty, so on a stock installation
it clears the boxes. Redacted values are stored as `[REDACTED]`.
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
config only by default), set on the
[**Assistant**](app:/tenants/{tenant}?tenants_tab=assistant) group's Settings page under
**What it may read of recorded traffic**; see
[the assistant](assistant.md#what-the-agent-may-read). Fields:
[Masking](reference-settings.md#masking).

## Recording

The recording mode and host lists are on the
[**Recording**](app:/tenants/{tenant}?tenants_tab=settings) card of the
**Settings** page.
**Record all** records everything except the **Passthrough hosts**, which
pass through without TLS interception or recording — use it for
certificate-pinned apps and telemetry endpoints; **Record selected**
records only the **Recorded hosts**. Only the list for the current mode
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
The **Large payload file storage** card on the
[**Storage**](app:/tenants/{tenant}?tenants_tab=storage) section lists domain
patterns, in the same syntax, whose bodies above the inline threshold
(64 KB unless the installation sets
`ALTERNERA_BODY_INLINE_THRESHOLD_BYTES`) are written to files
instead of being truncated at that size, while the tenant is within its
[storage limit](storage-and-retention.md#storage-limits). A pipeline's
[Configuration step](pipelines.md#the-configuration-plugin) can replace
the list for the exchanges it matches (**Large bodies**), and can turn
recording off for them (**Record exchange**).

**Database outage**, the radio group on the **Resilience** card of the
**Settings** page, decides what the tenant's traffic does while
the recording database is unreachable and a recording buffer is above
its high mark; below the high mark nothing differs between the four
choices. **Back pressure** (the default) holds the traffic until the
database returns, so nothing goes unrecorded. **Pass traffic
unrecorded** lets the traffic through unrecorded, counts what was shed
and raises a notification saying how many when the database returns.
**Refuse traffic** passes nothing: requests, and `CONNECT` tunnels to
hosts that are passed through, are refused with a 503 and a
`Retry-After` before any upstream is dialled, so clients see a quick
refusal instead of a stall; what is already in flight is shed as under
**Pass traffic unrecorded**. While it lasts, the monitor's
[**HTTP**](app:/monitor?monitor_tab=http) tab shows how much has gone
unrecorded or been refused so far.

**Spool to disk** lets the traffic go on and writes its recordings to
disk, encrypted; they are stored when the database is back. It also takes
what a database that is only slow cannot keep up with. It needs the
installation's [Database offline mode](database-offline-mode.md), which a
super admin turns on; until then it works as **Back pressure**, and the
option says so. WebSocket messages are not written to disk: they wait in
memory, and their traffic is held when it is full. With **Spool to disk**
chosen, **If the disk fills** asks what the traffic does when the disk
takes no more: **Back pressure** (the default), **Pass traffic
unrecorded** or **Refuse traffic**, which mean the same as above.

Over the API and the MCP tool `update_tenant_recording` the
fields are `database_outage_policy` with the values `hold` (Back
pressure), `pass`, `refuse` and `spool`, and `spool_full_policy` with
`hold`, `pass` and `refuse`; the default of both is `hold`.

**Close a WebSocket session when its recording stops**, the checkbox
below the host list on the **Recording** card (off by default),
decides what happens to a WebSocket session when its recording stops: a
frame the recorder cannot follow (a malformed one, an oversized or split
control frame, a frame type the protocol does not define, a continuation
with nothing to continue), or compressed data that inflates past the
recorder's ceiling.
Off, the proxy keeps relaying the session and the rest of it goes
unrecorded; the session row names the reason under **Recording Stopped**
(see [WebSocket sessions](monitor-tabs.md#websocket-sessions)). On, the
proxy closes the session at that point, so nothing is relayed that was
not recorded; the client sees the connection close. Over the API and the MCP tool
`update_tenant_recording` the field is
`websocket_close_on_recording_stop`. Fields:
[Recording](reference-settings.md#recording).

**Correlation header** (empty by default) names the one request header
whose value ties an inbound request to the backend calls made for it, for
an integration that passes on an id of its own instead of a
`traceparent`. Each exchange records its value, at both proxies
([correlation IDs](recording.md#correlation-ids)). The name is stored in
lower case. Headers that hold credentials, that belong to the connection
or the trace, or that start with `alternera-` or `x-forwarded-` are
refused. Over the API and the MCP tool `update_tenant_recording` the
field is `correlation_header`.

**Send a traceparent on pipeline calls**, on the **Resilience** card
(off by default), makes the calls a pipeline's Request step makes carry the
exchange's trace as a W3C `traceparent` header, so the services they call
can match their logs to the proxy's recordings
([traces](recording.md#traces)). A Request step's own **Send traceparent**
choice overrides it, and a
[Configuration step](pipelines.md#the-configuration-plugin) can replace it
for the requests its pipeline matches. The setting leaves the client's forwarded request
alone; a reverse site gives it one with **Send traceparent**
([reverse proxy](reverse-proxy.md#trace-and-timing-headers)).
Over the API
and the MCP tool `update_tenant_recording` the field is
`pipeline_calls_send_traceparent`.

## Protocol

The [**Protocols and bodies**](app:/tenants/{tenant}?tenants_tab=settings)
card of the **Settings** page decides what the proxy will speak. The
inbound protocols are a row of chips, each on (filled, with a check
mark) or off: **HTTP/1.1**, **HTTPS/1.1**, **HTTP/2 cleartext (h2c)**,
**HTTP/2 (h2)**, **WebSocket (ws)** and **WebSocket Secure (wss)**; the
outbound row has the first four. Neither list may be empty, ws needs
HTTP/1.1 and wss needs HTTPS/1.1.

A request the protocol settings do not allow is refused:

| The request | Status | Body |
|-------------|--------|------|
| Arrives on an inbound protocol that is off | 403, since the client can connect another way | "Inbound protocol not allowed for this tenant (inbound_protocol_not_allowed)" |
| Would need an outbound protocol that is off | 502, since the client does not choose that protocol | "Outbound protocol not allowed for this tenant (protocol_not_allowed)" |
| Is refused by the bridging policy | 502 | "Protocol bridge not allowed for this tenant (bridge_not_allowed)" |

The monitor records both 502s as policy refusals, not as an unreachable
upstream.

An HTTP/2 request for an `http://` address first tries HTTP/2 cleartext
(h2c) upstream, since a cleartext connection cannot agree on a version
in advance. A server that answers it with HTTP/1.1 is served over
HTTP/1.1 instead, as long as HTTP/1.1 is on and the **H2 → H1 streaming
bridge** is not Disabled, and the proxy remembers that server for a
minute so the next requests go straight to HTTP/1.1.

Saving a change to either list, or to the bridging policy, clears the
tenant's upstream connection pools at once.

### Request body matching and inspection

The [**Protocols and bodies**](app:/tenants/{tenant}?tenants_tab=settings)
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

#### Allow body matching

While **Allow body matching** is off no request body is held back for
matching: a body condition never holds, so a pipeline or test that has
one never matches.

While it is on, the proxy first matches a request on method, host, path,
headers and query, and only when that shows the body decides which
pipelines apply or which test matches does it read the whole request
body into memory before applying the pipelines. The tests are then
matched on the same body; it is never read twice. Every other request
streams to the upstream as before. A request with no body is matched
against the empty body.

Reading a body for matching holds it in memory, up to the cap, and the
upstream sees nothing until the client has sent the whole body. It
happens for every request that meets the other conditions of a pipeline
or test with a body condition, so give such a pipeline or test as narrow
a method, host and path as possible.

#### Allow body transformations

**Allow body transformations** is on for a new tenant (an older tenant
keeps the value it had) and is the more expensive switch.

While it is off, no pipeline body step runs, and the pipeline's
[Over the limit](pipelines.md#body-size) decides what happens instead:

- **Refuse** (the default): the pipeline fails its first body step with
  `body_unavailable`, so its On error answers or the exchange fails
  closed.
- **Bypass**: the pipeline skips its body steps and lets every body
  stream as it arrives
  ([When the body cannot be held](pipelines.md#when-the-body-cannot-be-held)).

The pipelines' other transformations still apply.

Saving the page with the box unticked while it was ticked asks first
when an enabled pipeline has a body step: the dialog lists the pipelines
whose body steps will fail (Over the limit: Refuse) and those that will
skip them (Bypass), each linking to its editor. **Turn off** saves the
page, **Cancel** saves nothing and leaves the form as you edited it.
Disabled pipelines do not run and are not listed; with no pipeline to
list, the page saves at once.

While it is on, what a body step costs depends on whether it streams:

- A side whose body steps all stream (a Transform with only Replace,
  Append and Prepend, a Script with `each`, a Map over the root array)
  is changed as it passes and sent with its length left open.
- Any other body step holds the body, up to the body inspection cap or
  the pipeline's own body limit, in memory up to the spool threshold and
  on disk past it: it is decoded (gzip, deflate, br, zstd), rewritten,
  compressed again with its original coding, and only then sent on with
  a new `Content-Length`. The upstream, for a request, or the client,
  for a response, gets nothing until the whole body has arrived, so such
  an exchange loses streaming and gains latency and memory.

A body over the cap, in a coding the proxy cannot decode, a 206 partial
response or a `text/event-stream` response is not held: the pipeline's
**Over the limit** decides, Refuse failing its first body step and
Bypass forwarding the body untouched, and the execution says why. A
request without a body and a HEAD, 204 or 304 response go through as
they are.

#### Body matching cap

**Body matching cap (bytes)** is the largest request body read before
matching. A larger body — a `Content-Length` over the cap, or a chunked
or compressed body that grows past it — is not matched on its content:
body conditions do not match for that request, which is matched on the
rest of its head and forwarded. Nothing is truncated or refused, and
recording is not affected. Over HTTP/2 a body without a `Content-Length`
header is not read for matching either. The same cap bounds the body
read for a mock whose response script reads `req.body`; over it the
script gets `nil`.

Emptying the box writes the default back. The cap cannot exceed
1,048,576 bytes (1 MiB), because the body is held in memory before the
request is forwarded; a larger value is refused when you save. A value
stored before this maximum existed is treated as 1 MiB: the box shows
1 MiB, and the next save of a change on that card stores it.

#### Body inspection cap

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
is refused when you save. A value stored before this maximum existed is
treated as 2 MiB: the box shows 2 MiB, and the next save of a change on
that card stores it.

#### Spool threshold

**Spool threshold (bytes)** decides where a body a pipeline holds for
its body steps waits while they run: in memory up to the threshold, and
past it in a file in the body storage directory, in the tenant's folder
for the day. A lower threshold keeps less in memory per exchange and
writes more to disk. The proxy's limit on the bodies held for pipelines
across all tenants counts a body written to disk only up to the
threshold.

The file is not encrypted; once anything is written to it, only the
operating system user the proxy runs as can read it, so keep the body
storage directory itself closed to other users. The file is removed when
the exchange is done; one left by a proxy process that stopped
mid-exchange is removed by an hourly sweep once nothing has read it for
an hour.

Emptying the box writes the default back; a value under 65,536 or over
1,073,741,824 (1 GiB) is refused when you save. A pipeline's
Configuration step can set another threshold for the requests it
matches.

If the body cannot be written (a full disk, a folder the proxy may not
write), or the proxy's bound on held bodies on disk is reached, the body
is not held: `spool failed` or `held-disk budget` in the pipeline's
execution; see [body size](pipelines.md#body-size).

#### Script cache and pipeline error detail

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
pipeline fails and no try or On error answers:

- **None** (the default) gives the error's code, a fixed message (a Fail
  step's or a script's `fail(...)`'s own message always), the request id
  and an upstream's own error code and status.
- **Pipeline** adds the pipeline and the step that failed and the
  error's own message, for a test tenant whose pipeline authors want to
  go straight to the step.
- **Full** also adds the call a Request step made, its method and URL
  with a secret as its reference, and the upstream's own message.

No level shows the upstream's body or any header. The execution record
holds the whole error whatever the level, and the change is kept in the
settings history like any other.

#### Retries, decompression and bridges

The **HTTP retry policy** select decides which requests the HTTP/1.1
forward path re-sends once, on a fresh connection, when the upstream
drops the connection before answering or a reused connection times out:

| Choice | Methods re-sent |
|--------|-----------------|
| **Disabled** | None |
| **Safe** (the default) | GET, HEAD, OPTIONS and TRACE |
| **Idempotent** (the standard idempotent methods) | Those plus PUT and DELETE |
| **All methods** | Every method |

Only a request without a body is re-sent. A pipeline's [Configuration
step](pipelines.md#the-configuration-plugin) replaces the policy for the
requests it matches.

**Decompress responses** (on by default) decompresses gzip, deflate and
brotli responses so bodies are readable in the monitor and by pipelines;
decompression stops at the installation's 32 MiB ceiling.

Three bridge selects are always shown:

- **H2 → H1 streaming bridge** and **H1 → H2 streaming bridge**: Auto,
  Force on or Disabled.
- **Bridge refusal action**: an error, a 502 whether the bridging policy
  refuses or a bridge is Disabled, or, for HTTP/2 clients, an
  `RST_STREAM` asking them to retry over HTTP/1.1; HTTP/1.1 clients
  always get the 502.

The **Protocol bridging** policy — allow all, same version only,
upgrades only, or an explicit list of eight inbound → outbound pairs —
sits beside them.

Three protocol fields are not on the page:
`outbound_protocol_preference` (one of the triggers that engages the
H1 → H2 bridge automatically), `inbound_protocol_preference` and
`websocket_enabled`, the last two read by nothing on the request path —
WebSockets are gated by ws and wss in the inbound list.

The verification mode and the skip-verification hostnames belong to this
group but are edited on the
[**Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification)
section; see [SSL verification](certificates.md#ssl-verification). Fields:
[Protocol](reference-settings.md#protocol).

## Retention

The retention group — the retention per table, the cleanup cadence and
**Compiled versions to keep** — is edited under **Retention Policies**
on the [**Storage**](app:/tenants/{tenant}?tenants_tab=storage) section,
which keeps its own **Edit** and **Save**.
What each value means, its bounds and defaults, and what is gated are
described under
[retention policies](storage-and-retention.md#retention-policies). The
partition interval is set on the same card but is not part of the
group: `update_tenant_retention` and the export do not carry it.
Fields: [Retention](reference-settings.md#retention).

## Rate limits [pro]

The [**Rate limits**](app:/tenants/{tenant}?tenants_tab=rate_limits)
section is shown only when `rate_limiting` is licensed, or while a tenant
whose licence lapsed still stores limits. Behind
**Enforce rate limits** it takes a ceiling per second, minute, hour,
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

The [**Connection pools**](app:/tenants/{tenant}?tenants_tab=performance)
card on the **Performance** page overrides the installation's upstream
defaults for this tenant; an empty box uses the global default, which
each field names beside its label. For HTTP/1.1 the proxy reads
**Streaming pool size** (1–32 connections per upstream host, default
16; a reverse site's own upstream has a pool of the site's instead, see
[connections to the upstream](reverse-proxy.md#connections-to-the-upstream)),
**Pool timeout** and **Idle timeout**; for HTTP/2 **Connections per host**
(1–50, default 20 — at the limit new streams share the least-loaded
connection; a reverse site can set its own, see
[connections to the upstream](reverse-proxy.md#connections-to-the-upstream)), **Busy threshold** (0.1–1.0, default 0.8 — the share of a
connection's advertised stream limit at which the proxy opens another
connection), **Fall back to HTTP/1.1** (on by default: with every
connection at the limit and full, the request is served over HTTP/1.1
instead of refused) and the HTTP/2 **Idle timeout** (10 s to 15 min,
default 30 s); for both, **Read timeout**, **Upstream connect timeout**
and **Slowest request body** (bytes per second, `0` disables; an
upload below it while the proxy is waiting on the client is answered
408 "Request timeout - request body arrived below the minimum rate").
**Inbound concurrent streams** is rendered disabled with a
"Planned" note; per-tenant enforcement is set installation-wide by
`ALTERNERA_INBOUND_HTTP2_MAX_CONCURRENT_STREAMS`. The legacy
HTTP/1.1 pool size and the HTTP/2 call and queue timeouts, retries and
back-off were retired: the columns remain for stored rows, but they are
no longer shown, exported or read.

### Applying pool changes

Saving a change to this card recreates the pools, as its **More** says:
requests arriving after the save use pools created with the new values,
the existing pools finish the requests they carry and close once idle,
and a pool still busy after 30 seconds is closed anyway. HTTP/2 requests
in flight on it then fail; HTTP/1.1 requests keep their connection and
finish. **Apply now**, at the bottom of the card, asks first and then
closes every pool at once, without the wait. Change these only with a measured reason.
Fields: [Connection pool](reference-settings.md#connection-pool).

## Storage

The [**Body size limits**](app:/tenants/{tenant}?tenants_tab=storage)
card on the **Storage** page holds the two body-size caps: **Max body
size** and **Max WebSocket message size**, in bytes, up to 500 MiB. Empty means the global default (100 MiB
for both), `0` means no limit. Past the cap an HTTP body stops being
collected for the record: its first **Max body size** bytes are kept,
the exchange is marked truncated and forwarding continues (a request
that creates or updates a mock keeps its whole body); a WebSocket message past the cap is still
recorded, cut to the inline threshold and marked truncated. The inline
threshold is installation config, not a field here (see
[recording](#recording)).
Fields: [Storage](reference-settings.md#storage).

## Monitor and search

The [**Monitor and search**](app:/tenants/{tenant}?tenants_tab=display)
card on the **Display** page has two fields. **Max scan rows** (1,000 to 10,000,000; default
1,000,000): whenever a monitor tab has a filter set, the query scans newest-first
and stops at this many rows, showing the times it searched ("Searched
12:03:10 to 12:03:43, the newest N rows") with a link to the
[search page](search.md#simple-search). It applies to the HTTP,
WebSocket sessions, WebSocket messages, SSL errors and pipeline executions
tabs, and caps the API's and MCP's reads of the same tables. The HTTP
tab's [statistics cards](recording.md#http-statistics) stop at the same
number of rows, with or without a filter. Lower it on a busy tenant
whose filtered monitor feels slow.

**Search sort limit** (1,000 to 10,000,000; default 100,000, or the
installation's `sort_row_threshold`) is the largest result set the
[search page](search.md#the-table) sorts by a column other than
**Timestamp**. A larger set stays in Timestamp order, which reads the
id index; any other order sorts the whole set in the database first, so
raise it only as far as those sorts stay quick on the tenant's traffic.
Fields: [Monitor](reference-settings.md#monitor).

## Store and cache

The [**Store and cache**](app:/tenants/{tenant}?tenants_tab=performance)
card on the **Performance** page sets the limits of the [pipeline store](caching-and-store.md)
and of response caching. Store entries are kept in memory on each proxy
instance, are not shared with other instances and are lost when the
instance restarts; the limits apply on each instance separately. An
empty field uses the default, shown as the field's placeholder and
beside its label.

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

## Pipeline triggers

The [**Pipeline triggers**](app:/tenants/{tenant}?tenants_tab=performance)
card on the **Performance** page caps the tenant's
[pipeline triggers](pipeline-triggers.md).

| Field | Range | Default | What it bounds |
|-------|-------|---------|----------------|
| **Trigger runs in flight** | 0 to 1,000 | 20 | The sum of the parallel runs (the loops, for a continuous trigger) over the tenant's triggers that are on, counted once for each place a trigger runs in. |

The cap is checked when a trigger is saved or switched on: a save or a
switch that would take the sum past it is refused with a message saying
so. Lowering the cap leaves the triggers that are on running; it holds
from their next save or switch. 0 lets no trigger be switched on. An
empty field saves the default.
Fields: [Pipeline triggers](reference-settings.md#pipeline-triggers).

## Async runs

The [**Async runs**](app:/tenants/{tenant}?tenants_tab=performance) card
on the **Performance** page caps the runs the tenant's
[Async steps](plugin-async.md) start.

| Field | Range | Default | What it bounds |
|-------|-------|---------|----------------|
| **Async runs in flight per node** | 0 to 10,000 | 50 | The runs of all the tenant's Async steps in flight at once on one node. |

A run holds its slot until it ends or its run timeout passes. An Async
step that finds no slot free fails with `async_full`, or is skipped when
its **If no run slot is free** is **Skip the step**; nothing waits for a
slot. Each node counts its own runs, so a tenant on three nodes can have
three times as many in flight. 0 starts none. An empty field saves the
default.
Fields: [Async runs](reference-settings.md#async-runs).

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
There is no field on the page — the
[**Connection pools**](app:/tenants/{tenant}?tenants_tab=performance)
card's second help icon links here — set it with
`update_tenant_connection_quota` or the API. Fields:
[Connection quota](reference-settings.md#connection-quota).

A connection meets two limits of the installation before the tenant's
quota, and the forward proxy answers both with `503 Service Unavailable
- Too many connections from your IP`. One source address may hold at
most 1,000 open connections (`ALTERNERA_MAX_CONNECTIONS_PER_IP`).
And connections that have not authenticated yet may fill at most half of
the installation's connection limit
(`ALTERNERA_MAX_TOTAL_CONNECTIONS`): below that half nothing is
held back, and once it is full each address is admitted only while it
holds less than its share of it, so a few addresses cannot keep everyone
else out. An address that is registered for a client is not held to
a share. A reverse site can carry a cap of its own on top of the
tenant's quota: see "Capping a site's connections" under
[Sites](reverse-proxy.md#sites).

## Testing

The [**Auto-mock and staleness**](app:/tenants/{tenant}?tenants_tab=automock)
section groups what shapes tests rather than traffic; the tests tree's
default grouping is on the [**Tree views**](#tree-views) card of
**Display**. **Headers left out of a mock**, on the **Tests from
recorded traffic** card, names the response headers never copied into a
mock created from an exchange, matched case-insensitively at creation
time only; `set-cookie` by default, because a recorded one would hand a
captured session to whoever hits the mock. Spies keep every header. The
three **Auto-mock headers** checkboxes, all on by default, allow the
`ALTERNERA-TEST-CREATE`, `-UPDATE` and `-DELETE` request headers;
a switched-off operation is skipped, not refused. They are the tenant's
half of the permission: the headers also need a
[client](members-and-clients.md#creating-a-client) with
**Test-control headers** switched on.

The **Staleness diff ignore rules** and **Assertion ignore rules**
cards are the
tenant-wide versions of the per-test rules on
[test staleness](staleness.md#accepting-and-ignoring): exact header
names, `*` header patterns, JSON paths (quote a dotted key as
`$.["@odata.etag"]`), dotted XML paths and text rules written as
`line:N` or a regex. A text rule that is neither is dropped on save with
a log warning; the other kinds are stored as written and a bad path
simply never matches. Saving retires the staleness candidates the new
rules cover. An assertion ignore path added here applies at once;
removing one takes effect on compiled tests only after a recompile. The
**Staleness checks** card switches checking of mocks and of pipeline
tests on and off, each on its own
([switching checks off](staleness.md#switching-checks-off)). The
five knobs of the **Staleness detection** card appear only when
`advanced_staleness` is licensed; without it checks run on the defaults
([staleness settings](staleness.md#automatic-scanning)). The page ends
with a **Test headers** card whose **More** lists every
`ALTERNERA-*` request header the proxy understands ([header-driven tests](tests.md#creating-tests-with-headers)).
Fields: [Testing](reference-settings.md#testing).

## Tree views

The [**Tree views**](app:/tenants/{tenant}?tenants_tab=display) card
on the **Display** page holds one default grouping per list: the keys its tree view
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
[**Sites**](app:/tenants/{tenant}?tenants_tab=reverse_sites)
section, which shows "Using n of N sites".
`max_reverse_sites` (default 10) caps the tenant's sites at creation
time — the API answers 422 "reverse site limit reached" — and has no
field on the page: set it with `update_tenant_reverse_proxy` or the
API. Lowering it below the current count keeps the existing sites;
`0` allows none. The group's third field, `access_token_lifetime_s`
(60 to 3600 seconds, default 600), is **Token lifetime (seconds)** on the
[**Tokens**](app:/tenants/{tenant}?tenants_tab=tokens)
section; see [tokens from the tenant](reverse-proxy.md#tokens-from-the-tenant). Fields: [Reverse proxy](reference-settings.md#reverse-proxy).

## History [pro]

With `version_history` licensed the tenant page has a
[**History**](app:/tenants/{tenant}?tenants_tab=history) section. Every
update of the tenant writes a version recording the fields that changed
and the action that changed them — `update` for each card a **Save** on
the settings pages writes (one version per changed card),
`update_reverse_proxy` for the **Sites** switch and the token lifetime, `update_masking`, `update_retention` and so on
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
**Disable tenant** / **Enable tenant**. Tick two rows and **Compare Selected** shows how the two change
sets differ, oldest first; a third tick replaces one of the two. **Load
more...** fetches the next twenty.
