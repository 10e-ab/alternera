# Performance Guide

This document covers performance tuning, configuration parameters, and how to run performance tests.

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
| `REACTIVE_PROXY_PORT` | 8888 | Port the proxy listens on |
| `REACTIVE_PROXY_ACCEPT_WORKERS` | 10 | Number of concurrent accept workers |

### Inbound Timeouts (Client → Proxy)

| Environment Variable | Default | Description |
|---------------------|---------|-------------|
| `REACTIVE_PROXY_INBOUND_INITIAL_REQUEST_TIMEOUT_MS` | 30000 | Wait for client to send first bytes |
| `REACTIVE_PROXY_INBOUND_HEADERS_TIMEOUT_MS` | 10000 | Wait for client to send all headers |
| `REACTIVE_PROXY_INBOUND_BODY_TIMEOUT_MS` | 60000 | Wait for client to send full body |
| `REACTIVE_PROXY_INBOUND_IDLE_TIMEOUT_MS` | 600000 | Idle connection timeout (10 min) |
| `REACTIVE_PROXY_INBOUND_TUNNEL_IDLE_TIMEOUT_MS` | 600000 | CONNECT tunnel idle timeout |

### Outbound Settings (Proxy → Backend)

| Environment Variable | Default | Description |
|---------------------|---------|-------------|
| `REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_SIZE` | 10 | HTTP/1.1 connections per tenant/host |
| `REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_TIMEOUT_MS` | 5000 | Timeout to acquire connection from pool |
| `REACTIVE_PROXY_OUTBOUND_HTTP1_IDLE_TIMEOUT_MS` | 10000 | Idle connection timeout |
| `REACTIVE_PROXY_OUTBOUND_HTTP2_MAX_CONCURRENT_STREAMS` | 100 | Max concurrent HTTP/2 streams per connection |
| `REACTIVE_PROXY_OUTBOUND_RESPONSE_TIMEOUT_MS` | 30000 | Wait for upstream server to respond |

### Database Pools

| Environment Variable | Default | Description |
|---------------------|---------|-------------|
| `POOL_SIZE` | 10 | Main database pool size |
| `TRAFFIC_POOL_SIZE` | 5 | Traffic recording pool (async commits) |

## Running Performance Tests

### Quick Start

1. **Set up the load test environment (first time only):**
   ```bash
   ./scripts/setup_load_test.sh
   ```
   This creates:
   - Loopback alias 127.0.0.4 for client IP isolation
   - Dedicated "Load Test" tenant for traffic isolation

2. **Start the server with high file descriptor limit:**
   ```bash
   ./scripts/start_server.sh
   ```

3. **Run the load test:**
   ```bash
   # HTTP load test (all scenarios)
   ./scripts/run_load_test.sh http

   # HTTPS load test (all scenarios)
   ./scripts/run_load_test.sh https

   # HTTP/2 load test (all scenarios)
   ./scripts/run_load_test.sh http2
   ```

### Unified Load Test Script

The load test uses a modular structure with embedded mock servers that start automatically:

```
scripts/
├── load_test.exs              # Main entry point
├── run_load_test.sh           # Shell wrapper with metrics integration
├── setup_load_test.sh         # One-time setup (loopback + tenant)
└── load_test/
    ├── common.exs             # Shared utilities and display functions
    ├── connection_tracker.exs # Connection statistics tracking
    ├── http1_client.exs       # HTTP/1.1 client using Mint
    ├── http2_client.exs       # HTTP/2 client using Mint
    ├── mock_server.exs        # Embedded mock servers (auto-start)
    └── setup.exs              # Configuration constants
```

### Command Line Options

```bash
./scripts/run_load_test.sh <protocol> [options]

Options:
  -s, --scenario <filter>   Run specific scenario(s)
  -m, --multiplier <float>  Multiply request count
  -l, --list                List available scenarios
  -h, --help                Show help message
```

### Scenarios

Each protocol has 5 load scenarios with increasing intensity:

| # | Name | Description |
|---|------|-------------|
| 1 | Light load | Low concurrency baseline |
| 2 | Medium load | Moderate traffic |
| 3 | Heavy load | High concurrency |
| 4 | Very heavy load | Stress testing |
| 5 | Ultra extreme | Maximum load |

**Scenario Selection Examples:**

```bash
# Run specific scenario by number
./scripts/run_load_test.sh https -s 3

# Run multiple scenarios
./scripts/run_load_test.sh http -s 1,2,3
./scripts/run_load_test.sh http2 -s 1-3

# Run by name
./scripts/run_load_test.sh http -s heavy
./scripts/run_load_test.sh https -s "very heavy"
./scripts/run_load_test.sh http2 -s ultra
```

### Request Multiplier

Scale request counts up or down:

```bash
# Double all request counts
./scripts/run_load_test.sh https -m 2.0

# Triple requests for ultra scenario
./scripts/run_load_test.sh http2 -s 5 -m 3.0

# Half the requests (quick test)
./scripts/run_load_test.sh http -m 0.5
```

### List Available Scenarios

```bash
./scripts/run_load_test.sh http -l
./scripts/run_load_test.sh https --list
./scripts/run_load_test.sh http2 -l
```

### Running Directly with Elixir

You can also run the load test script directly:

```bash
# All scenarios
elixir scripts/load_test.exs --protocol http

# Specific scenarios with multiplier
elixir scripts/load_test.exs -p https -s 4,5 -m 2.0
```

### Other Test Scripts

| Script | Description |
|--------|-------------|
| `scripts/load_test_stream_buffer.exs` | Test LiveView stream buffering (1000 msg/sec) |
| `scripts/partition_performance_test.exs` | Database partition performance |
| `scripts/test_liveview_load.exs` | LiveView concurrent connections |
| `scripts/test_large_upload.sh` | Large file upload handling |

### Standalone Mock Servers

For manual testing, you can start mock servers separately:

| Script | Ports | Description |
|--------|-------|-------------|
| `scripts/mock_server_http.exs` | 9000-9099 | HTTP mock servers |
| `scripts/mock_server_https.exs` | 9400-9499 | HTTPS mock servers |

**Note:** The load test script starts its own embedded mock servers automatically.

## Performance Tuning

### Connection Pooling

The proxy uses connection pools for outbound HTTP/1.1 connections. Tune based on your workload:

```bash
# High-throughput single backend
export REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_SIZE=50

# Many backends, lower per-backend pool
export REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_SIZE=5
```

### HTTP/2 Multiplexing

HTTP/2 allows multiple concurrent streams per connection. Increase for high-throughput backends:

```bash
export REACTIVE_PROXY_OUTBOUND_HTTP2_MAX_CONCURRENT_STREAMS=200
```

### Accept Workers

Increase accept workers for high connection rates:

```bash
export REACTIVE_PROXY_ACCEPT_WORKERS=20
```

### Database Performance

The proxy uses two database pools:
- **Main pool**: General queries, UI, API
- **Traffic pool**: High-throughput request/response recording with `synchronous_commit=off`

For high traffic volumes:
```bash
export POOL_SIZE=20
export TRAFFIC_POOL_SIZE=10
```

### Timeout Tuning

For slow backends, increase response timeout:
```bash
export REACTIVE_PROXY_OUTBOUND_RESPONSE_TIMEOUT_MS=60000
```

For slow clients, increase inbound timeouts:
```bash
export REACTIVE_PROXY_INBOUND_BODY_TIMEOUT_MS=120000
```

## Monitoring Performance

### Real-time Metrics

Access the performance dashboard at:
```
http://localhost:4000/monitor
```

### PerformanceMetrics Module

The `ReactiveProxy.Telemetry.PerformanceMetrics` module provides detailed performance analysis during load testing.

**Starting the Server for Performance Testing:**

Start with IEx to access PerformanceMetrics, and inline env vars for easy tuning:
```bash
# Basic start with IEx
./scripts/start_server.sh iex

# With custom parameters inline
REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_SIZE=20 \
REACTIVE_PROXY_ACCEPT_WORKERS=20 \
iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server

# Example: Test with larger connection pool
REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_SIZE=50 \
REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_TIMEOUT_MS=10000 \
iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server
```

This allows you to:
1. Tweak parameters without editing config files
2. Access IEx to run `PerformanceMetrics.enable()` and `PerformanceMetrics.report()`
3. Connect remotely from another terminal

**Connecting to Running Instance:**

Connect with a remote shell (recommended):
```bash
iex --name debug@127.0.0.1 --cookie reactive_proxy_secret --remsh reactive_proxy@127.0.0.1
```

This gives you a shell directly on the running node where you can run:
```elixir
PerformanceMetrics.enable()
# ... run load test ...
PerformanceMetrics.report()
```

**Using PerformanceMetrics (in IEx):**

```elixir
alias ReactiveProxy.Telemetry.PerformanceMetrics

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
- `logs/reactive_proxy.log` - General info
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
config :reactive_proxy, :log_rotation, debug: [enabled: false]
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

### "Too many open files" Error

Increase file descriptor limit:
```bash
ulimit -n 65536
```

### Connection Pool Exhaustion

Symptoms: Requests timing out waiting for connections.

Solutions:
1. Increase pool size: `REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_SIZE=20`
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
