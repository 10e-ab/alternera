---
title: System notifications
section: Installation administration
order: 41
summary: How the proxy reports problems with itself, and how the health check behind them works.
verified: "0.9.0"
---

The proxy watches itself. When something is wrong with the node — not
with a tenant's traffic, but with the process, the host or a dependency
it needs — it records a persistent **system notification** that an
operator sees in the UI, instead of only writing a line to
`logs/error.log` that nobody is tailing. Seeing them in the UI is
gated; the [health check](#health-checks) that finds most of them
answers an external monitor on every installation. Tenant-level notifications
(certificate expiry, API keys, failing triggers and so on) are a
separate thing; see
[Notifications](notifications.md#tenant-notifications).

## Installation notifications [pro]

System notifications belong to the installation, not to any tenant, so
only super admins see them (with the `super_admin_bypass` feature — see
[Super admins](admin-users-and-tenants.md#super-admins)). Tenant users
never see them, and neither the JSON:API nor the MCP tools return them.
The one exception is the `license` category: the licence card is every
super admin's to fix, so a super admin without the gate still sees and
may acknowledge those rows, and their link leads to the licence card the
account can reach.

- **The banner** — a super admin sees the unacknowledged notifications as
  coloured banners at the top of every page, three at a time with a line
  counting the rest, alongside their tenant's own. Red is an error, amber
  a warning. The X acknowledges the row for every super admin. It updates
  live: a notification raised or cleared by a monitor appears without a
  reload.
- [**Admin → Notifications**](app:/admin?admin_tab=notifications) —
  the **Installation-wide** list holds all of them, including acknowledged
  and recovered ones, with the message, when it was created, recovered and
  acknowledged (and by whom), and a link where the producer offered one;
  pending rows come first, then the worst severity. The counter next to
  the heading counts the pending rows. Each row has an **Acknowledge** and
  a **Delete** button. **Nothing to report** is the normal, healthy state.

### Acknowledged, recovered, revived

- **Acknowledging** silences a notification you already know about. The
  condition may still be true; the row stays in the list marked
  **Acknowledged** and leaves the banner.
- **Recovering** is automatic, when the condition stops being true. The
  row is marked **Recovered** with the time and kept, so an operator who
  was away can still see that something broke and came back.
- **A recurrence revives it.** If the same condition returns, the row
  becomes active again — unacknowledged, back in the banner. That is what
  makes acknowledging safe: silencing a problem cannot blind you to its
  next occurrence.

Recovered and acknowledged notifications are deleted 30 days later by
the hourly cleanup job. One describing a live, unacknowledged condition
is never deleted, however old.

### What raises one

| Reference | Severity | Raised when | Recovers when |
|---|---|---|---|
| `system:ports_not_draining` | error | The node's open-port count stayed above the critical threshold for the whole sustained window (default 20 samples 30 s apart, about 10 minutes) | A sample dips below the critical threshold — the count is draining, so the claim is no longer true |
| `system:health:database` | error | Any of the four database pools fails a `SELECT 1` | The check passes again |
| `system:health:os` | warning | CPU load per core, available memory, free swap or disk usage past its threshold on two consecutive checks | The check reports UP |
| `system:health:beam` | warning | Process, port, ETS or atom counts near their limits, or binary memory above its threshold, on two consecutive checks | The check reports UP |
| `system:health:oban` | error / warning | A failed job-stats query is DOWN; a queue backlog older than the threshold on two consecutive checks is DEGRADED | The check reports UP |
| `system:health:proxy_listener` | error | The proxy listener process is missing, shutting down or has no accept workers | The check reports UP |
| `system:health:recording_buffers` | error / warning | A missing recording-buffer table is DOWN; a deep queue on two consecutive checks is DEGRADED | The check reports UP |
| `system:token_signing_secret:short` | warning | `TOKEN_SIGNING_SECRET`, which signs every sign-in, password-reset and confirmation token, is shorter than 32 bytes; checked once when the server starts | The server starts with a secret of at least 32 bytes (every user signs in again after the change) |
| `cert_expiry:endpoint_cert:<id>` | warning / error | The certificate the secure forward-proxy port serves is within 30 days of expiry (error at 7), checked about once a day. With `SECURE_INGRESS_CERTFILE` set that is the operator's file: the reference ends in `operator_supplied`, the message names the file, and the notification stands until the file is replaced. Otherwise it is the certificate the proxy provisioned itself, which it renews in the same run | The next check finds the served certificate more than 30 days from expiry: the file was replaced, or the proxy's own certificate was renewed |
| `license_expiry` | warning / error | The licence key is within 30 days of expiry (error at 7), in its grace period, expired, or rejected; checked every four hours | The key is renewed or removed |
| `api_key_expiry:<id>` | warning / error | An installation-wide (tenant-less) API key is within 30 days of expiry (error at 7) | The key is revoked, deleted or regenerated |
| `recording_outage` | warning | The recording database came back after an outage during which tenants whose database outage policy passes or refuses traffic shed recordings; the message counts them per tenant, and each such tenant gets a row of its own | Never by itself: it reports what already happened, so acknowledge it |
| `recording_spool_filling:<instance>` | warning | The recordings on a node's disk, in [Database offline mode](database-offline-mode.md), take more than 80 % of their limit | They take less than 70 % |
| `pipeline_store_too_large:<tenant>:<store>` | warning | A [persistent store](caching-and-store.md#where-reads-are-answered) has grown too large to hold in memory: it is read from the database and refuses during an outage | It fits again, or its settings need no copy |
| `recording_spool_stored:<instance>` | info | The recordings that were on a node's disk have been stored; the message counts the records (requests, connections, and the runs of pipelines and tests) and says whether the database had been away, and each tenant they belong to gets a row of its own | Never by itself: it reports what already happened, so acknowledge it |
| `storage_disk_low` | error | The disk for recorded bodies has less free space than is to be kept (5 GB by default), so large bodies are cut short in every tenant; checked every 15 minutes | There is room again |
| `trusted_roots_dropped` | error | Mozilla's list of removed roots names a root the installation still trusts, under the default policy that flags rather than turns off such roots | The root is turned off or blocked |
| `trusted_roots_auto_disabled` | warning | Under the policy that turns removed roots off, the list newly named roots and they were turned off; the message names them | Never by itself; a later run that turns more roots off raises it again, unacknowledged |

Each condition owns its reference, so they raise and clear
independently: a recovered database does not silence a still-dead
listener.

A proxy holds connections, so a port spike is its job; the sustained
window exists so that only a count which never drains counts as a leak.
Its settings, and the environment variables that override them in a
release:

| Setting | Default | Environment variable |
|---|---|---|
| `socket_check_interval_ms` | 30 000 | — |
| `socket_warning_threshold` | 500 | `ALTERNERA_SOCKET_WARNING_THRESHOLD` |
| `socket_critical_threshold` | 1 000 | `ALTERNERA_SOCKET_CRITICAL_THRESHOLD` |
| `socket_sustained_samples` | 20 | `ALTERNERA_SOCKET_SUSTAINED_SAMPLES` |
| `socket_monitor_notifications` | `true` | `ALTERNERA_SOCKET_MONITOR_NOTIFICATIONS` |

Setting the last one to `false` keeps the log lines but stops the
notification.

### What this cannot tell you

A total database outage cannot raise a notification about itself:
notifications are rows in the main database, and if that is down there
is nowhere to write them. The failure is logged, `GET /up` keeps
answering (it touches no database), and `GET /health` still answers
`503` with the database marked `DOWN` for an external monitor. Once the
database is back, the next check raises a notification for whatever is
still wrong.

## Health checks

One implementation answers two callers, so the endpoint and the
notifications can never disagree:

- `GET /health` renders it for an external monitor. It runs real
  database queries and OS probes, so it is gated by a bearer token: set
  `HEALTH_CHECK_TOKEN` and send it as `Authorization: Bearer <token>`.
  With no token configured every request is rejected, as is a wrong one,
  with `401` and `{"status":"unauthorized"}`. It is not a load-balancer
  probe — that is `GET /up`, unauthenticated and cheap, and the only path
  a production release serves over plain HTTP.
- A background job runs the same check every 5 minutes and turns what it
  finds into [installation notifications](#installation-notifications).

Every dependency, and the overall verdict, is one of three states:

| Status | Meaning | HTTP status of `/health` |
|---|---|---|
| `UP` (overall `OK`) | Healthy | 200 |
| `DEGRADED` | Resource pressure: the service works, but something needs attention | 200 — read the body |
| `DOWN` | A hard failure of something the service cannot work without | 503 |

The dependencies checked:

| Dependency | What is checked | Failure |
|---|---|---|
| Database | `SELECT 1` against each of the four pools (`main`, `traffic`, `oban`, `search`), in parallel with a timeout | DOWN |
| OS | CPU load per core, available memory and swap, disk usage of the configured mounts | DEGRADED |
| BEAM | Process, port, ETS and atom counts against their limits, binary memory, run queue | DEGRADED |
| Oban | Age of the oldest waiting job per queue | DEGRADED; DOWN if the query itself fails |
| Proxy Listener | Listener process, bound port, accept workers, active connections, drain flag | DOWN |
| Recording Buffers | Queue depth of the never-drop recording buffers | DEGRADED; DOWN if a buffer table is missing |

Only the forward-proxy listener is probed: the secure ingress and the
reverse-proxy listeners have no health coverage. A node whose proxy
server is disabled (`DISABLE_PROXY_SERVER=true`) reports the listener
**UP** with a note, and a node marked draining reports it **UP** with a
`draining` flag while `GET /up` answers 503 for the same node, since the
two answer different questions. A probe that itself fails — an
operating-system query that raises — is reported as DEGRADED with an
`error` field, not as DOWN.

The thresholds are `health_check_*` configuration keys read from the
application environment, with no environment variables in a release:

| Key | Default |
|---|---|
| `health_check_cpu_alert_load_per_core` | 2.0 |
| `health_check_memory_alert_available_percent` | 5 |
| `health_check_memory_alert_free_swap_percent` | 10 |
| `health_check_disk_alert_used_percent` | 90 |
| `health_check_disk_mounts` | `["/"]` — a second data volume is not watched unless listed |
| `health_check_beam_alert_process_percent`, `_port_percent`, `_ets_percent` | 80 |
| `health_check_beam_alert_atom_percent` | 50 |
| `health_check_beam_alert_binary_mb` | 500 |
| `health_check_oban_alert_oldest_waiting_seconds` | 300 |
| `health_check_recording_buffer_alert_depth` | 50,000 |

They apply to the endpoint and the notifications alike. The body follows
the usual `/health` shape, with a microsecond timestamp:

```json
{
  "status": "DEGRADED",
  "apiName": "alternera",
  "timestamp": "2026-09-07T10:15:00.123456Z",
  "dependencies": [
    {"name": "Database", "status": "UP"},
    {"name": "OS", "status": "DEGRADED"},
    {"name": "Proxy Listener", "status": "UP"}
  ]
}
```

### Why DOWN is immediate and DEGRADED waits [pro]

A DOWN dependency notifies on the first observation: a database that
stopped answering is not something to sit on. A DEGRADED one notifies
only after two consecutive checks — ten minutes at the default cadence —
unless a notification is already standing, so a dependency that was DOWN
and improves to DEGRADED is updated on the first degraded observation
and reads "on 1 check". CPU load, queue depth and buffer depth all
wobble under normal traffic, and an alarm that fires during normal
operation is one people learn to ignore. UP clears the dependency's
notification.

The consecutive count, together with whether a notification stands and
its last text, lives in memory on the node that ran the check and is
lost on restart, deliberately: a genuinely degraded dependency
re-qualifies within two checks, while a durable count would carry a
stale streak across a deploy that fixed the problem.

### Several instances [pro]

The 5-minute job runs on whichever instance picks it up, so in a
multi-instance deployment the DEGRADED streak may take more than two
checks to accumulate on any one node. Some findings are also true of one
node rather than the installation — the listener process, this BEAM's
memory, this node's buffers — while the notification reference carries
no node identity. A dependency down on one node is raised under the
shared reference, and the next check, run on a healthy node, resolves
it. The `node` field in the notification's metadata records which node
observed it; treat a health notification as "at least one node saw
this" and use `GET /health` per node to find out which. On a single node
none of this applies.
