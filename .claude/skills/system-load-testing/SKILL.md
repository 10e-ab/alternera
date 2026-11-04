---
name: system-load-testing
description: "Runbook for AlterneraProxy system tests (system_test/, end-to-end against a live proxy), load tests (load_test/), and protocol-conformance suites (conformance/: h2spec, Autobahn, testssl.sh, HTTP Garden, Http11Probe) — how to run them, prerequisites, remote-server env vars, and report locations. Use when running or debugging system, load, or conformance tests."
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
- `docs/REMOTE_TESTING_SECURITY.md` - Security considerations for test APIs

## Conformance Suites
External protocol-conformance suites are a **third Observatory run type**,
separate from system and load tests. They run against a live proxy and record
one result per suite case plus a diff against the previous run — a red case is
a finding to triage, never a gate.

| Suite | Protocol | Target listener | Needs |
|---|---|---|---|
| `h2spec` | HTTP/2 + HPACK | reverse TLS `:8443` | `h2spec` on PATH or docker |
| `h2spec-forward` | the same 147 assertions over h2c, annotated with what the reverse door did | forward proxy `:8888` | **docker only**, plus host prerequisites (below) |
| `autobahn-server` | WebSocket, our server role | reverse plain `:8080` | docker |
| `autobahn-client` | WebSocket, our upstream-client role | reverse plain `:8080` | docker |
| `testssl-ingress` | TLS config of the proxy port | secure ingress `:8888` | `testssl.sh` on PATH or docker; **no tenant, no dashboard** |
| `testssl-reverse` | the same scan + certificate chain | reverse TLS `:8443` | same |
| `http11probe-reverse` | HTTP/1.1 against what RFC 9110/9112 **require** (213 cases: compliance, smuggling, malformed input, normalization) | reverse plain `:8080` | docker + one-time `./conformance/http11probe_prepare.sh` |
| `http11probe-forward` | the same normative corpus through the forward door, annotated with what the reverse door did | forward proxy `:8888` | same, plus host prerequisites (below) |
| `http-garden-reverse` | HTTP/1.1 parsing + forwarding, **differentially** vs haproxy/nginx/pound | reverse plain `:8080` | docker + one-time `./conformance/http_garden_prepare.sh` |
| `http-garden-forward` | the same corpus through the lenient forward parser, annotated with what the reverse door did | forward proxy `:8888` | same, plus host prerequisites (below) |

```bash
# Against the local server (reverse proxy must be enabled: ALTERNERA_REVERSE_PROXY_ENABLED=true)
TEST_TENANT_ID=<system-test-tenant-uuid> ./conformance/run_conformance.sh h2spec

# Subset — h2spec takes spec sections, Autobahn takes case-id globs
TEST_TENANT_ID=… ./conformance/run_conformance.sh h2spec --cases "http2/6.5 hpack"
TEST_TENANT_ID=… ./conformance/run_conformance.sh autobahn-server --cases "7.*"
TEST_TENANT_ID=… ./conformance/run_conformance.sh autobahn-client --exclude-cases "9.*"

# The garden takes group names, ids or globs
TEST_TENANT_ID=… ./conformance/run_conformance.sh http-garden-reverse --cases "trophy ours/*chunk*"
TEST_TENANT_ID=… ./conformance/run_conformance.sh http-garden-forward

# h2spec through the forward door (shares the probe's /etc/hosts line, port 18081)
TEST_TENANT_ID=… ./conformance/run_conformance.sh h2spec-forward

# The probe takes ONE category or exact test ids (no globs — it filters in the tool)
TEST_TENANT_ID=… ./conformance/run_conformance.sh http11probe-reverse
TEST_TENANT_ID=… ./conformance/run_conformance.sh http11probe-reverse --cases "Smuggling"
TEST_TENANT_ID=… ./conformance/run_conformance.sh http11probe-reverse --cases "SMUG-CHUNK-NEGATIVE"
```

**The two HTTP/1.1 suites answer different questions.** The garden is
differential — green whenever all four proxies are wrong together. The probe is
normative and ignores what anyone else does. Read them together; where they
disagree is the interesting part (`docs/CONFORMANCE_FINDINGS.md` N3).

**Garden prerequisites.** Both garden suites need `./conformance/http_garden_prepare.sh`
run once per machine (it builds three reference proxies from source — tens of minutes,
several GB, never inside a run). `http-garden-forward` additionally needs, on the proxy
host: `HTTP_GARDEN_SOURCE_IP` (default `127.0.0.3`) bound to a proxy user in
`TEST_TENANT_ID`, `172.31.244.10 a` in `/etc/hosts` (the echo runs on its own bridge at
that address, so the HOST's port 80 is free to belong to something else — but a
containerised proxy copies `/etc/hosts` at creation, so recreate it after an edit), and
`a` on the SSRF allowlist. ⚠️ The garden's `a` is NOT renameable — `Host: a` is authored into the
corpus bytes and seven payloads carry a `Content-Length` counting a body that
contains it. Comment the /etc/hosts line rather than "improving" the name. Its preflight sends one real request and names whichever is missing, so a
misconfigured box costs one `407`, not a rate-limit lockout.

**Probe prerequisites.** `./conformance/http11probe_prepare.sh` once per machine
(clones the pinned checkout, builds the .NET CLI image, snapshots the published
comparison grid — ~2 min). `http11probe-forward` additionally needs, on the proxy
host: the relay's source IP (default `127.0.0.3`) bound to a proxy user, the
origin's alias `127.0.0.5` up, `127.0.0.5 http11probe` in `/etc/hosts`, and
`http11probe` on the SSRF allowlist — the probe's `Host` is the address it dialled and a forward
proxy dials `Host`, so the two ends must resolve the same name differently. Its
preflight sends one real request and names whichever is missing.

**h2spec-forward prerequisites.** The SAME `/etc/hosts` line, SSRF allowlist
entry and `127.0.0.3` source as `http11probe-forward`, one port up (`18081`), so
a box set up for the probe needs nothing more. It is **docker only**: h2spec has
one host flag (`-h`), which is both the connect address and the `:authority`, and
the split horizon needs that name resolved two ways — a native binary would
measure the origin and call it the proxy, so the runner refuses `H2SPEC=<path>`
here. ⚠️ The run NARROWS the tenant's `allowed_outbound_protocols` to `[http1]`
and restores it: without that a forward `http://` dial takes h2c prior knowledge
and 502s against an HTTP/1.1-only origin (finding F14). Its preflight is one raw
h2c exchange through the whole chain and names whichever prerequisite is missing.
A mid-run `dial tcp <gateway>:18081: i/o timeout` discards the run (h2spec's JUnit
is all-or-nothing) — re-run it.

⚠️ The probe's origin (`Conformance.ProbeUpstream`) **never answers 4xx/5xx** on
purpose: with a strict origin, eleven cases scored as the proxy's pass because
the ORIGIN refused what we had forwarded. A run refuses to be recorded if the
origin ever refuses, or if it dies mid-run.

A restricted run is only diffed against previous runs of the SAME selection, so
iterating on one family never reports the rest of the suite as "fixed".

`autobahn-client` runs the suite as 13 slices (one per case family), each with its
own fuzzer container, because its report is only written after the LAST case — a
blip mid-run would otherwise discard everything. A failed slice is named in the log
and can be re-run alone with `--cases`.

**macOS with Colima** runs every suite but `http-garden-forward` unchanged:
`colima start` (after `colima stop` the CLI falls back to the `default`
context and the doctor reports the daemon unreachable), and
`host.docker.internal` resolves to Lima's `192.168.5.2`. The forward garden
needs the proxy to dial a docker bridge address, which macOS cannot route
to: run it on Linux. See "On macOS with Colima" in `docs/CONFORMANCE_TESTING.md`.

Reports: `conformance/reports/conformance_<suite>_<ts>.*`. From the UI:
Observatory → Conformance tab. Full runbook: `docs/CONFORMANCE_TESTING.md`.
