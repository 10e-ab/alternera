# System Tests

> **Note:** This folder was renamed from `integration_tests/` to `system_test/` to better reflect the nature of these tests - they test the complete system end-to-end against a running proxy server.

System tests verify Alternera functionality against a running proxy server. Unlike unit tests, these make real HTTP requests through the proxy and verify end-to-end behavior including database recording.

## Why System Tests?

System tests complement unit tests by validating:

- **Real proxy behavior** - Requests flow through the actual proxy stack
- **Database recording** - Exchanges are correctly persisted with all fields
- **Multi-tenancy** - Tenant isolation works correctly
- **Protocol handling** - HTTP/1.1, HTTP/2, HTTPS, WebSocket all work end-to-end
- **Feature integration** - Routing rules, mocks, redaction work together

### Test Philosophy

- **Flow**: Make request → Verify response → Check DB recording → Verify every field
- **Database**: Uses the dev database where the proxy records data
- **Upstream**: Uses TestServer mock servers for predictable responses
- **Isolation**: Uses dedicated test tenants and loopback IPs to avoid conflicts

## Quick Start

### Local Testing (Default)

```bash
# 1. One-time setup (creates test tenants)
mix run system_test/setup_tenants.exs

# 2. Setup loopback aliases (required each boot)
sudo system_test/support/setup_test_network.sh

# 3. Start the proxy server
iex -S mix phx.server

# 4. Run all system tests (in another terminal)
./system_test/run_system_test.sh
```

### Remote Server Testing

```bash
# 1. Configure environment variables
export PROXY_HOST=staging.example.com
export PROXY_PORT=8888
export PHOENIX_HOST=staging.example.com
export PHOENIX_PORT=4000
export TEST_TENANT_ID=your-test-tenant-id
export TEST_API_KEY=your-api-key-here

# 2. Run tests against remote server
./system_test/run_system_test.sh
```

See `env.test.example` in the project root for all configuration options.

## Setup Requirements

### Local Testing Setup

#### 1. Test Tenants

Run the setup script to create dedicated test tenants:

```bash
mix run system_test/setup_tenants.exs
```

This creates:

| Tenant | IP | Purpose |
|--------|-----|---------|
| System Test | 127.0.0.3 | Primary tests |
| System Test 2 | 127.0.0.5 | Multi-tenancy tests |

#### 2. Loopback Aliases

System tests use dedicated loopback IPs. Set them up each boot:

```bash
# macOS
sudo ifconfig lo0 alias 127.0.0.3 up
sudo ifconfig lo0 alias 127.0.0.5 up
sudo ifconfig lo0 alias 127.0.0.99 up

# Or use the script
sudo system_test/support/setup_test_network.sh
```

#### 3. Running Proxy Server

The proxy must be running on port 8888:

```bash
iex -S mix phx.server
```

### Remote Testing Setup

#### 1. API Key

Create an API key in the Phoenix UI:
1. Log in to http://your-server:4000
2. Go to Settings > API Keys
3. Create a new API key
4. Save the key value for the `TEST_API_KEY` environment variable

#### 2. Tenant ID

Find your test tenant's UUID:
1. Go to http://your-server:4000/admin/tenants
2. Click on your test tenant
3. Copy the UUID from the URL or tenant details
4. Use this for the `TEST_TENANT_ID` environment variable

#### 3. Environment Variables

Set the required environment variables:

```bash
export PROXY_HOST=your-server.com
export PROXY_PORT=8888
export PHOENIX_HOST=your-server.com
export PHOENIX_PORT=4000
export TEST_TENANT_ID=your-tenant-uuid
export TEST_API_KEY=your-api-key
```

Or create a `.env.test` file (copy from `env.test.example`) and source it:

```bash
cp env.test.example .env.test
# Edit .env.test with your values
source .env.test
```

## Running Tests

### Run All Tests

```bash
./system_test/run_system_test.sh
```

### Run Specific Test File

```bash
./system_test/run_system_test.sh system_test/proxy_auth_test.exs
```

### Run With Network Setup

```bash
./system_test/run_system_test.sh --setup-network
```

### Command Line Options

| Option | Description |
|--------|-------------|
| `--setup-network` | Setup loopback aliases before running |
| `--cleanup-network` | Remove loopback aliases after running |
| `--skip-loopback` | Skip tests requiring loopback aliases |
| `--help` | Show help message |

The runner exits with 1 when a file fails, when a file runs no tests, and, before
it runs anything, when a file named on the command line does not exist.

On a Mac, 85 files (every pipeline file plus the HTTP/1.1 ones, 2,327 tests) took
about 20 minutes on 2027-01-01. The body files take the most: they move up to
100 MB per test, and `--quick` leaves those cases out.

## Test Reports

Test output is automatically saved to timestamped files:

```
system_test/reports/
├── system_test_20260118_092741.log
├── system_test_20260118_093005.log
└── ...
```

Reports include:
- Full test output with pass/fail status
- Timestamps for each test file
- Summary of passed/failed tests

## Test Coverage (~515 tests)

| Category | Tests | Description |
|----------|-------|-------------|
| HTTP Exchange Recording | 20 | Request/response fields, body storage |
| Authentication | 15 | IP auth, Basic auth, rejection |
| Multi-tenancy | 7 | Data isolation, settings isolation |
| Data Protection | 9 | Header/query/body redaction |
| Routing Rules | 11 | Conditions, transformations, priority |
| Routing Transformations | 21 | Headers, query, path, body transforms |
| Mock/Spy Testing | 17 | Mock responses, spy assertions |
| WebSocket | 12 | Connection, messages, lifecycle |
| SSL/TLS | 17 | Certificates, errors, MITM |
| HTTP/2 | 8 | Inbound, outbound, multiplexing |
| Large Payloads | 14 | File storage, truncation |
| Error Handling | 17 | DNS, timeout, connection errors |
| Connection Pooling | 9 | Reuse, isolation, exhaustion |
| Edge Cases | 35 | Malformed requests, encoding |

## IP Allocation

**Local Testing Only** - Tests use dedicated IPs to avoid conflicts:

| IP | Purpose |
|----|---------|
| 127.0.0.1 | Production/development (DO NOT USE) |
| 127.0.0.2 | Legacy integration tests |
| 127.0.0.3 | System Test tenant (local only) |
| 127.0.0.5 | System Test 2 tenant (local only) |
| 127.0.0.97 | Companion relay `tls+ip` mode — customer tenant (`dial_bind`) |
| 127.0.0.98 | Companion relay `tls+ip` mode — System Test tenant |
| 127.0.0.99 | Unauthorized IP (auth rejection tests) — **must never map to a client** |

⚠️ **`127.0.0.99` must stay unmapped.** It is the address
`proxy_authentication_test.exs` and `security_hardening_test.exs` use as their
*unauthorized* source. Give it an IP-auth client and those requests
authenticate and return the upstream's response — 11 tests then fail asserting
`407` against a `404` that came from `example.com`, with nothing in the failure
output pointing at the fixture. Relay/tunnel fixtures belong on `.97`/`.98`.

**Remote Testing** - Set `TEST_AUTH_MODE=basic`: the suite mints per-run basic-auth
clients via the target's test-mode API and authenticates every proxy connection
with `Proxy-Authorization` — no loopback aliases needed; `requires_ip_auth` and h2c
tests are excluded automatically. (The previously documented `X-Test-Tenant-ID`
header mechanism was never implemented server-side.)

**Behind the companion tunnel** - Set `TEST_AUTH_MODE=none`: the suite sends no
proxy credentials and binds no source IP, because the tunnel authenticates to the
secure ingress with its own client certificate. `requires_ip_auth` and loopback-alias
tests are excluded as in basic mode; `TEST_API_KEY` is still needed for the test-mode
API on the Phoenix port. Point `PROXY_HOST`/`PROXY_PORT` at the tunnel's local
listener.

## Critical Rules

### Never Create Random Tenants

Tests must use pre-configured tenants only:
```elixir
# Correct
tenant = IntegrationTestHelper.get_system_test_tenant()

# Wrong - never do this
tenant = create_random_tenant()
```

### Never Delete Exchange Data

Use unique test IDs to find specific exchanges:
```elixir
{response, test_id} = make_proxy_request(opts)
exchange = wait_for_exchange_by_test_id(tenant_id, test_id)
```

### Never Sleep for a Pipeline Change

`PipelineScenarioHelper.create_pipeline!/4` and `propagate/1` return when the
proxy uses the change. Elsewhere, call `SystemTestHelper.settle_pipelines/1`
after a create, update or delete, not `Process.sleep/1`. It clears the
pipeline caches itself, so a test of the clear that a save makes calls
`SystemTestHelper.wait_for_pipeline_engine/0` instead, which only waits. A file
creates pipelines again for every matrix row, so a fixed sleep adds up to most
of a run.

Make API calls with `Req`. The bootstrap gives those calls a `user-agent` for
which a development server skips its checks before each request (recompile,
migrations), about 200 ms a call. Its own first call goes without that name: a
compile error or a pending migration on the server stops the file there, with
the error text.

### Never Use 127.0.0.1

This IP is reserved for production/development traffic.

## Troubleshooting

### "Proxy server not running on port 8888"

Start the proxy server:
```bash
iex -S mix phx.server
```

### "Authentication failed" or 407 errors

1. Verify loopback aliases are configured:
   ```bash
   ping -c 1 127.0.0.3
   ```

2. Verify test tenants exist:
   ```bash
   mix run system_test/setup_tenants.exs
   ```

3. Refresh auth cache (if server was already running):
   ```bash
   elixir --name debug@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
     -e ':rpc.call(:"alternera@127.0.0.1", Alternera.Proxy.Authenticator, :init_cache, [])'
   ```

### Tests timing out

Ensure TestServer can bind to ports. Check for port conflicts:
```bash
lsof -i :9000-9100
```

## Related Documentation

- [PLAN.md](PLAN.md) - Detailed test coverage and gap analysis
- [docs/PROTOCOL_TESTING_GUIDE.md](../docs/PROTOCOL_TESTING_GUIDE.md) - Writing protocol-matrix system tests
- [docs/internals/](../docs/internals/) - The internals guide; its testing chapter describes the test tiers
