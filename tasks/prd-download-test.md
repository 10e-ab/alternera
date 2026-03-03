# PRD: Download Test Suite

## Introduction

Add a `download_test/` directory containing a test suite that verifies proxy correctness by downloading real files from the internet both directly and through the proxy, then confirming the files are byte-identical. This complements `system_test/` (functional correctness) and `load_test/` (performance under load) by validating that the proxy faithfully transfers large, real-world file downloads without corruption or truncation.

The initial implementation uses Maven to download the JRuby dependency tree — a large set of diverse JAR files — as a realistic real-world workload. Maven is controlled via settings files in `~/.m2/` to switch between direct and proxy modes.

## Goals

- Confirm that files downloaded through the proxy are byte-for-byte identical to direct downloads
- Support HTTP/1.1 and HTTP/2 (HTTPS) protocol paths
- Produce human-readable text output and machine-readable JSON for CI integration
- Include download speed comparison (proxy vs direct) as an informational metric
- Mirror the shell script + Elixir script structure of `load_test/`

## User Stories

### US-001: Maven settings files for proxy and direct modes
**Description:** As a developer, I need Maven settings files that control whether Maven downloads via the proxy or directly, so the same Maven command can be used in both modes.

**Acceptance Criteria:**
- [ ] `download_test/maven/settings-direct.xml` configures Maven to download directly (no proxy)
- [ ] `download_test/maven/settings-proxy.xml` configures Maven to route downloads through the reactive proxy on its configured port (default 8888)
- [ ] Both files use a local repository path under `download_test/tmp/` (not `~/.m2/repository`) to isolate test downloads
- [ ] Direct settings file mirrors file format of proxy settings file so they are drop-in swappable

### US-002: Maven POM file with JRuby dependency
**Description:** As a developer, I need a Maven POM that declares JRuby as a dependency so Maven will download a large, realistic set of JAR files.

**Acceptance Criteria:**
- [ ] `download_test/maven/pom.xml` declares JRuby (e.g. `org.jruby:jruby-complete:9.4.5.0`) as a dependency
- [ ] POM uses Maven Central as the repository source
- [ ] Running `mvn dependency:resolve` with the POM results in ≥ 50 JAR files being downloaded
- [ ] POM is minimal (no build lifecycle, no plugins beyond what is needed)

### US-003: Shell script runner with tenant setup and restore
**Description:** As a developer, I want a single shell script to run the full download test so I can trigger it with one command, including configuring the Load Test tenant before the run and restoring it afterwards.

**Acceptance Criteria:**
- [ ] `download_test/run_download_test.sh` is executable
- [ ] Script accepts `--proxy-port PORT` (default: 8888), `--protocol http1|http2|both` (default: both), `--tenant-id ID`, and `--api-key KEY` options
- [ ] API key is read from `--api-key` flag OR `.load_test_api_key` file (same pattern as `load_test/run_load_test.sh`)
- [ ] **Setup phase** (before each protocol run): `POST /api/test/tenants/:id/reset` then `POST /api/test/tenants/:id/configure` with `{"protocol": "http"}` for http1 or `{"protocol": "http2"}` for http2
- [ ] Script runs: setup → direct download → proxy download → verify → restore
- [ ] **Restore phase** (after each protocol run): `POST /api/test/tenants/:id/reset` to return tenant to default settings
- [ ] Restore is called even if the test fails (use trap for cleanup)
- [ ] Script prints progress to stdout and exits with code 0 on success, non-zero on failure
- [ ] Script validates that `mvn` is installed; prints helpful error if not found
- [ ] Script accepts `--help` flag and prints usage
- [ ] Downloads for each run go into per-protocol subdirectories under `download_test/tmp/` (e.g. `direct-http1/`, `proxy-http1/`); directories are cleared before each run

### US-004: Elixir verification script
**Description:** As a developer, I want an Elixir script that compares the direct and proxy download directories and reports any differences, so correctness is verified programmatically.

**Acceptance Criteria:**
- [ ] `download_test/verify_downloads.exs` compares all files in `download_test/tmp/direct/` vs `download_test/tmp/proxy/`
- [ ] Comparison uses SHA-256 hash of each file (not just file size)
- [ ] Script reports: total files compared, files matching, files missing from proxy set, files with hash mismatch, total bytes compared
- [ ] Script prints a human-readable summary to stdout
- [ ] Script writes a JSON report to `download_test/reports/verify-<timestamp>.json`
- [ ] Script exits with code 0 only when all files are present and all hashes match
- [ ] Script prints per-file details for any mismatches or missing files

### US-005: Performance comparison in report
**Description:** As a developer, I want to see download speed for direct vs proxy runs in the output so I can understand the overhead the proxy adds.

**Acceptance Criteria:**
- [ ] Shell script records wall-clock time for the direct Maven run and the proxy Maven run
- [ ] Elixir verify script includes `direct_duration_ms`, `proxy_duration_ms`, and `overhead_pct` in the JSON report
- [ ] Text summary prints "Direct: Xs, Proxy: Ys (Z% overhead)" line
- [ ] Timing is passed from shell script to Elixir script via environment variables or a small timing JSON file written by the shell script

### US-006: Protocol selection
**Description:** As a developer, I want to test downloads over HTTP/1.1 and HTTP/2 separately so I can verify both protocol paths in the proxy.

**Acceptance Criteria:**
- [ ] `--protocol http1` forces Maven to use HTTP (plain, port 8888)
- [ ] `--protocol http2` forces Maven to use HTTPS through the proxy (CONNECT tunnel, port 8888)
- [ ] `--protocol both` (default) runs both protocols sequentially and reports results for each
- [ ] JSON report includes a `protocol` field per run (`"http1"` or `"http2"`)
- [ ] Each protocol run uses its own subdirectory under `download_test/tmp/` (e.g. `direct-http1/`, `proxy-http1/`, `direct-http2/`, `proxy-http2/`)

### US-007: Reports directory and JSON schema
**Description:** As a developer, I want download test reports saved to a known directory in a consistent format so CI can parse them.

**Acceptance Criteria:**
- [ ] Reports are written to `download_test/reports/` (created if missing)
- [ ] JSON report filename: `verify-<YYYY-MM-DD>-<HHmmss>-<protocol>.json`
- [ ] JSON report schema:
  ```json
  {
    "timestamp": "ISO8601",
    "protocol": "http1 | http2",
    "proxy_host": "127.0.0.1",
    "proxy_port": 8888,
    "result": "pass | fail",
    "summary": {
      "total_files": 123,
      "matching_files": 123,
      "missing_files": 0,
      "mismatched_files": 0,
      "total_bytes": 45678901
    },
    "performance": {
      "direct_duration_ms": 12000,
      "proxy_duration_ms": 13500,
      "overhead_pct": 12.5
    },
    "failures": []
  }
  ```
- [ ] `failures` array contains objects with `file`, `reason` (`"missing"` or `"hash_mismatch"`), `direct_hash`, `proxy_hash` fields

## Functional Requirements

- FR-1: Maven settings files must isolate downloads to `download_test/tmp/` (not the global `~/.m2/repository`)
- FR-2: The proxy settings file must route traffic through `127.0.0.1:<proxy_port>` for all repositories
- FR-3: Each test run clears the relevant `tmp/` subdirectory before downloading to ensure a clean comparison
- FR-4: File comparison must use SHA-256 hashing, not file size alone
- FR-5: The verify script must detect files present in direct but absent in proxy (and vice versa)
- FR-6: The shell script must pass timing data (duration in milliseconds) to the verify script
- FR-7: The JSON report must be valid JSON parseable without errors
- FR-8: The shell script must print a final summary line: `PASSED` or `FAILED` with counts
- FR-9: For `--protocol both`, the overall exit code is non-zero if either protocol run fails

## Non-Goals

- No support for package managers other than Maven in this initial version
- No configurable dependency (JRuby is hardcoded in the POM for now)
- No parallel/concurrent download testing (single Maven process per run)
- No retry logic for transient network failures
- No Docker or container setup
- No Gradle, npm, pip, or other package manager support
- No automated cleanup of the `tmp/` directory after the test (developer cleans up manually or re-run clears it)

## Technical Considerations

- Maven must be installed on the developer's machine (`mvn` on PATH); the script validates this
- The proxy must be running on the configured port before the test starts; the script should check connectivity and print a clear error if not reachable
- JRuby 9.4.5.0 on Maven Central currently resolves ~80-120 JAR files — sufficient for meaningful verification
- Maven settings files use `<localRepository>` to redirect downloads to `download_test/tmp/`
- For HTTP/2 protocol testing, Maven will use HTTPS to Maven Central; the proxy handles this via CONNECT tunneling with its SSL intercept capability
- The Elixir verify script runs standalone (`elixir verify_downloads.exs`) with no Mix project dependency
- Timing is captured with `date +%s%3N` (milliseconds since epoch) in the shell script, written to `download_test/tmp/timing.json`

### Tenant Setup/Restore (mirrors load_test pattern)

The shell script uses the same API-based tenant configuration as `load_test/run_load_test.sh`:

```bash
# Setup: reset then configure
curl -s -X POST http://$PHOENIX_HOST:$PHOENIX_PORT/api/test/tenants/$TENANT_ID/reset \
  -H "Authorization: Bearer $API_KEY"
curl -s -X POST http://$PHOENIX_HOST:$PHOENIX_PORT/api/test/tenants/$TENANT_ID/configure \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"protocol": "http"}'   # or "http2"

# Restore (always runs, even on failure):
curl -s -X POST http://$PHOENIX_HOST:$PHOENIX_PORT/api/test/tenants/$TENANT_ID/reset \
  -H "Authorization: Bearer $API_KEY"
```

Protocol → tenant settings mapping (via `ReactiveProxy.Testing.LoadTestSetup`):
- `"http"` → `outbound_protocol_preference: :http1, inbound_protocol_preference: :http1_only`
- `"http2"` → `outbound_protocol_preference: :auto, inbound_protocol_preference: :auto`

The **Load Test tenant** is used (identified by source IP `127.0.0.4`, set up via `load_test/setup_load_test.sh`). The `LOAD_TEST_TENANT_ID` env var or `--tenant-id` flag provides the tenant UUID. The API key is read from `.load_test_api_key` or `--api-key` flag.

The `POST /api/test/tenants/:id/configure` endpoint is implemented in `ReactiveProxyWeb.TestController` and calls `ReactiveProxy.Testing.LoadTestSetup.configure_for_protocol/2` internally, then updates the settings cache immediately — no server restart needed.

## Success Metrics

- Running `./download_test/run_download_test.sh` completes without errors when the proxy is running
- All downloaded JRuby JAR files are byte-identical between direct and proxy runs (100% hash match)
- The JSON report is written and parseable
- A developer unfamiliar with the project can run the test with one command and understand the output

## Open Questions

- Should the proxy port be auto-detected from the project config, or always require explicit `--proxy-port`?
- Should the script warn (but not fail) if Maven Central is unreachable, or hard-fail immediately?
- Is there a preferred SHA-256 library available in the Elixir standard library for the verify script, or should we use `:crypto.hash(:sha256, content)`? (`:crypto` is part of OTP and requires no deps)
