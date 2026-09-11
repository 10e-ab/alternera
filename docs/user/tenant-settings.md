---
title: Tenant settings
section: Tenant administration
order: 30
summary: What each group of tenant settings controls, where it is edited, and how settings history works.
verified: "0.1.0"
---

A tenant's settings decide what the proxy records, which protocols it
speaks and how long data is kept. This page walks through the groups;
the field-by-field tables are on the [settings reference](reference-settings.md).

## Settings groups

The tenant page opens on the **Configuration** tab. Each card on it
edits one slice of the settings with its own **Edit** button, and a save
writes only that card's fields. Some groups are edited on other tabs:

| Group            | Edited on                                       |
|------------------|-------------------------------------------------|
| Basic            | **Basic Information** card                      |
| Masking          | **Data Masking Settings** and **Data Redaction Settings** cards |
| Recording        | **Proxy Settings** and **Large Payload File Storage** cards |
| Protocol         | **Proxy Settings** card; verification fields on the **SSL Verification** tab |
| Retention        | **Retention Policies** card on the **Storage** tab |
| Rate limits      | **Rate Limiting** card (gated)                  |
| Connection pool  | **Connection Pool Tuning** card                 |
| Storage          | **Storage & Buffer Tuning** card                |
| Monitor          | **Monitor** card                                |
| Connection quota | No card; the `update_tenant_connection_quota` MCP tool or the API |
| Testing          | **Testing & Auto-Mock** card                    |
| Reverse proxy    | **Reverse Sites** tab (gated)                   |

The tenant page opens only for a member with the `tenant_admin` role
(or a super admin on an installation with `super_admin_bypass`), and
every write authorises the same role. Roles are described under
[members and roles](members-and-proxy-users.md#members-and-roles). The
MCP settings tools write one group each — `update_tenant_basic`,
`update_tenant_masking` and so on through `update_tenant_reverse_proxy`
— and the [export](import-export.md#exporting) carries the same groups.

### Gated groups and a licence lapse

Four sets of fields are gated by licensing: the rate limits
(`rate_limiting`), protocol bridging (`protocol_bridging`), per-table
retention with the partition interval and cleanup cadence
(`advanced_retention`), and the staleness knobs (`advanced_staleness`).
The **Rate Limiting** card is not rendered without its feature; the
other gated fields are hidden inside their card.

The gate only refuses a change that moves a field *away from* its
default: `ReactiveProxy.Licensing.sets_non_default?/3` compares the new
value with the attribute's declared default, so after a licence lapse a
write that puts a field back to its default still goes through and a
downgraded tenant is never locked into settings it can no longer edit.
The MCP tools and the importer apply the same rule, dropping and
reporting the gated fields while the rest of the request lands.

## Basic

The **Basic Information** card holds the tenant's **Name**. The
`disabled` flag belongs to the same group but is set by a super admin on
the admin page's **Tenants** tab; a disabled tenant's traffic is refused
on the next request. Fields: [Basic](reference-settings.md#basic).

## Masking

Masking hides values in the UI; redaction removes them before the
exchange is stored. **Data Masking Settings** takes header names, query
parameter names and body regex patterns, plus a switch allowing monitor
filters on masked values. **Data Redaction Settings** has the same
three lists behind a redaction switch; **Load Defaults** fills them
from the installation's defaults. Mask when a screenshot must not show
a token; redact when the value must never reach the database. See
[masking](recording.md#masking) and [redaction](recording.md#redaction).
Fields: [Masking](reference-settings.md#masking).

## Recording

The recording mode and host lists sit at the bottom of the
**Proxy Settings** card. `record_all` records everything except the
ignored hosts, which pass through without TLS interception or
recording — use it for certificate-pinned apps and telemetry endpoints;
`record_selected` records only the listed hosts. The **Large Payload
File Storage** card lists the domains whose bodies above 64 KB are
written to files instead of being truncated there. Fields:
[Recording](reference-settings.md#recording).

## Protocol

The **Proxy Settings** card decides what the proxy will speak. The
allowed inbound and outbound protocol checkboxes pick from `http1`,
`https1`, `h2c`, `h2` (and `ws`/`wss` inbound); a protocol not ticked
is refused. The retry policy picks which requests may be retried after
a connection error (`safe` by default: idempotent methods only).
Response decompression is on by default so compressed bodies are
readable in the monitor and by rules. The body inspection cap (default
1 MiB) limits how much of a body the streaming path buffers for rules,
mocks and assertions; above it the request is forwarded uninspected.
The bridging fields appear only when `protocol_bridging` is licensed.
The verification mode and the skip-verification hostnames belong to
this group but are edited on the **SSL Verification** tab; see
[SSL verification](certificates.md#ssl-verification). Fields:
[Protocol](reference-settings.md#protocol).

## Retention

Retention is edited under **Retention Policies** on the **Storage**
tab. Without `advanced_retention` one value, the HTTP exchanges
retention, drives every table; with it each table gets its own period,
the partition interval can be daily or monthly instead of weekly, and
the cleanup cadence is tunable. A period is counted in the partition
unit (4 weeks by default, 12 at most) and `0` keeps data forever;
expired data goes away by dropping whole partitions. The compiled
versions to keep are free; the two storage caps in megabytes are stored
but not yet enforced. Mechanics:
[storage and retention](storage-and-retention.md#retention-policies).
Fields: [Retention](reference-settings.md#retention).

## Rate limits

The **Rate Limiting** card is shown only when `rate_limiting` is
licensed. It takes a ceiling per second, minute, hour, day, week and
month for HTTP requests and, separately, for WebSocket messages; an
empty box is no limit for that window. At a ceiling the tenant is not
refused: the proxy switches to passthrough, forwarding without
recording, and resumes once the window resets. Every HTTP request served
that way is counted on the **Rate Limited** card of the monitor's
[Passthrough tab](monitor-tabs.md#passthrough). The
`persist_*` flags that decide which counters survive a restart have no
card and are set through `update_tenant_rate_limits`. Fields:
[Rate limits](reference-settings.md#rate-limits).

## Connection pool

**Connection Pool Tuning** overrides the installation's upstream pool
defaults for this tenant: pool sizes, timeouts, HTTP/2 connection
limits and back-off, fallback to HTTP/1.1 and the minimum inbound body
rate; an empty box uses the global default. Saving a change recreates
the tenant's pools gracefully, so in-flight requests finish on the old
connections. Change these only with a measured reason. Fields:
[Connection pool](reference-settings.md#connection-pool).

## Storage

**Storage & Buffer Tuning** holds the two body-size caps: the largest
HTTP body and the largest WebSocket message body that are stored. Empty
means the global default (100 MB for both), `0` means no limit. Past
the cap the proxy stops collecting the body for the record and keeps
forwarding. The caps are separate from the 64 KB inline threshold of
the [recording](#recording) group. Fields:
[Storage](reference-settings.md#storage).

## Monitor

The **Monitor** card has one field, **Max Scan Rows** (default
1,000,000). The HTTP tab's text filters scan unindexed columns
newest-first and stop at this many rows, linking to the
[search page](search.md#simple-search) when they stop short. Lower it
on a busy tenant whose filtered monitor feels slow. Fields:
[Monitor](reference-settings.md#monitor).

## Connection quota

`max_concurrent_connections` caps the tenant's open proxy connections;
empty or `0` is unlimited. A connection over the quota is answered
`503 Service Unavailable - Connection quota exceeded` and closed. There
is no card: set it with `update_tenant_connection_quota` or the API.
Fields: [Connection quota](reference-settings.md#connection-quota).

## Testing

**Testing & Auto-Mock** groups what shapes tests rather than traffic:
the tree-view label keys, the response headers never copied into a mock
(`set-cookie` by default), and the **Auto-Mock Headers** switches for
the `REACTIVE-PROXY-TEST-CREATE`, `-UPDATE` and `-DELETE` request
headers. **Staleness Diff Ignore Rules** and **Assertion Ignore Rules**
are tenant-wide versions of the per-test rules on
[test staleness](staleness.md#accepting-and-ignoring); the
**Staleness Detection** knobs appear only when `advanced_staleness` is
licensed. Fields: [Testing](reference-settings.md#testing).

## Reverse proxy

`reverse_proxy_enabled` is the tenant-level switch of the
[reverse proxy](reverse-proxy.md#sites), flipped on the **Reverse
Sites** tab; `max_reverse_sites` (default 10) caps the tenant's sites.
Turning the switch on requires the `reverse_proxy` feature; turning it
off is always allowed. Fields: [Reverse proxy](reference-settings.md#reverse-proxy).

## History [pro]

With `version_history` licensed the tenant page has a **History** tab
headed **Settings History**. Every update of the tenant writes a
version recording the fields that changed, the action that changed them
(`update_masking`, `update_retention`, …) and the user who made it.
Each row shows the action, how many fields changed and when; expanding
it lists the changed fields with their new values. **Restore this
version** writes those values back through a normal update — a new
version, not a rewind. Tick two rows and **Compare Selected** shows the
fields that differ; **Load more...** fetches the next twenty.

## Screenshots

![Tenant settings](images/tenant-settings-light.png#gh-light-mode-only)
![Tenant settings](images/tenant-settings-dark.png#gh-dark-mode-only)

![Tenant settings group](images/tenant-settings-group-light.png#gh-light-mode-only)
![Tenant settings group](images/tenant-settings-group-dark.png#gh-dark-mode-only)
