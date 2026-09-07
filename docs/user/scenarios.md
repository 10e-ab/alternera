---
title: Scenarios and probes
section: Testing
order: 21
summary: Chain mocks, spies and probes into scenarios, run them on a schedule or by webhook, and probe endpoints directly.
verified: "0.1.0"
---

Mocks and spies wait for traffic. Scenarios and probes make traffic: a
**probe** sends a request of its own and checks the answer, and a
**scenario** runs an ordered list of steps — switch mocks on, run probes,
verify that mocks and spies were hit, wait — and records the outcome.

Both tabs are hidden unless the installation enables them:
`SCENARIOS_ENABLED=true` shows **Scenarios**, `PROBES_ENABLED=true` shows
**Probes** (both default to off). Running a scenario or a probe by hand
needs only the flag. Running either on a cron schedule is what the
`scheduled_scenarios` and `scheduled_probes` gates control — the scheduler
still ticks, but skips every due item while the gate is closed.

## Scenarios [pro]

A scenario belongs to the tenant and has a **Name**, an optional
description, an **Enabled** switch and a list of steps. The **Scenarios**
tab lists them with filters **Search**, **Status** (Enabled / Disabled) and
**Schedule** (Scheduled / Not Scheduled); a row shows a marker with the
cron expression when scheduled, a **Webhook** marker when a
webhook is enabled, and the last run (or **Never**). Row actions are **Run
this scenario now**, edit and delete.

### Steps

Steps run in order. Each has a type, a **Step name (optional)**, and for
most types a test picked from **-- Select a test --**:

| Step             | What it does                                                                                  |
|------------------|-----------------------------------------------------------------------------------------------|
| **Enable Mock**  | Enables the mock so traffic that follows is answered by it                                    |
| **Disable Mock** | Disables the mock                                                                             |
| **Run Probe**    | Executes the probe now and takes its result as the step result                                |
| **Verify Mock**  | Passes when the mock has answered at least `min_count` times since the scenario started (1)   |
| **Verify Spy**   | Passes when the spy has evaluated at least `min_count` times since the scenario started (1)   |
| **Wait**         | Sleeps `duration_ms` (default 1000) before the next step                                      |

Verification counts test executions recorded after the scenario's start
time, so a mock that was hit before the run does not count. Every mock a
scenario enabled is disabled again when the run ends, whatever the
outcome, so a scenario cannot leave a mock switched on by accident.

The scenario's failure mode decides what a failed step does: **stop on
first failure** skips the remaining steps, **continue all steps** runs
them anyway and reports a partial result. A single step can override that
with its own **continue on failure** switch.

### Environments

With the `variables` gate the editor offers the tenant's environments.
Selecting several makes the scenario run once per environment, each run
substituting that environment's variables into the probes it executes;
with none selected only global variables apply. Each run is its own
execution.

### Executions

Every run is stored with its trigger (`manual`, `scheduled`, `webhook` or
`api`), the start and end time, a result — `running`, `success`,
`failure`, `error`, `partial_success` or `cancelled` — and the counts of
steps passed, failed and skipped. **Execution Details** on a row opens the
per-step results with timings and error messages; the individual probe
runs also appear on the [Executions tab](tests.md#executions).

```mermaid
sequenceDiagram
    participant O as Operator / cron / webhook
    participant S as ScenarioExecutor
    participant T as Tests
    O->>S: run scenario
    S->>T: enable mock A
    S->>T: run probe B (through the proxy)
    T-->>S: 200, assertions pass
    S->>T: verify mock A hit >= 1
    S->>T: disable mock A (cleanup)
    S-->>O: execution recorded
```

### Triggering from outside

**Webhook Enabled** mints a token and shows the **Webhook URL**,
`/api/webhooks/scenarios/<token>`; regenerate it from the same place.
Calling it starts the scenario:

```bash
curl -X POST -H "Authorization: Bearer $API_KEY" \
  http://localhost:4000/api/webhooks/scenarios/<token>
```

The caller must hold an API key allowed to act in the scenario's tenant;
the reply is `202` with the execution id(s) to poll, `403` when the
webhook is disabled, `404` for an unknown or foreign token. Guessing
tokens is rate limited per client IP. The MCP tools `run_scenario`,
`list_scenarios`, `get_scenario`, `create_scenario`, `update_scenario`,
`delete_scenario` and `list_scenario_executions` cover the same ground —
see [Using MCP](mcp.md#tools).

## Scheduled scenarios [pro]

Tick **Schedule Enabled** and fill in **Cron Schedule** in standard
five-field form (`minute hour day month weekday`, for example
`*/5 * * * *`). A scheduler job runs every minute, parses each enabled
scenario's expression and enqueues a run for those due in that minute;
the resulting execution is marked `scheduled`. A disabled scenario is
never scheduled, and while the `scheduled_scenarios` gate is closed the
scheduler returns without enqueueing anything.

## Probes [pro]

A probe is a test of type **Probe**: instead of waiting for a matching
request it sends one. Its **Request Configuration** in the
[test editor](tests.md#the-test-editor) holds the **Target URL**, **HTTP
Method**, **Timeout (ms)** (default 30000), **Request Body**, **Request
Headers** and **Query Parameters**; `{{VARIABLE}}` placeholders resolve
from the probe's environment and the global variables. Its **Response
Assertions** decide the result.

The request goes through the proxy itself on `127.0.0.1:8888`, so it is
recorded like any other exchange, obeys the tenant's rules and can be
answered by an enabled mock — which is what makes a scenario's
enable-mock / run-probe / verify-mock sequence meaningful. Host-bound
[auth profiles](variables-and-auth-profiles.md#auth-profiles) inject their
token into a probe's request by default (`use_host_auth`); switching that
off over JSON:API lets a probe deliberately test unauthenticated access.

Run a probe with **Run Probe** on its row, from a scenario step, or over
MCP. The result (`success`, `failure`, `error` or `timeout`) is stored on
the test as its last execution status and shown as a badge in the list; a
probe created from an exchange asserts the recorded status code, so it can
run straight away.

Scheduled probes work like scheduled scenarios: a probe with
`schedule_enabled` and a `cron_schedule` is picked up by a minutely
scheduler and executed with the trigger `scheduled`, subject to the
`scheduled_probes` gate. The editor does not expose these two fields; set
them with the MCP `create_test` / `update_test` tools or a JSON:API `PATCH`
on the test.

## Screenshots

![Scenarios](images/scenarios-light.png#gh-light-mode-only)
![Scenarios](images/scenarios-dark.png#gh-dark-mode-only)
