# Download Test Documentation

## Overview

The ReactiveProxy download test suite verifies proxy correctness by downloading JRuby Maven dependencies both directly and through the proxy, then SHA-256 comparing all downloaded files. A perfect match confirms the proxy faithfully forwards all bytes without corruption or omission.

## What It Tests

- Full Maven dependency resolution (JRuby 9.4.5.0 — a large, realistic artifact set)
- SHA-256 integrity of every downloaded file (JAR, POM, SHA-1, MD5)
- HTTP/1.1 and HTTP/2 outbound protocol handling
- Tenant configuration via the test API (setup and restore)
- Timing comparison: direct vs proxy overhead percentage

## Prerequisites

- **`mvn` on PATH** — install Maven 3.x (`brew install maven` on macOS)
- **Proxy running** on port 8888 (default): `iex -S mix phx.server`
- **Phoenix server running** on port 4000 (started with the proxy above)
- **Load Test tenant** configured — see `load_test/setup_load_test.sh`
- **API key** — create one in the Phoenix UI and save to `.download_test_api_key` in the project root (falls back to `.load_test_api_key`)

## How to Run

```bash
# Run both HTTP/1.1 and HTTP/2 protocols
./download_test/run_download_test.sh

# HTTP/1.1 only
./download_test/run_download_test.sh --protocol http1

# HTTP/2 only
./download_test/run_download_test.sh --protocol http2

# Custom proxy port
./download_test/run_download_test.sh --proxy-port 9999

# Pass tenant and API key explicitly (instead of env vars / file)
./download_test/run_download_test.sh \
  --tenant-id <uuid> \
  --api-key <key>

# Show help
./download_test/run_download_test.sh --help
```

### Environment Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `DOWNLOAD_TEST_TENANT_ID` | Tenant UUID that 127.0.0.1 maps to in proxy_ip_addresses | required |
| `TEST_API_KEY` | API key for tenant configuration | reads `.download_test_api_key`, falls back to `.load_test_api_key` |
| `PROXY_HOST` | Proxy host | 127.0.0.1 |
| `PROXY_PORT` | Proxy port | 8888 |
| `PHOENIX_HOST` | Phoenix host | 127.0.0.1 |
| `PHOENIX_PORT` | Phoenix port | 4000 |

## Directory Structure

```
download_test/
├── maven/
│   ├── pom.xml              # Maven project declaring JRuby 9.4.5.0
│   ├── settings-direct.xml  # Template: direct download settings
│   └── settings-proxy.xml   # Template: proxy download settings
├── tmp/                     # Generated at runtime (gitignored)
│   ├── direct-http1/        # Maven local repo: direct HTTP/1.1 run
│   ├── proxy-http1/         # Maven local repo: proxy HTTP/1.1 run
│   ├── direct-http2/        # Maven local repo: direct HTTP/2 run
│   ├── proxy-http2/         # Maven local repo: proxy HTTP/2 run
│   ├── settings-direct-http1.xml   # Generated settings (paths substituted)
│   ├── settings-proxy-http1.xml    # Generated settings (paths substituted)
│   └── timing-http1.json    # Millisecond timestamps for each run
├── reports/                 # Committed JSON verification reports
│   └── verify-YYYY-MM-DD-HHmmss-<protocol>.json
├── run_download_test.sh     # Main runner script
├── verify_downloads.exs     # Elixir SHA-256 comparison script
└── DOWNLOAD_TEST.md         # This file
```

`tmp/` is gitignored (large Maven repositories). `reports/` is committed.

## Protocol Options

| Protocol flag | Tenant `outbound_protocol` | Description |
|---------------|---------------------------|-------------|
| `http1`       | `http`                    | Force HTTP/1.1 outbound |
| `http2`       | `http2`                   | Force HTTP/2 outbound |
| `both`        | runs both sequentially    | Default |

The test API endpoint `POST /api/test/tenants/:id/configure` with `{"protocol": "http"}` or `{"protocol": "http2"}` sets the tenant's outbound protocol preference.

## Tenant Setup and Restore

Before each protocol run, the script:
1. `POST /api/test/tenants/:id/reset` — resets tenant to defaults
2. `POST /api/test/tenants/:id/configure` — sets the outbound protocol

After all runs (even on error via `trap EXIT`):
- `POST /api/test/tenants/:id/reset` — restores tenant to defaults

This ensures the Load Test tenant always ends in a clean state, regardless of test outcome.

## JSON Report Schema

Reports are written to `download_test/reports/verify-YYYY-MM-DD-HHmmss-<protocol>.json`:

```json
{
  "timestamp": "2026-03-02T10:00:00Z",
  "protocol": "http1",
  "proxy_host": "127.0.0.1",
  "proxy_port": 8888,
  "result": "pass",
  "summary": {
    "total_files": 42,
    "matching_files": 42,
    "missing_files": 0,
    "mismatched_files": 0,
    "total_bytes": 12345678
  },
  "performance": {
    "direct_duration_ms": 4500,
    "proxy_duration_ms": 5100,
    "overhead_pct": 13.3
  },
  "failures": []
}
```

`result` is `"pass"` when all files match, `"fail"` otherwise. `failures` contains entries for missing files, unexpected files, and hash mismatches.
