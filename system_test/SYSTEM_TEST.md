# System Tests

> **Note:** This folder was renamed from `integration_tests/` to `system_tests/` to better reflect the nature of these tests - they test the complete system end-to-end against a running proxy server.

System tests verify ReactiveProxy functionality against a running proxy server. Unlike unit tests, these make real HTTP requests through the proxy and verify end-to-end behavior including database recording.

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

```bash
# 1. One-time setup (creates test tenants)
mix run system_tests/setup_tenants.exs

# 2. Setup loopback aliases (required each boot)
sudo system_tests/support/setup_test_network.sh

# 3. Start the proxy server
iex -S mix phx.server

# 4. Run all system tests (in another terminal)
./system_tests/run_system_tests.sh
```

## Setup Requirements

### 1. Test Tenants

Run the setup script to create dedicated test tenants:

```bash
mix run system_tests/setup_tenants.exs
```

This creates:

| Tenant | IP | Purpose |
|--------|-----|---------|
| System Test | 127.0.0.3 | Primary tests |
| System Test 2 | 127.0.0.5 | Multi-tenancy tests |

### 2. Loopback Aliases

System tests use dedicated loopback IPs. Set them up each boot:

```bash
# macOS
sudo ifconfig lo0 alias 127.0.0.3 up
sudo ifconfig lo0 alias 127.0.0.5 up
sudo ifconfig lo0 alias 127.0.0.99 up

# Or use the script
sudo system_tests/support/setup_test_network.sh
```

### 3. Running Proxy Server

The proxy must be running on port 8888:

```bash
iex -S mix phx.server
```

## Running Tests

### Run All Tests

```bash
./system_tests/run_system_tests.sh
```

### Run Specific Test File

```bash
./system_tests/run_system_tests.sh system_tests/proxy_auth_test.exs
```

### Run With Network Setup

```bash
./system_tests/run_system_tests.sh --setup-network
```

### Command Line Options

| Option | Description |
|--------|-------------|
| `--setup-network` | Setup loopback aliases before running |
| `--cleanup-network` | Remove loopback aliases after running |
| `--skip-loopback` | Skip tests requiring loopback aliases |
| `--help` | Show help message |

## Test Reports

Test output is automatically saved to timestamped files:

```
system_tests/reports/
├── system_tests_20260118_092741.log
├── system_tests_20260118_093005.log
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

Tests use dedicated IPs to avoid conflicts:

| IP | Purpose |
|----|---------|
| 127.0.0.1 | Production/development (DO NOT USE) |
| 127.0.0.2 | Legacy integration tests |
| 127.0.0.3 | System Test tenant |
| 127.0.0.5 | System Test 2 tenant |
| 127.0.0.99 | Unauthorized IP (auth rejection tests) |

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
   mix run system_tests/setup_tenants.exs
   ```

3. Refresh auth cache (if server was already running):
   ```bash
   elixir --name debug@127.0.0.1 --cookie reactive_proxy_secret \
     -e ':rpc.call(:"reactive_proxy@127.0.0.1", ReactiveProxy.Proxy.Authenticator, :init_cache, [])'
   ```

### Tests timing out

Ensure TestServer can bind to ports. Check for port conflicts:
```bash
lsof -i :9000-9100
```

## Related Documentation

- [PLAN.md](PLAN.md) - Detailed test coverage and gap analysis
- [docs/TESTING.md](../docs/TESTING.md) - Overall testing guide
- [docs/TESTING_STRATEGY.md](../docs/TESTING_STRATEGY.md) - Testing philosophy and test pyramid
- [docs/TEST_EXAMPLES.md](../docs/TEST_EXAMPLES.md) - Code examples for writing tests
- [docs/CERTIFICATE_TESTING_GUIDE.md](../docs/CERTIFICATE_TESTING_GUIDE.md) - SSL/TLS testing specifics
