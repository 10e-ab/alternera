# Protocol conformance testing

ReactiveProxy runs external, off-the-shelf protocol-conformance suites
against a live instance and records them in the Observatory as runs of type
**Conformance** — a third run type next to System Tests and Load Tests.

A conformance run is a dashboard, not a gate. The suite is somebody else's
assertions about the protocol (RFC 7540 for h2spec); a red case is a finding
to triage, and the signal that matters is **how the failing set moved since
the previous run**. The UI therefore shows the per-case matrix grouped by
spec section and a `+N new / −M fixed` diff, and a run's status is simply
`passed` (no red cases) or `failed` (some red cases) — nothing downstream
consumes it.

Background research on which suites exist and why these were picked:
[HTTP_CONFORMANCE_TOOLING.md](HTTP_CONFORMANCE_TOOLING.md).

## Suites

| Suite | What it checks | Target | Runner |
|---|---|---|---|
| `h2spec` | HTTP/2 (RFC 7540) + HPACK (RFC 7541), `--strict` | the **TLS reverse listener** (`:8443` by default) | `h2spec` binary on PATH (`brew install h2spec`; baked into the release runner bundle) or `docker run summerwind/h2spec` |

Planned: Autobahn (WebSocket, both directions), h1spec, testssl.sh.

### Why h2spec targets the reverse listener

h2spec derives `:authority` from the host it connects to, so on the forward
proxy port every request would target the proxy itself. The runner instead
creates a **reverse site** for the run (hostnames `localhost` and
`host.docker.internal`, a throwaway self-signed certificate) whose upstream
is an in-process Bandit server answering `200 OK` to everything, runs
h2spec against `:8443`, and deletes the site and certificate afterwards.
The plain `:8080` reverse listener has no h2c prior-knowledge path, so TLS
is the only target.

Consequences:

- The target must have the reverse proxy enabled
  (`REVERSE_PROXY_ENABLED=true` + the `:reverse_proxy` licensed feature).
  The runner flips the System Test tenant's `reverse_proxy_enabled` on for
  the run and restores it.
- **Local target only.** The proxy dials the suite's upstream back on
  `127.0.0.1`, so conformance runs are refused for remote Observatory
  targets.
- Fixtures are created with the target's **system** API key in the
  **System Test** tenant (no third credential).

## Running

### From the Observatory

Observatory → **Conformance** tab → *Run Conformance* → pick the suite →
*Run*. The run streams its output live; when it completes the row shows
`passed/executed` plus the diff badge, and expanding it shows the case
matrix. Schedules (Configuration tab) accept `Conformance` as a test type
with a suite option.

MCP: `list_conformance_suites`, `run_conformance_tests` (`suite`,
optional `sections`), then `list_test_runs type=conformance` /
`get_test_run`.

### From the shell

```bash
TEST_TENANT_ID=<system-test-tenant-uuid> ./conformance/run_conformance.sh h2spec
```

Environment (same contract as the system-test runner):

| Variable | Default | Meaning |
|---|---|---|
| `PROXY_HOST` / `PROXY_PORT` | `127.0.0.1` / `8888` | proxy (reachability check only) |
| `PHOENIX_HOST` / `PHOENIX_PORT` / `API_BASE_URL` | `127.0.0.1` / `4000` | dashboard JSON:API |
| `TEST_API_KEY` | contents of `.system_test_api_key` | system-test API key |
| `TEST_TENANT_ID` | — (required) | tenant the fixtures are created in |
| `CONFORMANCE_REVERSE_TLS_PORT` | `8443` | reverse TLS listener |
| `H2SPEC` | — | explicit h2spec binary |
| `H2SPEC_SECTIONS` | — | subset, e.g. `"http2/6.5 hpack"` |
| `H2SPEC_CASE_TIMEOUT` | `3` | per-case seconds (cases that expect silence cost a full timeout) |

Artifacts land in `conformance/reports/conformance_h2spec_<ts>.{json,xml,log}`
(JSON report consumed by the Observatory worker, raw h2spec JUnit, raw
console log). The report contract is documented in
`ReactiveProxy.Conformance`.

A full h2spec run is ~147 cases and takes about 2–3 minutes; most of that
is the per-case timeout on cases where the correct behavior is to send
nothing.

## Reading results

Case ids are `<spec>/<section>/<n>` — `http2/5.1/2` is RFC 7540 §5.1,
case 2 **as numbered on h2spec's console**, so a row in the UI can be
matched to the `× 2: idle: Sends a RST_STREAM frame` line in the raw log.
The detail column is `expected <frames> | got <frame or Timeout>`.

The diff compares against the previous completed run of the **same suite
on the same target** (by target-snapshot name): `new_failures` are cases
that failed now but not then; `fixed` the reverse. The first run on a
target has no diff.

## Baseline (2026-08-22, H2HolderCodec inbound path)

147 cases: 101 pass, 1 skip, 45 fail. Groups, all on the shared inbound
H2 codec (forward H2 is affected equally):

- **§8.1.x malformed requests (17):** missing/empty/duplicate
  pseudo-headers, pseudo-headers after regular headers,
  connection-specific headers, bad `TE`, `content-length` ≠ DATA — mostly
  left hanging until the timeout instead of `RST_STREAM PROTOCOL_ERROR`;
  uppercase header names are served 200.
- **§5.1 stream-state machine (13):** frames on idle / half-closed /
  closed streams are ignored rather than answered with
  `STREAM_CLOSED`/`PROTOCOL_ERROR`; even and non-increasing stream ids are
  served.
- **Flow control (4):** DATA sent past a 1-byte window; a changed
  `SETTINGS_INITIAL_WINDOW_SIZE` is ignored; zero-increment
  `WINDOW_UPDATE` accepted.
- **Misc (8):** `MAX_CONCURRENT_STREAMS` not enforced; self-dependency
  accepted; PRIORITY/extension frame inside a header block not rejected;
  PRIORITY on stream 0 / wrong length ignored.
- **`generic/2/2-3`:** after a `WINDOW_UPDATE` or `PRIORITY` on a
  half-closed(remote) stream the response body never arrives.
- **`generic/5/1`:** a fully-indexed HPACK header block gets `RST_STREAM`.

## When a run aborts

h2spec writes its JUnit report only when the whole suite finishes, so a run
that dies partway through yields no per-case results at all: the JSON report
carries `status: "error"`, `cases: []` and `total: 0`, with the diagnosis in
`error` and the partial console output in the `.log` artifact. Count the
`✔` / `×` lines in that log to see how far it got.

Fixtures are still torn down — the nested `after` blocks run on the error
path, so the reverse site, the certificate and the tenant's
`reverse_proxy_enabled` flag are all restored before the error is reported.
That is why the teardown lines appear *above* the error in the console; it
is not evidence that teardown raced the run.

The abort seen in practice is a dial timeout from inside the container:

```
Error: dial tcp 192.168.65.254:8443: i/o timeout
```

That address is Docker Desktop's host gateway and the timeout is a TCP
connect that never completed — not a protocol failure, and nothing the proxy
answered. h2spec opens ~150 connections back to back, macOS ships
`kern.ipc.somaxconn` at 128, and a burst that overflows the listener's accept
backlog is discarded by the kernel as a SYN drop (the same class as the
`:etimedout` "collapse" documented for the load tests). It is intermittent —
consecutive runs on the same box pass with identical counts — so **re-run
before investigating**. If it turns frequent, raise the backlog
(`sudo sysctl -w kern.ipc.somaxconn=1024`) or space the runs out rather than
looking for a bug in the codec.

## Adding a suite

1. Add the suite to `ReactiveProxy.Conformance.suites/0`.
2. Write `conformance/suites/<id>.exs` (thin) + a runner module under
   `lib/reactive_proxy/conformance/` that sets up fixtures, executes, parses
   and writes the JSON report (`H2specRunner` is the template).
3. If the suite needs a binary, add it to the Dockerfile `runner` stage.
4. The Observatory picks it up from the registry: trigger picker, schedule
   options, MCP `list_conformance_suites`.
