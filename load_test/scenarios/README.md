# Byte-Faithful Load-Test Scenarios (6–9)

Scenarios specific to the byte-faithful HTTP forwarding path
(`specs/021-implement-a-byte`). Defined in
`specs/021-implement-a-byte/contracts/observatory-baseline.md`. These are
*new* scenarios that don't fit the tuple-based pattern of scenarios 1–5 in
`load_test/load_test.exs`; they exercise byte-faithful invariants:

| # | Scenario | Tests |
|---|----------|-------|
| 6 | Connection burst | No-pooling cost (FR-009) |
| 7 | Slow client / fast upstream | Inbound backpressure (FR-024) |
| 8 | Slow upstream / fast client | Outbound backpressure (FR-024) |
| 9 | Mixed mock + forwarded keep-alive | Mock + keep-alive (FR-010) |

## Path toggle

Each script accepts `--mode byte_faithful` or `--mode parse_reserialize`.
This toggles the `force_parse_reserialize` setting on the tenant identified
by `LOAD_TEST_TENANT_ID` via Erlang RPC against the running proxy.

The same scenario is run twice (once per mode) and the two Observatory
runs are compared side-by-side per the metrics table in
`contracts/observatory-baseline.md`.

## Prerequisites

- Proxy running with distribution: `iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server`
- `LOAD_TEST_TENANT_ID` set to a tenant whose upstream points to a known
  HTTP/1.1 endpoint
- For scenario 9: a `GET /healthcheck` mock configured on the tenant

## Running

```bash
# Each script joins the BEAM cluster to flip the tenant setting, then runs.
elixir --name "lt_$$@127.0.0.1" --cookie reactive_proxy_secret \
  load_test/scenarios/06_connection_burst.exs --mode byte_faithful

elixir --name "lt_$$@127.0.0.1" --cookie reactive_proxy_secret \
  load_test/scenarios/06_connection_burst.exs --mode parse_reserialize
```

The `LOAD_TEST_RUN_ID` env var is honored so Observatory can correlate the
runs (see `support/common.exs`).

## Status

Scaffolded as part of T039 (`specs/021-implement-a-byte/tasks.md`).
T040 (Observatory comparison) is gated — the perf gate is currently
closed; do not execute until the gate reopens.
