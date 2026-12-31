# Performance Tuning Guide

This document covers performance tuning, configuration parameters, and monitoring. For running load tests, see [LOAD_TEST.md](LOAD_TEST.md).

## System Requirements

### File Descriptor Limits (ulimit)

The proxy handles many concurrent connections, which requires a high file descriptor limit. macOS defaults to only 256, which is insufficient for load testing or production use.

**Check current limit:**
```bash
ulimit -n
```

**Set limit for current session:**
```bash
ulimit -n 65536
```

**Start server with increased limits:**
```bash
./scripts/start_server.sh        # Regular start
./scripts/start_server.sh iex    # Start with IEx shell
```

**Persistent macOS configuration:**
```bash
# Temporary (until reboot)
sudo launchctl limit maxfiles 65536 200000

# Permanent - add to /etc/launchd.conf
limit maxfiles 65536 200000
```

**Linux configuration:**
```bash
# Add to /etc/security/limits.conf
* soft nofile 65536
* hard nofile 65536
```

### Listen Queue Cap (somaxconn)

The proxy listens with a backlog of 1024, but the kernel caps every listen
queue at `somaxconn`, and macOS defaults it to 128. When more connections
arrive at once than the queue holds, the client sees
`connect_failed: %Mint.TransportError{reason: :econnreset}` on connect or
`request_failed: %Mint.TransportError{reason: :closed}` on its first
request, while the direct-to-mock baseline (100 ports, so 100 queues) stays
at 100%. The Peak (300 concurrent) and Overload (1000 concurrent) scenarios
fail on it.

`./scripts/start_server.sh` warns when it is below 1024. Raise it once with
`./scripts/setup_somaxconn.sh`: it asks for the sudo password and installs
the setting where the system applies it at every boot (a LaunchDaemon on
macOS, `/etc/sysctl.d` on Linux); `--uninstall` removes it. By hand, until
reboot:

```bash
sysctl kern.ipc.somaxconn                # macOS: check
sudo sysctl -w kern.ipc.somaxconn=1024   # macOS: raise
sudo sysctl -w net.core.somaxconn=1024   # Linux (modern kernels default to 4096)
```

Restart the proxy after raising it: a listen socket keeps the cap it was
opened with.

### Postgres Priority (macOS)

A Postgres started by `brew services` runs under launchd at scheduling
priority 20. The proxy and the load generator, started from a terminal,
run at 31. While they keep every core busy, Postgres waits for one: the
same insert of 100 exchange rows took 56 to 68 ms at priority 20 and 5 to
6 ms at 31, with identical Postgres settings (18-core Mac,
`https -s 4 -m 5`, 2026-12-31). At 20 the exchange buffer fills to its
high-water mark and the proxy holds its clients; at 31 it stays under
3,000 rows. A load run on such a Mac measures this, not the recording path.

Check it (the first column):

```bash
ps -Ao pri,command | grep '[p]ostgres -D'
```

Do not lower the load generator to 20 to make room. Postgres then keeps up,
but the generator gets 2.8 cores instead of 6.5 and becomes the limit:
16,781 requests a second against 21,031, with the proxy's schedulers 57 %
busy instead of 86 % (`https -s 4 -m 10`).

For a run that measures the proxy, use a Postgres started from a terminal
with `pg_ctl -D <data dir> start`. A Linux server does not have this
problem.

### Recommended Minimums

| Scenario | File Descriptors | Notes |
|----------|-----------------|-------|
| Development | 1024 | Sufficient for basic testing |
| Load Testing | 65536 | Required for high concurrency |
| Production | 65536+ | Scale based on expected connections |

## Configuration Parameters

All parameters can be set via environment variables or in `config/runtime.exs`.

### Proxy Server (Inbound)

| Environment Variable | Default | Description |
|---------------------|---------|-------------|
| `ALTERNERA_PROXY_PORT` | 8888 | Port the proxy listens on |
| `ALTERNERA_ACCEPT_WORKERS` | 10 | Number of concurrent accept workers |
| `ALTERNERA_MAX_PENDING_HANDSHAKES` | 500 | Max concurrent connections in TLS handshake phase |
| `ALTERNERA_MAX_TOTAL_CONNECTIONS` | 10000 | Max total connections across all tenants |

### Inbound Timeouts (Client → Proxy)

| Environment Variable | Default | Description |
|---------------------|---------|-------------|
| `ALTERNERA_INBOUND_INITIAL_REQUEST_TIMEOUT_MS` | 30000 | Wait for client to send first bytes |
| `ALTERNERA_INBOUND_HEADERS_TIMEOUT_MS` | 10000 | Wait for client to send all headers |
| `ALTERNERA_INBOUND_BODY_TIMEOUT_MS` | 60000 | Wait for client to send full body |
| `ALTERNERA_INBOUND_TUNNEL_IDLE_TIMEOUT_MS` | 600000 | CONNECT tunnel idle timeout |

### Outbound Settings (Proxy → Backend)

| Environment Variable | Default | Description |
|---------------------|---------|-------------|
| (tenant setting `streaming_h1_pool_size`) | 16 | HTTP/1.1 connections per tenant/host — Connection Pool Tuning card, no env var |
| `ALTERNERA_OUTBOUND_HTTP1_POOL_TIMEOUT_MS` | 5000 | Timeout to acquire connection from pool |
| `ALTERNERA_OUTBOUND_HTTP1_IDLE_TIMEOUT_MS` | 10000 | Idle connection timeout |
| `ALTERNERA_OUTBOUND_HTTP2_MAX_CONCURRENT_STREAMS` | 100 | Max concurrent HTTP/2 streams per connection |
| `ALTERNERA_OUTBOUND_RESPONSE_TIMEOUT_MS` | 30000 | Wait for upstream server to respond |
| `ALTERNERA_OUTBOUND_TUNNEL_READ_BUFFER_BYTES` | 65536 | Most one read off a passthrough tunnel's upstream socket takes (at least 1460) |

### Database Pools

| Environment Variable | Default | Description |
|---------------------|---------|-------------|
| `POOL_SIZE` | 10 | Main database pool size |
| `TRAFFIC_POOL_SIZE` | 20 | Traffic recording pool (async commits) |
| `EXCHANGE_BUFFER_BATCH_SIZE` | 500 | Most exchanges one insert saves (1 to 800) |

## Running Load Tests

See [LOAD_TEST.md](LOAD_TEST.md) for complete instructions on running performance tests.

**Quick start:**
```bash
./load_test/setup_load_test.sh   # One-time setup
./scripts/start_server.sh         # Start with high FD limits
./load_test/run_load_test.sh http # Run tests
```

**Test reports** are saved to `load_test/reports/` with timestamped filenames (e.g., `http_s1_20260118_092531.log`).

### Other Test Scripts

| Script | Description |
|--------|-------------|
| `scripts/load_test_stream_buffer.exs` | Test LiveView stream buffering (1000 msg/sec) |
| `mix test_liveview_load` | LiveView concurrent connections |
| `system_test/streaming_large_upload_test.exs` | Large file upload handling |

## Benchmark Results

### Partition Cleanup (100K rows)
- INSERT: 2.97s (33,635 rows/sec via TrafficRepo.insert_all)
- Partition DROP: 13.48 ms
- File cleanup: 274.97 ms (1,000 files)

### Proxy Throughput (with Bandit mock server)
- Direct to mock: ~379 req/sec
- Through HTTP proxy: ~125 req/sec (~33% of direct)

The proxy overhead is expected due to:
- Request/response recording to database
- SSL certificate handling
- Header parsing and modification
- Real-time LiveView updates via PubSub

## Performance Tuning

### Connection Pooling

The proxy uses connection pools for outbound HTTP/1.1 connections. The pool
size is a tenant setting, **Streaming H1 Pool Size** on the tenant's
Connection Pool Tuning card (`streaming_h1_pool_size`, 1–32, default 16);
saving it recreates the tenant's pools gracefully. There is no env var.

### HTTP/2 Multiplexing

HTTP/2 allows multiple concurrent streams per connection. Increase for high-throughput backends:

```bash
export ALTERNERA_OUTBOUND_HTTP2_MAX_CONCURRENT_STREAMS=200
```

### Accept Workers

Increase accept workers for high connection rates:

```bash
export ALTERNERA_ACCEPT_WORKERS=20
```

### Connection Admission Control

The proxy limits concurrent connections in the TLS handshake phase to prevent CPU exhaustion under burst traffic. These limits are **global** (not per-tenant) because tenant identity is unknown until after the TLS handshake completes.

```bash
# Max concurrent connections in TLS handshake phase (default: 500)
# Increase for high burst traffic, decrease if CPU is saturated
export ALTERNERA_MAX_PENDING_HANDSHAKES=500

# Max total connections across all tenants (default: 10000)
export ALTERNERA_MAX_TOTAL_CONNECTIONS=10000
```

**Load test findings:**
- GET requests: ~500 concurrent connections stable
- PUT/POST with 73KB body: ~300 concurrent connections stable
- Request bodies require more handshake time due to HTTP/2 flow control

### Database Performance

The proxy uses two database pools:
- **Main pool**: General queries, UI, API
- **Traffic pool**: High-throughput request/response recording with `synchronous_commit=off`

For high traffic volumes:
```bash
export POOL_SIZE=20
export TRAFFIC_POOL_SIZE=30
```

### Timeout Tuning

For slow backends, increase response timeout:
```bash
export ALTERNERA_OUTBOUND_RESPONSE_TIMEOUT_MS=60000
```

For slow clients, increase inbound timeouts:
```bash
export ALTERNERA_INBOUND_BODY_TIMEOUT_MS=120000
```

## Monitoring Performance

### Real-time Metrics

Access the performance dashboard at:
```
http://localhost:4000/monitor
```

### PerformanceMetrics Module

The `Alternera.Telemetry.PerformanceMetrics` module provides detailed performance analysis during load testing.

**Starting the Server for Performance Testing:**

Start with IEx to access PerformanceMetrics, and inline env vars for easy tuning:
```bash
# Basic start with IEx
./scripts/start_server.sh iex

# With custom parameters inline
ALTERNERA_ACCEPT_WORKERS=20 \
./scripts/start_server.sh iex

# Example: a longer pool checkout wait (the pool size itself is the
# tenant's streaming_h1_pool_size setting)
ALTERNERA_OUTBOUND_HTTP1_POOL_TIMEOUT_MS=10000 \
./scripts/start_server.sh iex
```

This allows you to:
1. Tweak parameters without editing config files
2. Access IEx to run `PerformanceMetrics.enable()` and `PerformanceMetrics.report()`
3. Connect remotely from another terminal

**Connecting to Running Instance:**

Connect with a remote shell (recommended):
```bash
iex --name debug@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" --remsh alternera@127.0.0.1
```

This gives you a shell directly on the running node where you can run:
```elixir
PerformanceMetrics.enable()
# ... run load test ...
PerformanceMetrics.report()
```

**Using PerformanceMetrics (in IEx):**

```elixir
alias Alternera.Telemetry.PerformanceMetrics

# Enable metrics collection (starts queue sampling)
PerformanceMetrics.enable()

# Run your load test...

# Print summary report with queue pressure analysis
PerformanceMetrics.report()

# Get real-time pool stats during load
PerformanceMetrics.pool_stats()

# View queue pressure analysis
PerformanceMetrics.queue_pressure_summary()

# Get raw queue history (last 30 seconds)
PerformanceMetrics.get_queue_history(30_000)

# Start periodic reporting (every 5 seconds)
PerformanceMetrics.start_periodic(5000)

# Stop periodic reporting
PerformanceMetrics.stop_periodic()

# Disable and clear metrics
PerformanceMetrics.disable()
```

**Metrics Collected:**

| Category | Metrics |
|----------|---------|
| Database Pools | Checkout queue length, pool utilization |
| Inbound | Accept worker message queues |
| Outbound HTTP/1.1 | NimblePool queue depth |
| Outbound HTTP/2 | Message queue, active streams |
| Hot Path | Authentication, routing rules, request prep timing |
| SSL | Client handshake time, certificate lookup time |

**Queue Sampling:**

Queue depth is sampled every 100ms and kept for 60 seconds. This reveals:
- Maximum queue depth during load
- Average and P95 queue depths
- Which pools experienced queuing
- Timeline of high-queue periods

### Log Files

Performance-related logs are in:
- `logs/alternera.log` - General info
- `logs/debug.log` - Detailed debug info (disabled by default in dev)
- `logs/error.log` - Errors only

## Logging and Environment

### Log Levels and Performance

**Debug logging significantly impacts performance.** For load testing or production, disable debug logging.

**Development (default):**
```elixir
# config/dev.exs
config :logger, level: :info
```

Debug file logging is disabled by default in dev for performance:
```elixir
config :alternera, :log_rotation, debug: [enabled: false]
```

**Production:**
```elixir
# config/prod.exs
config :logger, level: :info  # or :warning for minimal logging
```

### Running Load Tests

For accurate load test results, run with production-like settings:

```bash
# Option 1: Run in prod mode
MIX_ENV=prod mix phx.server

# Option 2: Disable debug logging in dev
# Already disabled by default in config/dev.exs
```

### Log Rotation Configuration

| Environment Variable | Default | Description |
|---------------------|---------|-------------|
| `LOG_ROTATION_ENABLED` | true | Enable/disable file logging |
| `LOG_DIR` | logs | Log directory |
| `LOG_DEBUG_MAX_BYTES` | 52428800 | Debug log max size (50MB) |
| `LOG_DEBUG_MAX_FILES` | 3 | Debug log rotation count |
| `LOG_INFO_MAX_BYTES` | 52428800 | Info log max size (50MB) |
| `LOG_INFO_MAX_FILES` | 5 | Info log rotation count |
| `LOG_ERROR_MAX_BYTES` | 10485760 | Error log max size (10MB) |
| `LOG_ERROR_MAX_FILES` | 10 | Error log rotation count |

### Console vs File Logging

In development, logs go to both console and files. For load testing, consider:

```bash
# Redirect console output to reduce I/O overhead
mix phx.server > /dev/null 2>&1
```

Or start in detached mode:
```bash
MIX_ENV=prod elixir --detached -S mix phx.server
```

## Troubleshooting

For a slow proxy or a disappointing load run, start with
[`docs/PERFORMANCE_TROUBLESHOOTING.md`](../docs/PERFORMANCE_TROUBLESHOOTING.md).

### "Too many open files" Error

Increase file descriptor limit:
```bash
ulimit -n 65536
```

### Connection Pool Exhaustion

Symptoms: Requests timing out waiting for connections.

Solutions:
1. Raise the tenant's **Streaming H1 Pool Size** (`streaming_h1_pool_size`, up to 32)
2. Reduce idle timeout to recycle connections faster
3. Use HTTP/2 for backends that support it

### High Memory Usage

Check for:
1. Large response bodies being buffered
2. Too many idle connections (reduce `http1_idle_timeout_ms`)
3. LiveView connections accumulating (check stream buffer settings)

### Slow Database Queries

1. Ensure proper indexes exist
2. Check partition pruning is working for date-range queries
3. Monitor `logs/debug.log` for slow query warnings
