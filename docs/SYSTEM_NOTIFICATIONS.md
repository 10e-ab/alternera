# System Notifications

AlterneraProxy watches itself. When it finds something wrong with the node —
not with a tenant's traffic, but with the process, the host, or a dependency
it needs — it records a persistent **system notification** an operator can see
in the UI, instead of only writing a line to `logs/error.log` that nobody is
tailing.

This document covers what raises those notifications, where they appear, how
to tune them, and the one failure they cannot report.

## Where they appear

System notifications are **installation-scoped**: they belong to the node, not
to any tenant, so they are shown only to super admins.

* **Global banner** — a super admin sees unacknowledged system notifications
  as a coloured banner at the top of every page, alongside their tenant's own
  notifications. Red is an error, amber a warning. The banner updates live: a
  notification raised (or cleared) by a monitor appears without a reload.
* **Admin panel** — `/admin?admin_tab=notifications` lists all of them,
  including acknowledged ones, with the full message, metadata and timestamps.
  Acknowledge or delete them there.

Tenant users never see them, and neither the tenant JSON:API nor the MCP tools
return them — both are tenant-scoped by construction.

### Acknowledging vs. recovering

* **Acknowledging** silences a notification you already know about. The
  condition may well still be true; the producer stops re-raising it, and the
  row stays in the admin list marked acknowledged.
* **Recovering** is automatic and happens when the condition stops being
  true. The notification is marked **Recovered** and kept: it leaves the
  banner, but stays in the admin list with the time it recovered, so an
  operator who was away can still see that something broke and then came
  back.
* **A recurrence revives it.** If the same condition returns, the row becomes
  active again — unacknowledged, back in the banner. This is what keeps
  acknowledging safe: silencing a problem cannot permanently blind you to its
  next occurrence.

Recovered and acknowledged notifications are deleted after 30 days. One
describing a live, unacknowledged condition is never deleted, however old.

This is how every producer behaves — the resource monitors, the health check,
and the certificate and API-key expiry checkers alike. A renewed certificate
or a replaced API key leaves its warning behind as recovered history, and if
the same certificate or key later approaches expiry again, the notification
comes back rather than being swallowed by the earlier acknowledgement.

## What raises a notification

| Reference | Severity | Raised when | Marked recovered when |
|---|---|---|---|
| `system:ports_not_draining` | error | The open-port count stayed above the critical threshold for the entire sustained window (default: 20 samples × 30 s ≈ 10 min) | The count drops back to the warning threshold or below |
| `system:health:database` | error | Any of the four repos (main, traffic, oban, search) fails a `SELECT 1` | The check passes again |
| `system:health:os` | warning | CPU load per core, available memory, swap, or disk usage past its alert threshold on two consecutive checks | The check reports UP |
| `system:health:beam` | warning | Process / port / ETS / atom counts near their limits, or binary memory above the alert, on two consecutive checks | The check reports UP |
| `system:health:oban` | error / warning | A failed stats query is DOWN (error); a queue backlog past the alert age on two consecutive checks is DEGRADED (warning) | The check reports UP |
| `system:health:proxy_listener` | error | The listener process is missing, shutting down, or has no running accept workers | The check reports UP |
| `system:health:recording_buffers` | error / warning | A missing buffer table is DOWN (error); a queue depth past the alert on two consecutive checks is DEGRADED (warning) | The check reports UP |

Each condition owns its reference, so they raise and clear independently — a
recovered database does not silence a still-dead listener.

## Why DOWN is immediate and DEGRADED waits

A **DOWN** dependency notifies on the first observation. A database that
stopped answering is not something to sit on.

A **DEGRADED** dependency notifies only after **two consecutive** checks —
ten minutes at the default cadence. CPU load, queue depth and buffer depth all
wobble under normal traffic, and an alarm that fires during normal operation
is one people learn to ignore. The same reasoning drives the port monitor's
sustained window: a proxy holds connections, so a spike is its job; a count
that never drains is a leak.

## The health self-check

`AlterneraProxy.Workers.HealthCheckWorker` runs every 5 minutes on the
`maintenance` queue and evaluates exactly the same checks as `GET /health` —
they share one implementation (`AlterneraProxy.Monitoring.HealthCheck`), so the
endpoint and the notifications can never disagree.

The worker calls that module directly rather than requesting its own endpoint:
`/health` is bearer-token gated and fails closed when `HEALTH_CHECK_TOKEN` is
unset, so a self-request would silently 401 on most installations — and it
would stop working in exactly the situation worth reporting.

`GET /health` is unchanged and remains the interface for an external monitor.

### Multi-instance deployments

Oban runs each tick on whichever node picks up the job, so the
consecutive-DEGRADED count — which lives in memory, per node — may take more
than two ticks to accumulate on any single node. DOWN notifications are
unaffected. The count also resets when a node restarts, which is deliberate: a
genuinely degraded dependency re-qualifies within two checks, and a durable
count would keep a stale streak across a deploy that fixed the problem.

**Known limitation — node-local findings are filed installation-wide.** Some
of what the check reports is true of one node rather than the installation:
the proxy listener process, this BEAM's memory and process counts, this
node's recording buffers. The notification reference (`system:health:<dep>`)
carries no node identity, and the job is deduplicated cluster-wide, so:

* a dependency that is down on node A is raised under the shared reference;
* the next tick may execute on node B, where the same dependency is healthy;
* node B's run resolves the row, and the banner shows it as recovered while
  node A is still broken — until a tick lands on node A again, which checks
  whether the row still stands and raises it again when it does not.

The reverse also holds — a single sick node keeps raising a row that reads as
though it were installation-wide. The `node` field in the notification's
metadata records which node actually made the observation, so the row can be
read correctly, but it does not stop the flip-flop. Treat health notifications
in a multi-node deployment as "at least one node saw this", and use
`GET /health` per node to find out which. On a single-node installation —
which is the common case — none of this applies.

Closing this properly means running the check on every node rather than once
per cluster, and giving node-local dependencies per-node references. That is a
change to how the check is scheduled, not a tweak to the notification; doing
only half of it (per-node references under a cluster-wide job) would be worse,
leaving rows that no later tick ever clears.

## Tuning

Port monitor (`:alternera_proxy, :monitoring` config):

| Setting | Default | Environment variable |
|---|---|---|
| `socket_check_interval_ms` | 30 000 | — |
| `socket_warning_threshold` | 500 | `ALTERNERA_PROXY_SOCKET_WARNING_THRESHOLD` |
| `socket_critical_threshold` | 1 000 | `ALTERNERA_PROXY_SOCKET_CRITICAL_THRESHOLD` |
| `socket_sustained_samples` | 20 | `ALTERNERA_PROXY_SOCKET_SUSTAINED_SAMPLES` |
| `socket_monitor_notifications` | `true` | `ALTERNERA_PROXY_SOCKET_MONITOR_NOTIFICATIONS` |

Setting `ALTERNERA_PROXY_SOCKET_MONITOR_NOTIFICATIONS=false` keeps the log
lines but stops the notification. (It is off in the test environment, where
the monitor runs for the whole suite.)

Health-check thresholds are the existing `:alternera_proxy,
:health_check_*` keys — CPU load per core, available-memory percent, free-swap
percent, disk used percent, BEAM limit percentages, binary MB, Oban oldest
waiting seconds, recording-buffer depth. They apply to `/health` and to the
notifications alike.

## What this cannot tell you

**A total database outage cannot raise a notification about itself.**
Notifications are rows in the main database; if that is what is down, there is
nowhere to write them. The failure is logged, and the signals that still work
are:

* `logs/error.log` — the health check and the notification producer both log
  every failure.
* `GET /up` — the load-balancer readiness probe. It touches no database by
  design, so it keeps answering.
* `GET /health` — still answers `503` with the database marked `DOWN` for an
  external monitor.

Once the database recovers, the next 5-minute tick raises the notification for
whatever is still wrong.
