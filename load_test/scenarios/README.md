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

## The `--mode` argument

The scripts still require `--mode byte_faithful`. It selects nothing: the
parse-and-reserialize path it used to be compared against was deleted in
feature 024, so there is a single forwarding path and the toggle is a logged
no-op (`ByteFaithfulHelper.set_path_mode/1`).

## Backpressure verdict (scenarios 7 and 8)

Both run their transfer under `support/proxy_sampler.exs`, which samples the
proxy node's memory every 250 ms and once more a second after the transfer.
The run fails when the proxy's binary memory grows past
`LOAD_TEST_MAX_BINARY_GROWTH_MB` (default 32). The body is a hundred
megabytes, so a proxy that held it instead of pushing back on the fast side
lands far over the ceiling. When the proxy node cannot be sampled (no
distribution, or a build without `AlterneraProxy.Testing.LoadTestProbe`) the
bound is reported as not judged and the transfer's own result stands.

Both scenarios exercise the HTTP/1.1 path over a plain connection. The
HTTP/2 path and the bridges have no slow-peer scenario yet.

## Prerequisites

- Proxy running with distribution: `iex --name alternera_proxy@127.0.0.1 --cookie alternera_proxy_secret -S mix phx.server`
- `LOAD_TEST_TENANT_ID` set to a tenant whose upstream points to a known
  HTTP/1.1 endpoint
- For scenario 7: that endpoint must serve a large body (the default target is
  `http://localhost:8081/large?size=104857600`). For scenario 8: it must read
  the upload slowly, or the scenario only proves a fast upstream is fast
- For scenario 9: a `GET /healthcheck` mock configured on the tenant

## Running

```bash
# Distribution is what lets scenarios 7 and 8 sample the proxy node.
elixir --name "lt_$$@127.0.0.1" --cookie alternera_proxy_secret \
  load_test/scenarios/07_slow_client_backpressure.exs --mode byte_faithful
```

The `LOAD_TEST_RUN_ID` env var is honored so Observatory can correlate the
runs (see `support/common.exs`).
