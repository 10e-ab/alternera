# Load Test Documentation

> **Important: Default Configuration**
>
> These load tests are configured with **default proxy settings** and represent baseline performance. Your production workload may have different characteristics that require tuning.
>
> Key factors that affect performance:
> - **Routing Rules**: Rules are evaluated per-request using ETS-cached data. Compiled mode offers better performance for complex rule sets.
> - **Recording Settings**: Exchange recording, body capture, and rate limits add overhead.
> - **Connection Pools**: HTTP/1.1 pool size and HTTP/2 max connections per host affect throughput.
> - **Mocks/Spies**: Active test configurations add matching overhead per request.
>
> Tuning can both **increase and decrease** performance depending on your specific needs. Adjust the settings in [TUNING.md](TUNING.md) and update scenarios to match your expected traffic patterns.

## Overview

The ReactiveProxy load test suite is a comprehensive performance testing framework that tests the proxy's throughput across multiple protocols. It measures both direct connections to mock servers and connections through the proxy to quantify the overhead of request recording, SSL handling, and real-time updates.

## What It Covers

### Protocols Tested

| Protocol | Description | Mock Server | Proxy Mode |
|----------|-------------|-------------|------------|
| HTTP | Plain text HTTP/1.1 | Bandit (Elixir) | Forward proxy |
| HTTPS | HTTP/1.1 over TLS | Bandit with self-signed certs | CONNECT tunnel |
| HTTP/2 | Multiplexed HTTP/2 over TLS | Bandit with ALPN | CONNECT tunnel + HTTP/2 |
| WebSocket | WebSocket over TCP | Bandit with WebSock | CONNECT tunnel + WS upgrade |

### Test Scenarios

Each protocol has 5 load scenarios with increasing intensity:

| # | Scenario | Typical Concurrency | Purpose |
|---|----------|---------------------|---------|
| 1 | Light load | 10 workers | Baseline performance |
| 2 | Medium load | 25 workers | Normal traffic simulation |
| 3 | Heavy load | 50 workers | High traffic conditions |
| 4 | Peak load | 100 workers | At capacity limit |
| 5 | Overload | 1000+ workers | Beyond normal capacity |

### Metrics Collected

- **Throughput**: Requests per second (direct vs proxy)
- **Latency**: Response time distribution
- **Connection stats**: Connections opened/reused
- **Error rates**: Success/failure counts
- **Protocol-specific**:
  - HTTP/2: Multiplexing ratios, stream counts
  - WebSocket: Connect time, round-trip time (RTT), messages/sec

## How to Run

### Quick Start (Local Testing)

```bash
# 1. Start the Phoenix server with high file descriptor limits
./scripts/start_server.sh

# 2. Set environment variables
export TEST_API_KEY=your-api-key-here
export LOAD_TEST_TENANT_ID=your-load-test-tenant-id

# 3. In a separate terminal, run load tests
./load_test/run_load_test.sh http      # HTTP/1.1 tests
./load_test/run_load_test.sh https     # HTTPS tests
./load_test/run_load_test.sh http2     # HTTP/2 tests
./load_test/run_load_test.sh websocket # WebSocket tests
```

### Remote Server Testing

```bash
# 1. Configure environment variables
export PROXY_HOST=staging.example.com
export PROXY_PORT=8888
export PHOENIX_HOST=staging.example.com
export PHOENIX_PORT=4000
export TEST_API_KEY=your-api-key-here
export LOAD_TEST_TENANT_ID=your-load-test-tenant-id

# 2. Run load tests against remote server
./load_test/run_load_test.sh http
```

See `env.test.example` in the project root for all configuration options.

### Command Line Options

```bash
# Run specific scenario(s)
./load_test/run_load_test.sh http -s 1        # Light load only
./load_test/run_load_test.sh http -s 3,4,5    # Heavy through overload
./load_test/run_load_test.sh http -s heavy    # By name

# Increase request count
./load_test/run_load_test.sh http -m 2.0      # Double requests (2 iterations)
./load_test/run_load_test.sh http -s 5 -m 3.0 # Overload with 3x multiplier

# Warmup before measuring (uses highest scenario settings)
./load_test/run_load_test.sh http -w 1        # 1 warmup round
./load_test/run_load_test.sh http -s 3 -w 2   # 2 warmup rounds using Heavy load settings

# Skip server-side metrics collection
./load_test/run_load_test.sh http -n          # No PerformanceMetrics

# List available scenarios
./load_test/run_load_test.sh http -l
```

### Warmup Phase

Use `-w <rounds>` to run warmup rounds before the measured test phase. Each round runs the full scenario (same concurrency, requests, and ports). This is useful for:
- Warming up JIT compilation
- Filling connection pools
- Stabilizing database caches
- Getting more consistent benchmark results

The warmup uses settings from:
- **If a scenario is specified**: Uses the highest (last) scenario from your selection
- **If no scenario is specified**: Uses the Peak scenario settings (at capacity, not overload)

Warmup results are not included in the final metrics.

### Direct Script Usage

```bash
# Using the Elixir script directly
elixir load_test/load_test.exs --protocol http
elixir load_test/load_test.exs --protocol https --scenario 1,2,3
elixir load_test/load_test.exs --protocol http2 --multiplier 2.0
```

## Setup Requirements

### Local Testing Setup

#### Automated Setup (Recommended)

Run the setup script to configure everything:

```bash
./load_test/setup_load_test.sh
```

This script:
1. Creates the loopback alias for 127.0.0.4 (requires sudo)
2. Creates the "Load Test" tenant via RPC
3. Creates the "Load Test User" proxy user
4. Configures IP-based authentication for 127.0.0.4

#### Manual Setup Steps

If the automated setup doesn't work or you need manual control:

#### 1. Network: Loopback Alias

The load test uses IP 127.0.0.4 to isolate test traffic from development traffic.

**macOS:**
```bash
sudo ifconfig lo0 alias 127.0.0.4 up
```

**Linux:**
```bash
sudo ip addr add 127.0.0.4/32 dev lo
```

**Verify:**
```bash
ping -c 1 127.0.0.4
```

**Note:** This alias is not persistent and must be recreated after each system reboot.

#### 2. File Descriptor Limits

macOS defaults to only 256 file descriptors per process. Load testing requires 65,536+.

**Temporary (current shell):**
```bash
ulimit -n 65536
```

**Before starting Phoenix:**
```bash
ulimit -n 65536
mix phx.server
```

**Or use the start script:**
```bash
./scripts/start_server.sh
```

**Permanent (macOS):**

Create `/Library/LaunchDaemons/limit.maxfiles.plist`:
```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
  <dict>
    <key>Label</key>
    <string>limit.maxfiles</string>
    <key>ProgramArguments</key>
    <array>
      <string>launchctl</string>
      <string>limit</string>
      <string>maxfiles</string>
      <string>65536</string>
      <string>200000</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
  </dict>
</plist>
```

Then load it:
```bash
sudo launchctl load -w /Library/LaunchDaemons/limit.maxfiles.plist
```

#### 3. Tenant Configuration (via RPC)

If the Phoenix server is running with distributed Erlang:

```bash
# Start server with distributed node name
iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server

# Setup tenant via RPC
elixir --name setup@127.0.0.1 --cookie reactive_proxy_secret -e '
  Node.connect(:"reactive_proxy@127.0.0.1")
  :rpc.call(:"reactive_proxy@127.0.0.1", ReactiveProxy.Testing.LoadTestSetup, :ensure_setup, [])
'
```

#### 4. Tenant Configuration (via UI)

Alternatively, create the tenant manually:

1. Go to http://localhost:4000/admin/tenants
2. Create tenant named "Load Test"
3. Create a proxy user named "Load Test User" with IP auth mode
4. Add IP address 127.0.0.4 to the proxy user

### Remote Testing Setup

#### 1. API Key

Create an API key in the Phoenix UI:
1. Log in to http://your-server:4000
2. Go to Settings > API Keys
3. Create a new API key with appropriate permissions
4. Save the key value for the `TEST_API_KEY` environment variable

#### 2. Load Test Tenant

Find or create the Load Test tenant:
1. Go to http://your-server:4000/admin/tenants
2. Find or create a tenant for load testing
3. Copy the UUID for the `LOAD_TEST_TENANT_ID` environment variable

#### 3. Environment Variables

Required environment variables for remote testing:

| Variable | Description | Example |
|----------|-------------|---------|
| `PROXY_HOST` | Proxy server hostname/IP | `staging.example.com` |
| `PROXY_PORT` | Proxy server port | `8888` |
| `PHOENIX_HOST` | Phoenix web server hostname/IP | `staging.example.com` |
| `PHOENIX_PORT` | Phoenix web server port | `4000` |
| `TEST_API_KEY` | API key for configuration | `your-api-key-here` |
| `LOAD_TEST_TENANT_ID` | Load test tenant UUID | `uuid-here` |

Create a `.env.test` file or export directly:

```bash
# Copy example file
cp env.test.example .env.test

# Edit with your values
nano .env.test

# Source it
source .env.test
```

## Test Reports

Test output is automatically saved to timestamped report files in `load_test/reports/`:

```
load_test/reports/
├── http_s1_20260118_092531.log      # HTTP scenario 1
├── http2_s2_20260118_092531.log     # HTTP/2 scenario 2
├── websocket_s3_20260118_093000.log # WebSocket scenario 3
└── ...
```

Report filenames include:
- Protocol (http, https, http2, websocket)
- Scenario number (s1, s2, etc.)
- Timestamp (YYYYMMDD_HHMMSS)

Reports include full test output, metrics, comparison tables, and any errors encountered.

## Architecture

### Components

```
load_test/
├── run_load_test.sh          # Main entry point (bash wrapper)
├── setup_load_test.sh        # One-time setup script
├── load_test.exs             # Main Elixir test runner
├── LOAD_TEST.md              # This documentation
├── TUNING.md                 # Performance tuning guide
├── reports/                  # Test output reports (timestamped)
└── support/
    ├── setup.exs             # IP/tenant configuration helpers
    ├── common.exs            # Shared utilities and display functions
    ├── mock_server.exs       # Bandit-based mock HTTP servers
    ├── websocket_mock_server.exs # Bandit-based WebSocket echo servers
    ├── connection_tracker.exs # Connection/stream tracking
    ├── http1_client.exs      # HTTP/1.1 client (Mint-based)
    ├── http2_client.exs      # HTTP/2 client (Mint-based)
    └── websocket_client.exs  # WebSocket client (raw TCP with frame encoding)
```

### Flow

1. **Setup Phase**
   - Enable PerformanceMetrics telemetry on running Phoenix server
   - Configure Load Test tenant for the target protocol
   - Start embedded mock servers (auto-cleanup on exit)

2. **Test Phase**
   - For each scenario:
     - Run direct tests (client → mock server)
     - Run proxy tests (client → proxy → mock server)
     - Collect metrics

3. **Report Phase**
   - Display comparison tables
   - Show connection/multiplexing stats
   - Print PerformanceMetrics summary from server

### IP Allocation

| IP Address | Purpose |
|------------|---------|
| 127.0.0.1 | Default/production development |
| 127.0.0.2 | Legacy integration tests |
| 127.0.0.3 | System test tenant |
| 127.0.0.4 | **Load test tenant** |
| 127.0.0.5 | System test tenant 2 |

### Mock Server Ports

| Protocol | Default Base Port | Count |
|----------|-------------------|-------|
| HTTP | 9999 | 100 ports (9999-10098) |
| HTTPS | 9443 | 100 ports (9443-9542) |
| HTTP/2 | 9443 | 100 ports (9443-9542) |
| WebSocket | 19800 | 100 ports (19800-19899) |

## Troubleshooting

### "Too many open files" (emfile)

The server was started without sufficient file descriptor limits.

```bash
# Restart with high limits
./scripts/start_server.sh
```

### "Load test IP not configured"

The loopback alias is missing.

```bash
# macOS
sudo ifconfig lo0 alias 127.0.0.4 up

# Linux
sudo ip addr add 127.0.0.4/32 dev lo
```

### "Proxy server not running"

The Phoenix server isn't running on port 8888.

```bash
./scripts/start_server.sh
# or
iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server
```

### "Could not connect to Phoenix server"

The server wasn't started with distributed Erlang.

```bash
# Use the start script or start manually with:
iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server
```

### Viewing Load Test Traffic

To see load test traffic in the monitor UI:
1. Go to http://localhost:4000/admin/tenants
2. Add yourself as a member of the "Load Test" tenant
3. Switch to "Load Test" context in the UI

## Related Documentation

- [TUNING.md](TUNING.md) - Performance tuning, configuration parameters, and monitoring
- `docs/LIVEVIEW_PERFORMANCE.md` - LiveView optimization under load
- `docs/GENERIC_STREAM_BUFFER_DESIGN.md` - High-frequency message handling
