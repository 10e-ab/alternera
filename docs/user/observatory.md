---
title: The Observatory
section: Observatory
order: 50
summary: Run the proxy's own system, load, conformance and download suites from the dashboard and read the results.
verified: "0.1.0"
---

The **Observatory** runs the proxy's own test suites against a running
instance and keeps every run: end-to-end system tests, load tests with
proxy-versus-direct numbers, external protocol-conformance suites, and a
large-file download verification. It appears in the navigation bar when the
installation is started with `OBSERVATORY_ENABLED=true`. Any signed-in user
can trigger runs and read results; the **Configuration** tab, where targets
and schedules live, is for super admins.

Runs execute from a **runner**: in a source checkout the tree itself, in a
release the bundle baked into the image. An image built without it shows
**Runner not available — tests cannot execute on this deployment**, and
every trigger is refused.

Each of the four run types has a tab — **Load Tests**, **System Tests**,
**Conformance**, **Downloads** — with the same layout: trend charts at the
top, a filter panel (**Status**, **Target**, **Time Range**, **From Date** /
**To Date**, plus **Size** and **Protocol** for load runs and **Suite** for
conformance), the trigger button, and the list of runs. A run's status is
one of `pending`, `running`, `passed`, `failed`, `error` (the run could not
produce a verdict) or `cancelled`. Click a row for
[the run's page](#a-runs-page).

### One run at a time

Only one Observatory run executes at a time, whatever its type: the suites
share the same proxy, the same test API and the same tenants, and two at
once corrupt each other's results. A run triggered while another executes is
created immediately but stays `pending`, labelled **Queued run** in the list
until it starts; it re-checks every 15 seconds and starts when the slot is
free. A queued run is exempt from the 5-minute pending timeout only while
something is actually running; a `pending` run with nothing running, and any
run `running` for more than 60 minutes, is failed by the cleanup job. A
runner script that does not finish within 70 minutes is killed.

## System tests

A system run executes the end-to-end suite — over 150 test files — against
the target's proxy port, attributing its traffic to the target's **System
Test** tenant. It checks forwarding, interception, authentication, rules,
mocks, recording and the API the way a client would, and it resets and
mutates that tenant's settings as it goes.

**Run System** opens a picker: the target (super admins), then **All**
files, **Failed** — only the files that failed in the last run, listed —
or **Pick**, a checkbox per file. The trigger is refused while a system run
is active. In the list, **Pass Rate** shows ✓ or ✗ with `passed/executed`;
the run's page lists each file with its status and duration, and an
expandable error message and stacktrace for a failure.

On a source checkout a manual or scheduled run first checks for new
commits; if there are any it pulls, compiles and restarts before testing,
and the run's page records **Self-update** as `ran`. A compiled deployment
skips that step.

## Load tests

A load run drives the proxy with the target's **Load Test** tenant and
compares it with the same traffic sent directly to the upstream. **Run
Load** opens a picker:

| Field | Meaning |
|---|---|
| Protocols | Which inbound/outbound combinations to drive (`http`, `https`, `http2`, `http2c`, the bridged pairs, WebSocket, passthrough). The secure-ingress variants are selectable but never selected by default — they need a target whose proxy port terminates TLS. |
| **Payload Size** | **Small**, **Medium**, **Large** — the body sizes of the requests |
| **Warmup Rounds** | 0–3 rounds run and discarded before measuring (default 1) |
| **Multiplier** | 1–100; multiplies the request count of every scenario |

The button reads **Run N Tests**: every protocol × payload combination
becomes a run of its own under one batch, executed one after the other.
Each run walks the scenarios **Light**, **Medium**, **Heavy** and **Peak**
(1–4) by default; scenario 5, **Overload**, is beyond capacity and its
result is informational — it never fails a run. The list's **Pass Rate**
shows the success rate over the nominal scenarios and, when it ran, the
overload rate as `(n% OL)`; **Min Res**, **Avg Res** and **Max Res** are
response times and **Avg** / **Max** throughput, with the scenario list and
multiplier beside them.

The charts above the list show **Proxy Overhead** (response time the proxy
adds over direct), **Server-Side Protocol Overhead** (what the proxy itself
measured per protocol: total request time minus the outbound leg),
**Response Time**, **Throughput (Proxy vs Direct)**, **Data Throughput
(MB/s)** and **Error Rate (Proxy vs Direct)**. Server-side figures need a
target with a **Telemetry Node**; without one the run completes with the
client-side numbers only.

Load numbers include the network distance between the Observatory host
and the target: compare runs across targets with care.

## Conformance suites

A conformance run points an external protocol test tool at this instance's
own listeners. It is evidence, never a gate: per-case results are stored,
and each run is diffed against the previous completed run of the same
suite. Conformance runs always target the local instance.

| Suite | Checks | Needs |
|---|---|---|
| h2spec (reverse proxy) | HTTP/2 + HPACK server conformance at the TLS reverse listener | `h2spec` on PATH (bundled in the release runner) |
| h2spec (forward proxy) | The same 147 assertions through the forward proxy port over h2c, each annotated with what the reverse listener did | docker, plus host prerequisites the preflight names |
| Autobahn (server role) | WebSocket + permessage-deflate: inbound upgrades and the relay | docker |
| Autobahn (client role) | WebSocket: the relay's upstream leg | docker |
| testssl.sh (secure ingress) | TLS configuration of the proxy port: protocols, ciphers, key exchange, certificate, known vulnerabilities | `testssl.sh` on PATH (bundled) |
| testssl.sh (reverse listener) | TLS configuration of the reverse listener, including whether it serves its chain | `testssl.sh` on PATH (bundled) |
| Http11Probe (reverse listener) | HTTP/1.1 against what RFC 9110/9112 require: 213 cases, scored per test and comparable with the tool's published grid of 40+ servers | docker, one-time `conformance/http11probe_prepare.sh` |
| Http11Probe (forward proxy) | The same corpus through the forward proxy port | docker, plus host prerequisites |
| HTTP Garden (reverse listener) | HTTP/1.1 parsing and forwarding, differentially against reference proxies | docker, one-time `conformance/http_garden_prepare.sh` |
| HTTP Garden (forward proxy) | The same corpus through the forward proxy port | docker, plus host prerequisites |

**Run Conformance** lists the suites with **All** / **None**; a suite whose
prerequisite is missing is greyed out with the reason. Several suites run
as a batch, one after another, each its own run. The run's page shows
**Total**, **Passed**, **Failed** and **Unscored** — cases the suite leaves
ungraded because they are informational or cannot be judged from the
response alone, plus waived cases with the reason on the case row — and a
**since previous run** block linking the previous run and listing newly
failing and fixed case ids. The list shows the same as `+n new`,
`+n fixed` or `unchanged`. See `docs/CONFORMANCE_TESTING.md` in the
repository for each suite's host prerequisites.

## Download verification

A download run checks that the proxy forwards every byte of a large
transfer faithfully. It resolves a large, real Maven dependency tree
(about 1200 files, 40 MB) twice — straight from Maven Central and through
the proxy — and compares the SHA-256 of every file. Maven runs in a docker
sidecar, so the machine running the Observatory needs `docker` and outbound
access to `repo.maven.apache.org`; the traffic is attributed to the
target's Load Test tenant with a credential minted for the run, and the
sidecar is taught to trust the tenant's CA so the intercepted handshakes
succeed.

**Run Download** asks for the **Protocol**: **HTTP/1.1 (TLS)**, **HTTP/2**
or **Both**. Both means two runs, one after the other, each with its own
verdict; the second runs even if the first failed. A download run is
refused while a load run is active: minting its credential rotates the load
run's credential out from under it.

The list shows **Files**, **Bytes** and **Overhead**; the run's page shows
**Artifacts compared**, **Matching**, **Differing**, **Bytes**, the
**Direct** and **Through the proxy** durations and the **Proxy overhead**,
followed by a **Differing artifacts** table naming each path as `missing`,
`unexpected` or `hash_mismatch` with both hashes. A run that could not
compare at all (no docker, no baseline) is `error`; `failed` means
artifacts differed.

## Targets and schedules

The **Configuration** tab (super admins) starts with a **Test Runner** card:
the bundled runner's git SHA, branch and build environment, or **Dev
checkout** when running from the source tree.

**Targets** are the instances runs execute against. One **local** target is
seeded at boot for this instance and cannot be deleted. A target holds:

| Field | Meaning |
|---|---|
| **Name**, **Enabled** | Disabled targets are hidden from the pickers |
| **Proxy Host** / **Proxy Port** | Where the suites send proxy traffic |
| **Phoenix Scheme** / **Host** / **Port** | The target's dashboard, for its test API |
| **Telemetry Node** | Distributed-Erlang node name for server-side metrics; empty omits them |
| **Test Auth Mode** | **Auto** (basic for remote targets, source IP for the local one), **Source-IP binding**, **Basic auth (minted per run)**, or **None** for a target whose front end — such as the companion tunnel — authenticates for the suite |
| **System Tenant ID** / **Load Tenant ID** | The tenants on the target instance |
| **System API Key** / **Load API Key** | Stored encrypted and never shown again; the list marks `sys` / `load` as set or not |

A remote target must run with test mode enabled and an SSRF allowlist
covering the test mock hosts; before a run the health check tells apart
*unreachable*, *authentication failed* and *test mode not enabled*.

**Schedules** run a suite on a cron expression: **Name**, **Cron
Expression** (validated when saved, for example `0 2 * * *`), **Test Type**
(**Load**, **System**, **Conformance**, **Download**), the run options of
that type, a **Target** and an **Enabled** toggle. A worker checks every
minute; changes take effect without a restart, the list shows each
schedule's last run, and a run's page names the schedule that started it.
Scheduled runs are serialized with manual ones.

## Aborting a run

Each tab's action row shows two buttons, each only when it has something
to act on:

- **Abort current** stops the run executing now: the runner process is
  killed and the run is recorded as `cancelled`.
- **Abort queued (n)** cancels the runs that have not started.

They are deliberately separate: clearing a queue that built up behind a
long run and killing the run in flight are different decisions. A single
run can also be aborted from its page while it is `pending` or `running`.
Aborting one run of a batch — several conformance suites, a **Both**
download, a multi-protocol load sweep — stops the whole batch; a run that
merely fails does not, since the remaining legs are independent evidence.

`cancelled` is a status of its own, not `failed`: nothing errored, somebody
stopped it, and the run records who. A cancelled run stays cancelled even
when the killed worker unwinds a moment later.

## A run's page

The header names the type (**System Test Run**, **Load Test Run**, and so
on) with the protocol or suite, the status badge, and an abort button while
the run is still pending or running. Below it: **Git SHA**, **Branch**,
**Trigger** (`manual` or `scheduled`), **Duration**, **Target**,
**Self-update** and, for scheduled runs, **Schedule**; then the target the
run **Ran against** (with its hosts for super admins) and the commit
message. The type-specific sections follow:

- System: the **Test Results** table (**File**, **Status**, **Duration**)
  with expandable error details.
- Load: one block per scenario with each metric **Proxy** and **Direct**
  side by side, context metrics on top. The server-side pool and timing
  statistics collected through the telemetry node are in the run's
  expanded row in the list.
- Conformance: the four counts, the diff against the previous run, and the
  case table.
- Download: the summary figures and the differing artifacts.

**Raw Output** at the bottom is the runner's complete console output; while
a run executes, the expanded row in the list streams it live.

## Comparing runs

Tick the checkbox of exactly two runs in a list and a **Compare** button
appears; it opens the comparison with the runs as **Run A** and **Run B**.
Both must be of the same type. A system comparison lists **Test File
Changes** — each file with its status in both runs and whether it broke or
was fixed. A load comparison shows, per scenario, each **Metric** in both
runs with the **Delta** and the **Change**, coloured by whether the
direction is an improvement (lower is better for response times and
errors, higher for throughput). Runs that executed against different
targets carry a warning: their differences include network distance, not
just the proxy. Conformance runs are not compared here; their run page
already shows the movement since the previous run of the same suite.

## Screenshots

![Observatory](images/observatory-light.png#gh-light-mode-only)
![Observatory](images/observatory-dark.png#gh-dark-mode-only)

![Observatory run](images/observatory-run-light.png#gh-light-mode-only)
![Observatory run](images/observatory-run-dark.png#gh-dark-mode-only)
