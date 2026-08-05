# ReactiveProxy

A powerful HTTP/HTTPS proxy with real-time traffic monitoring, mocking capabilities, and comprehensive request/response inspection.

## 🚀 Quick Start

### Option 1: Automated Setup (Recommended)
```bash
# Clone the repository
git clone https://github.com/yourusername/reactive_proxy.git
cd reactive_proxy

# Run the automated setup script
./scripts/setup.sh

# Start the application
make server
```

### Option 2: Docker + Local Mix (Recommended for Development)
```bash
# Clone the repository
git clone https://github.com/yourusername/reactive_proxy.git
cd reactive_proxy

# Start PostgreSQL in Docker
docker-compose -f docker-compose.simple.yml up -d

# Setup and run the app locally
mix setup
mix phx.server
```

### Option 3: Full Docker Setup
For a complete Docker deployment (takes longer to build):
```bash
# For development with hot reload
docker-compose -f docker-compose.dev.yml up

# For production-like setup
docker-compose up -d --build
```

For detailed Docker setup instructions, see [Docker Setup Guide](docs/DOCKER_SETUP.md).

### Option 4: Manual Setup
```bash
# Install dependencies and setup database
make setup

# Or do it step by step:
mix deps.get
mix ecto.setup
mix assets.setup

# Start the server
mix phx.server
```

## 📋 Prerequisites

- **Elixir** 1.15+ and **Erlang/OTP** 25+
- **PostgreSQL** 18+ (required for native `uuidv7()` and `uuid_extract_timestamp()`)
- **Docker** and **Docker Compose** (optional)

### Installing Prerequisites

**macOS:**
```bash
brew install elixir postgresql@18
brew services start postgresql@18
```

**Ubuntu/Debian:**
```bash
# Add Erlang Solutions repository
wget https://packages.erlang-solutions.com/ubuntu/erlang_solutions.asc
sudo apt-key add erlang_solutions.asc
sudo apt-get update

# Install dependencies
sudo apt-get install elixir postgresql postgresql-contrib
sudo systemctl start postgresql
```

## 🔧 Configuration

1. **Environment Variables**: Copy `.env.example` to `.env` and update:
```bash
cp .env.example .env
# Edit .env with your settings
```

2. **Database**: Default configuration uses:
   - Username: `postgres`
   - Password: `postgres`
   - Database: `reactive_proxy_dev`

3. **Ports**:
   - Web Interface: `http://localhost:4000`
   - HTTP Proxy: `http://localhost:8888`

## 🎯 Getting Started

After setup, you can:

1. **Access the Web Interface**:
   - Navigate to [http://localhost:4000](http://localhost:4000)
   - On your first visit the app asks you to set the administrator password
     (first-run setup). Afterwards sign in with:
     - Login: `admin@example.com` (PRO) / `admin` (Free mode)
   - **⚠️ Important**: Complete first-run setup before exposing the instance
     to a network. Lost the password? Reset it with
     `mix reactive_proxy.reset_admin_password` on the server

2. **Configure Your HTTP Client**:
   - Set HTTP proxy to: `http://localhost:8888`
   - For HTTPS, the proxy will auto-generate certificates

3. **Monitor Traffic**:
   - Real-time traffic view at `/monitor`
   - Search historical data at `/search`
   - Configure settings at `/settings`

## 🧪 Testing

The project includes both unit tests and integration tests:

### Unit Tests
Run unit tests (default):
```bash
mix test                    # Run all unit tests
mix test test/path/to/file # Run specific test file
mix test --failed          # Re-run failed tests
```

### Integration Tests
Integration tests verify the proxy's behavior with real HTTP traffic. They require the proxy server to be running.

**Prerequisites:**
1. Start the proxy server: `mix phx.server` (must be running on port 8888)
2. The mock server will be started automatically if needed

**Running integration tests:**
```bash
# Run the integration test suite
elixir scripts/run_integration_tests.exs

# The script will:
# - Check that the proxy is running on port 8888
# - Start a mock server on port 9999 if needed
# - Run comprehensive HTTP proxy tests
# - Display results with pass/fail status
```

**ExUnit Integration Tests (Advanced):**
The project also includes ExUnit-based integration tests in `test/integration/`. These are excluded by default to prevent conflicts with the running server.

```bash
# Run ExUnit integration tests (requires special setup)
mix test --no-start --only integration
```

### System Tests
End-to-end tests that run against a live, externally running proxy server. These test real-world scenarios including protocol handling, body storage, and tenant-specific behavior.

```bash
# Run all system tests
./system_test/run_system_test.sh

# Run a specific test file
./system_test/run_system_test.sh system_test/body_storage_threshold_test.exs

# Run with network setup (for tests requiring loopback aliases)
./system_test/run_system_test.sh --setup-network
```

**Prerequisites:** Proxy server running on port 8888, Phoenix on port 4000, and system test tenants set up (`mix run system_test/setup_tenants.exs`). See [System Test Documentation](system_test/SYSTEM_TEST.md) for details.

> **⚠️ Never run system tests while another suite is already running.** All
> system tests share the same two test tenants and continuously PATCH their
> settings (protocol preferences, rate limits, auth state). Two concurrent
> suites — e.g. a manual run overlapping an Observatory **scheduled run**
> (every 2 hours at :30) — silently corrupt each other's results with
> false 407/429/502 failures that look like real proxy bugs. Before starting
> a manual run, check nothing is active:
>
> ```bash
> pgrep -fa run_system_test.sh   # must print nothing
> ```
>
> The same applies to diagnosing flakes: a failure observed while two suites
> overlapped proves nothing. Re-run in isolation before filing or fixing.

### Load Tests
Performance tests that measure proxy throughput under various traffic conditions.

```bash
# Start the server with high file descriptor limits
./scripts/start_server.sh

# Run load tests by protocol
./load_test/run_load_test.sh http       # HTTP/1.1
./load_test/run_load_test.sh https      # HTTPS
./load_test/run_load_test.sh http2      # HTTP/2
./load_test/run_load_test.sh websocket  # WebSocket

# Run a specific scenario (1=light, 2=medium, 3=heavy, 4=peak, 5=overload)
./load_test/run_load_test.sh http -s 3
```

See [Load Test Documentation](load_test/LOAD_TEST.md) and [Tuning Guide](load_test/TUNING.md) for details.

## 🔒 Security Notes

- User registration is disabled by default
- Additional users must be created through the admin interface
- SSL certificates are auto-generated for HTTPS interception
- Sensitive data can be masked using the Data Masking feature

## Configuration

### Proxy Timeouts

ReactiveProxy supports configurable timeouts for different phases of request processing. By default, the proxy allows up to 10 minutes for upstream responses while using shorter timeouts for client connections.

Key timeout settings:
- **Client timeouts**: 30s for initial request, 60s for body upload
- **Upstream timeouts**: 10 minutes for response, 30s for connection
- **Tunnel timeouts**: 30s idle timeout for HTTPS CONNECT tunnels

See [Timeout Configuration Documentation](docs/TIMEOUT_CONFIGURATION.md) for detailed configuration options and examples.

### Forwarding paths (HTTP/1.1)

ReactiveProxy can forward HTTP/1.1 traffic in two modes:

- **Parse-and-reserialize (default)** — every request is parsed, recorded, and reserialized to the upstream. All recording, redaction, and routing-rule features apply.
- **Byte-faithful (opt-in per tenant)** — the proxy parses just enough for routing decisions but copies the original client bytes to the upstream verbatim. Useful for upstreams that enforce header case, ordering, or signed canonical-headers schemes.

Toggle via the tenant settings page: uncheck "Force parse-and-reserialize for HTTP/1.1". Some recording-related settings become no-ops on the byte-faithful path; no `X-Forwarded-For` is injected. See [docs/BYTE_FAITHFUL_FORWARDING.md](docs/BYTE_FAITHFUL_FORWARDING.md) and the spec at [`specs/021-implement-a-byte/`](specs/021-implement-a-byte/) for details.

## 📝 Development

For the project todo list and upcoming features, see [TODO.md](TODO.md).

## About

ReactiveProxy is developed by [10e](https://www.10e.se).
