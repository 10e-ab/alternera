---
name: system-load-testing
description: "Runbook for ReactiveProxy system tests (system_test/, end-to-end against a live proxy), load tests (load_test/), and protocol-conformance suites (conformance/, h2spec + Autobahn) — how to run them, prerequisites, remote-server env vars, and report locations. Use when running or debugging system, load, or conformance tests."
---

## System Testing
System tests are **different from integration tests**. They are end-to-end tests that run against a **live, externally running proxy server** (started separately). They are located in the `system_test/` directory.

**Key differences from integration tests:**
- **Integration tests** (`test/integration/`): Run with `mix test`, use in-process test setup, faster
- **System tests** (`system_test/`): Run via shell script against a live server, test real-world scenarios

### Running System Tests
**IMPORTANT:** System tests are run via the shell script, NOT directly with `elixir`.

```bash
# Run all system tests
./system_test/run_system_test.sh

# Run a specific test file
./system_test/run_system_test.sh system_test/body_storage_threshold_test.exs

# Run with network setup (for tests requiring loopback aliases)
./system_test/run_system_test.sh --setup-network

# See all options
./system_test/run_system_test.sh --help
```

### Prerequisites

**Local Testing:**
1. Proxy server must be running on port 8888: `iex -S mix phx.server`
2. Phoenix server should be running on port 4000 (for API-based tenant updates)
3. System test tenants must be set up: `mix run system_test/setup_tenants.exs`
4. API key must be configured in `.system_test_api_key` file

**Remote Testing:** export `PROXY_HOST`/`PROXY_PORT`, `PHOENIX_HOST`/`PHOENIX_PORT`,
`TEST_TENANT_ID`, `TEST_API_KEY` to run against a remote server — see `env.test.example`
for all options.

### Test Reports
Test reports are saved to `system_test/reports/` with timestamps.

## Load Testing
Load tests measure proxy performance under various traffic conditions. They are located in the `load_test/` directory.

### Running Load Tests
**IMPORTANT:** Load tests are run via the shell script, NOT directly with `elixir`.

```bash
# Start the Phoenix server with high file descriptor limits first
./scripts/start_server.sh

# Set up environment variables for remote testing (if needed)
export TEST_API_KEY=your-api-key-here
export LOAD_TEST_TENANT_ID=your-load-test-tenant-id

# Then in a separate terminal, run load tests:
./load_test/run_load_test.sh http       # HTTP/1.1 tests
./load_test/run_load_test.sh https      # HTTPS tests
./load_test/run_load_test.sh http2      # HTTP/2 tests
./load_test/run_load_test.sh websocket  # WebSocket tests

# Run specific scenario
./load_test/run_load_test.sh http -s 3  # Heavy load only

# Run with multiplier
./load_test/run_load_test.sh http -m 2.0  # Double requests

# See all options
./load_test/run_load_test.sh --help
```

Remote testing: same env-var pattern as system tests, with `LOAD_TEST_TENANT_ID`
instead of `TEST_TENANT_ID` — see `env.test.example`.

Scenarios 1-5 (light → overload): see `./load_test/run_load_test.sh --help`.

### Prerequisites

**Local Testing:**
1. Start server with high file descriptor limits: `./scripts/start_server.sh`
2. Set environment variables: `TEST_API_KEY`, `LOAD_TEST_TENANT_ID`
3. Load Test tenant must exist (created by seeds)

### Test Reports
Test reports are saved to `load_test/reports/` with timestamps.

For detailed documentation, see:
- `load_test/LOAD_TEST.md` - Load testing guide
- `load_test/TUNING.md` - Performance tuning
- `docs/REMOTE_TESTING_SUPPORT.md` - Remote testing implementation
- `docs/REMOTE_TESTING_SECURITY.md` - Security considerations for test APIs

## Conformance Suites
External protocol-conformance suites are a **third Observatory run type**,
separate from system and load tests. They run against a live proxy and record
one result per suite case plus a diff against the previous run — a red case is
a finding to triage, never a gate.

| Suite | Protocol | Target listener | Needs |
|---|---|---|---|
| `h2spec` | HTTP/2 + HPACK | reverse TLS `:8443` | `h2spec` on PATH or docker |
| `autobahn-server` | WebSocket, our server role | reverse plain `:8080` | docker |
| `autobahn-client` | WebSocket, our upstream-client role | reverse plain `:8080` | docker |

```bash
# Against the local server (reverse proxy must be enabled: REVERSE_PROXY_ENABLED=true)
TEST_TENANT_ID=<system-test-tenant-uuid> ./conformance/run_conformance.sh h2spec

# Subset — h2spec takes spec sections, Autobahn takes case-id globs
TEST_TENANT_ID=… ./conformance/run_conformance.sh h2spec --cases "http2/6.5 hpack"
TEST_TENANT_ID=… ./conformance/run_conformance.sh autobahn-server --cases "7.*"
TEST_TENANT_ID=… ./conformance/run_conformance.sh autobahn-client --exclude-cases "9.*"
```

A restricted run is only diffed against previous runs of the SAME selection, so
iterating on one family never reports the rest of the suite as "fixed".

`autobahn-client` runs the suite as 13 slices (one per case family), each with its
own fuzzer container, because its report is only written after the LAST case — a
blip mid-run would otherwise discard everything. A failed slice is named in the log
and can be re-run alone with `--cases`.

Reports: `conformance/reports/conformance_<suite>_<ts>.*`. From the UI:
Observatory → Conformance tab. Full runbook: `docs/CONFORMANCE_TESTING.md`.
