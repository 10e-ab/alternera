# Download Test Documentation

## Overview

The download test suite verifies that the proxy does not corrupt or truncate large
file transfers. It resolves a large, real Maven dependency tree (JRuby 9.4.5.0) twice —
once straight from Maven Central, once through the proxy — and SHA-256 compares every
downloaded file. A perfect match is evidence the proxy forwarded every byte faithfully;
a mismatch names the artifact.

Since 037 it is also the Observatory's fourth run type (`download`, beside `system`,
`load` and `conformance`): triggerable from the Downloads tab, from MCP
(`run_download_test`), and on a cron schedule. The shell entry point below stays fully
supported for hand runs.

## What It Tests

- Full Maven dependency resolution — a large, realistic artifact set (~1200 files, ~40 MB)
- SHA-256 integrity of every downloaded file (JAR, POM, SHA-1, MD5)
- HTTP/1.1-over-TLS and HTTP/2 outbound protocol handling
- Timing comparison: direct vs proxy overhead percentage

## Prerequisites

- **docker** — Maven runs in a sidecar container (`maven:3-eclipse-temurin-21`,
  override with `MAVEN_IMAGE`). No JDK or `mvn` is needed on the host, and none is
  bundled in the proxy's image.
- **Outbound access to `repo.maven.apache.org`** — both halves of the comparison
  download from Maven Central.
- **Proxy running** on port 8888 (default) and **Phoenix** on port 4000.
- **The Load Test tenant** and a **load API key** — the run mints its own proxy
  credential on that tenant and attributes its traffic there.
- ~1.5 GB free under `download_test/tmp/`.

## Identity: minted basic auth, not source IP

The run authenticates to the proxy with a basic-auth credential it mints for itself
(`POST /api/test/tenants/:id/test-identities`, the same endpoint the load suite's
`:basic` identity mode uses) and renders into Maven's `<proxy>` element.

This is not a preference. Maven cannot bind a source address, and Maven runs in a
container whose source address is a bridge address — so source-IP identity is
unreachable for this suite by construction. (The pre-037 version of this suite required
a tenant mapped to `127.0.0.1`; no such mapping existed, so it could not run.)

⚠️ **Minting rotates.** The endpoint removes the tenant's previous minted identities, so
a download run invalidates the credential an in-flight *load* run is using. The
Observatory refuses to start a download run while a load run is active for exactly this
reason.

## Trusting the interception CA

The proxy MITMs TLS, so every certificate Maven sees inside the tunnel is minted by the
tenant's CA — which no JVM trusts out of the box. Before the proxied leg runs, the runner
fetches the tenant's active CA (`GET /api/test/tenants/:id/ca`), copies the JDK's own
trust store inside the container and adds the CA to the copy. The JDK store is extended,
never replaced, so a host the proxy passes through (real certificate, no interception)
still verifies normally. The direct leg gets no extra trust — it talks to Maven Central
itself, and handing it the CA would hide a broken chain.

⚠️ Without this, the handshake fails with `certificate_unknown`, every transfer fails, and
**Maven reports it as `No plugin found for prefix 'dependency'`** — a message that points
nowhere near the actual problem. If you see that error, check the proxy log for
`[CONNECT] SSL handshake failed`.

A tenant with **no active CA** is not intercepted at all: the runner says so and continues,
but the run then measures a passthrough tunnel rather than the interception path.

## How to Run

### From the Observatory

Downloads tab → **Run Download** → pick HTTP/1.1, HTTP/2, or both. "Both" runs as two
runs, one after the other, each with its own verdict. Or schedule it (Configuration tab
→ new schedule → type Download).

### By hand

```bash
# Both protocols
./download_test/run_download_test.sh

# One leg
./download_test/run_download_test.sh --protocol http1   # HTTP/1.1 over TLS
./download_test/run_download_test.sh --protocol http2

# Explicit tenant and key
./download_test/run_download_test.sh --tenant-id <uuid> --api-key <key>

./download_test/run_download_test.sh --help
```

`http1` configures the tenant for **https**, not cleartext: Maven Central is HTTPS-only,
so that leg is HTTP/1.1 *over TLS*. A cleartext-only tenant refuses the TLS inbound and
records zero exchanges.

### Environment Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `LOAD_TEST_TENANT_ID` | Tenant the run is attributed to (the Load Test tenant) | required |
| `TEST_API_KEY` | Load API key | reads `.download_test_api_key`, falls back to `.load_test_api_key` |
| `PROXY_HOST` / `PROXY_PORT` | Proxy to test through | 127.0.0.1 / 8888 |
| `PHOENIX_HOST` / `PHOENIX_PORT` | Dashboard, for the test API | 127.0.0.1 / 4000 |
| `MAVEN_IMAGE` | Maven sidecar image | `maven:3-eclipse-temurin-21` |

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Every compared artifact matched |
| 1 | The comparison ran and artifacts differed |
| 2 | A prerequisite is missing (docker, API key, tenant) |
| 3 | The comparison could not be performed (Maven failed, no baseline, no report) |

The 1-vs-3 distinction is load-bearing: an unreachable Maven Central produces no
baseline, and reporting that as corruption would be a lie. The Observatory renders 3 as
an **error** run and 1 as a **failed** run.

## Layout

```
download_test/
├── maven/pom.xml            # The dependency set under test (JRuby 9.4.5.0)
├── tmp/                     # Generated at runtime (gitignored)
│   ├── direct-<proto>/      # Maven local repo: direct resolution
│   ├── proxy-<proto>/       # Maven local repo: proxied resolution
│   ├── settings-*.xml       # Generated per run; the proxied one holds the credential (0600)
│   └── home/                # Writable Maven home for the --user sidecar
├── reports/                 # download_<protocol>_<ts>.json (gitignored)
├── run_download_test.sh     # Entry point (also what the Observatory spawns)
├── run_download.exs         # mix run shim
└── DOWNLOAD_TEST.md         # This file
```

The logic lives in compiled, unit-tested modules — `AlterneraProxy.Download`,
`Download.MavenRunner`, `Download.Settings`, `Download.Verifier` — not in the shell
script. Report contract:
`specs/037-observatory-download-runs/contracts/download_report.md`.

## Files that are deliberately not compared

Maven writes `_remote.repositories`, `*.lastUpdated` and `resolver-status.properties` to
record *where* an artifact came from, so they differ between a direct and a proxied
resolution by design. They are excluded from the comparison, and the exclusion list is
recorded in every report.
