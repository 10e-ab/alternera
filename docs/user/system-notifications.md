---
title: System notifications
section: Installation administration
order: 41
summary: How the proxy reports problems with itself, and how the health check behind them works.
verified: "0.1.0"
---

The proxy watches itself. When something is wrong with the node — not with
a tenant's traffic, but with the process, the host or a dependency it
needs — it records a persistent **system notification** that an operator
sees in the UI, instead of only writing a line to `logs/error.log` that
nobody is tailing. Tenant-level notifications (certificate expiry, staleness
findings and so on) are a separate thing; see
[Notifications](notifications.md#tenant-notifications).

## Installation notifications [pro]

System notifications belong to the installation, not to any tenant, so they
are shown only to super admins (with the `super_admin_bypass` feature — see
[Super admins](admin-users-and-tenants.md#super-admins)). Tenant users never
see them, and neither the JSON:API nor the MCP tools return them.

- **The banner** — a super admin sees every unacknowledged notification as a
  coloured banner at the top of every page, alongside their tenant's own.
  Red is an error, amber a warning. It updates live: a notification raised
  or cleared by a monitor appears without a reload.
- **Admin Panel → Notifications** — the **Installation-wide** list holds all
  of them, including acknowledged and recovered ones, with the message, when
  it was created, recovered and acknowledged (and by whom), and a link where
  the producer offered one. The counter next to the heading is the total.
  Each row has an **Acknowledge** and a **Delete** button. **Nothing to
  report** is the normal, healthy state.

### Acknowledged, recovered, revived

- **Acknowledging** silences a notification you already know about. The
  condition may still be true; the row stays in the list marked
  **Acknowledged** and leaves the banner.
- **Recovering** is automatic, when the condition stops being true. The row
  is marked **Recovered** with the time and kept, so an operator who was away
  can still see that something broke and came back.
- **A recurrence revives it.** If the same condition returns, the row becomes
  active again — unacknowledged, back in the banner. That is what makes
  acknowledging safe: silencing a problem cannot blind you to its next
  occurrence.

Recovered and acknowledged notifications are deleted 30 days later by the
hourly cleanup job. One describing a live, unacknowledged condition is never
deleted, however old.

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

Each condition owns its reference, so they raise and clear independently: a
recovered database does not silence a still-dead listener. The Notifications
tab also carries the installation's own certificate warnings, such as the
secure forward-proxy endpoint certificate nearing expiry.

A proxy holds connections, so a port spike is its job; the sustained window
exists so that only a count which never drains counts as a leak. Its
settings, and the environment variables that override them in a release:

| Setting | Default | Environment variable |
|---|---|---|
| `socket_check_interval_ms` | 30 000 | — |
| `socket_warning_threshold` | 500 | `REACTIVE_PROXY_SOCKET_WARNING_THRESHOLD` |
| `socket_critical_threshold` | 1 000 | `REACTIVE_PROXY_SOCKET_CRITICAL_THRESHOLD` |
| `socket_sustained_samples` | 20 | `REACTIVE_PROXY_SOCKET_SUSTAINED_SAMPLES` |
| `socket_monitor_notifications` | `true` | `REACTIVE_PROXY_SOCKET_MONITOR_NOTIFICATIONS` |

Setting the last one to `false` keeps the log lines but stops the
notification.

### What this cannot tell you

A total database outage cannot raise a notification about itself:
notifications are rows in the main database, and if that is down there is
nowhere to write them. The failure is logged, `GET /up` keeps answering
(it touches no database), and `GET /health` still answers `503` with the
database marked `DOWN` for an external monitor. Once the database is back,
the next check raises a notification for whatever is still wrong.

## Health checks

One implementation answers two callers, so the endpoint and the
notifications can never disagree:

- `GET /health` renders it for an external monitor. It runs real database
  queries and OS probes, so it is gated by a bearer token: set
  `HEALTH_CHECK_TOKEN` and send it as `Authorization: Bearer <token>`. With
  no token configured every request is rejected. It is not a load-balancer
  probe — that is `GET /up`, unauthenticated and cheap.
- A background job runs the same check every 5 minutes and turns what it
  finds into the notifications above.

Every dependency, and the overall verdict, is one of three states:

| Status | Meaning | HTTP status of `/health` |
|---|---|---|
| `UP` (overall `OK`) | Healthy | 200 |
| `DEGRADED` | Resource pressure: the service works, but something needs attention | 200 — read the body |
| `DOWN` | A hard failure of something the service cannot work without | 503 |

The dependencies checked:

| Dependency | What is checked | Failure |
|---|---|---|
| Database | `SELECT 1` against each of the four pools (main, traffic, jobs, search), in parallel with a timeout | DOWN |
| OS | CPU load per core, available memory and swap, disk usage of the configured mounts | DEGRADED |
| BEAM | Process, port, ETS and atom counts against their limits, binary memory, run queue | DEGRADED |
| Oban | Age of the oldest waiting job per queue | DEGRADED; DOWN if the query itself fails |
| Proxy Listener | Listener process, bound port, accept workers, active connections, drain flag | DOWN |
| Recording Buffers | Queue depth of the never-drop recording buffers | DEGRADED; DOWN if a buffer table is missing |

The thresholds are the `health_check_*` configuration keys (CPU load per
core, available-memory percent, free-swap percent, disk used percent, BEAM
limit percentages, binary MB, oldest waiting seconds, buffer depth) and
apply to the endpoint and the notifications alike. The body follows the
usual `/health` shape:

```json
{
  "status": "DEGRADED",
  "apiName": "reactive-proxy",
  "timestamp": "2026-09-07T10:15:00Z",
  "dependencies": [
    {"name": "Database", "status": "UP"},
    {"name": "OS", "status": "DEGRADED"},
    {"name": "Proxy Listener", "status": "UP"}
  ]
}
```

### Why DOWN is immediate and DEGRADED waits

A DOWN dependency notifies on the first observation: a database that
stopped answering is not something to sit on. A DEGRADED one notifies only
after two consecutive checks — ten minutes at the default cadence. CPU load,
queue depth and buffer depth all wobble under normal traffic, and an alarm
that fires during normal operation is one people learn to ignore. UP clears
the dependency's notification.

The consecutive count lives in memory on the node that ran the check and is
lost on restart, deliberately: a genuinely degraded dependency re-qualifies
within two checks, while a durable count would carry a stale streak across a
deploy that fixed the problem.

### Several instances

The 5-minute job runs on whichever instance picks it up, so in a
multi-instance deployment the DEGRADED streak may take more than two checks
to accumulate on any one node. Some findings are also true of one node
rather than the installation — the listener process, this BEAM's memory,
this node's buffers — while the notification reference carries no node
identity. A dependency down on one node is raised under the shared
reference, and the next check, run on a healthy node, resolves it. The
`node` field in the notification's metadata records which node observed it;
treat a health notification as "at least one node saw this" and use
`GET /health` per node to find out which. On a single node none of this
applies.

## Screenshots

![System notifications](images/system-notifications-light.png#gh-light-mode-only)
![System notifications](images/system-notifications-dark.png#gh-dark-mode-only)
