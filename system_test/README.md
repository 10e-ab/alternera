# System Test Directory

This directory contains end-to-end system tests for ReactiveProxy that run against a live, externally running proxy server.

## ⚠️ One Suite at a Time

**Never start a system test run while another one is active** (including the
Observatory scheduled runs, which fire every 2 hours at :30 and take ~30
minutes). All suites share the same two test tenants and continuously mutate
their settings via the system API — protocol preferences, rate limits, proxy
users. Concurrent suites overwrite each other's tenant state mid-test and
produce false failures that convincingly imitate real proxy bugs:

- **502** — a concurrent suite reverting `outbound_protocol_preference` flips
  requests off the H1→H2 bridge onto plain HTTP/1.1 against an HTTP/2-only
  test upstream.
- **407 / 429** — proxy-user mutations invalidate the IP-auth cache; a burst
  of unauthenticated-looking requests can trip the `AuthRateLimiter` into a
  60-second IP block that cascades across subsequent test files.

Check before running, and when diagnosing any flaky failure, first confirm the
failing run did not overlap another suite:

```bash
pgrep -fa run_system_test.sh    # must print nothing before you start
ls -t system_test/reports/      # scheduled-run reports are named *_HHMMSS
```

## 📁 Directory Structure

```
system_test/
├── README.md                          # This file
├── run_system_test.sh                 # Test runner script
├── setup_tenants.exs                  # Database seeding for test tenants
├── reports/                           # Test execution reports (timestamped)
├── support/                           # Test utilities and helpers
│   ├── system_test_bootstrap.ex       # Test environment bootstrap
│   ├── system_test_helper.ex          # Common helper functions
│   ├── protocol_assertion.ex          # Protocol-specific assertions
│   ├── alpn_simulator.ex              # ALPN negotiation simulator
│   └── protocol_test_server.ex        # Custom protocol test server
└── *_test.exs                         # Individual test files
```

## 🧪 Test Categories

### Protocol Boundary Tests (19 files)

Comprehensive HTTP/1.1 ↔ HTTP/2 protocol conversion testing:

**Phase 1: Critical Boundaries**
- `body_conversion_chunked_to_http2_test.exs` - Chunked encoding → DATA frames
- `body_conversion_http2_to_chunked_test.exs` - DATA frames → Chunked encoding
- `connection_pool_protocol_isolation_test.exs` - Protocol-specific connection pooling

**Phase 2: Translation & Edge Cases**
- `protocol_downgrade_graceful_test.exs` - HTTP/2 → HTTP/1.1 graceful fallback
- `protocol_upgrade_negotiation_test.exs` - HTTP/1.1 → HTTP/2 upgrade paths
- `http_method_translation_test.exs` - All HTTP methods across protocols
- `header_translation_http1_to_http2_test.exs` - Headers → Pseudo-headers
- `header_translation_http2_to_http1_test.exs` - Pseudo-headers → Headers
- `status_code_edge_cases_test.exs` - Uncommon/edge case status codes
- `connection_close_protocol_mismatch_test.exs` - Connection lifecycle semantics
- `flow_control_interop_test.exs` - WINDOW_UPDATE ↔ Chunked encoding
- `protocol_error_recovery_test.exs` - Error handling and recovery

**Phase 3: Advanced Scenarios**
- `websocket_protocol_test.exs` - WebSocket upgrade handling
- `tls_alpn_advanced_test.exs` - ALPN negotiation edge cases
- `connection_pool_advanced_test.exs` - Connection pool stress testing
- `trailer_headers_test.exs` - HTTP trailer header handling
- `protocol_switching_stress_test.exs` - Rapid protocol switching stress
- `http2_settings_frames_test.exs` - HTTP/2 SETTINGS frame handling
- `h2c_cleartext_advanced_test.exs` - HTTP/2 over cleartext (h2c)

### Other System Tests

- `alpn_mismatch_test.exs` - ALPN protocol mismatch scenarios
- `body_storage_threshold_test.exs` - Body storage size threshold handling
- `http2_only_upstream_test.exs` - HTTP/2-only upstream servers
- `http2_to_http2_passthrough_test.exs` - HTTP/2 end-to-end passthrough
- `proxy_authentication_test.exs` - Proxy authentication flows
- And more...

## 🚀 Running Tests

### Prerequisites

1. **Start the proxy server:**
   ```bash
   iex -S mix phx.server
   ```

2. **Ensure database is ready:**
   ```bash
   mix ecto.create && mix ecto.migrate
   ```

3. **Seed test data:**
   ```bash
   mix run system_test/setup_tenants.exs
   ```

### Run All Tests

```bash
./system_test/run_system_test.sh
```

### Run Specific Tests

```bash
# Single test file
./system_test/run_system_test.sh system_test/body_conversion_chunked_to_http2_test.exs

# Multiple test files
./system_test/run_system_test.sh \
  system_test/protocol_downgrade_graceful_test.exs \
  system_test/protocol_upgrade_negotiation_test.exs

# Pattern matching
./system_test/run_system_test.sh system_test/protocol_*.exs
```

### Run Protocol Tests Only

```bash
./system_test/run_system_test.sh \
  system_test/body_conversion_*.exs \
  system_test/protocol_*.exs \
  system_test/header_translation_*.exs \
  system_test/flow_control_*.exs \
  system_test/*_advanced_test.exs
```

## 📊 Test Reports

All test runs generate timestamped reports in `system_test/reports/`:

```
system_test/reports/system_test_20260214_143022.log
```

Reports include:
- Individual test results
- Error messages and stack traces
- Summary statistics (passed/failed/skipped)
- Execution timestamps

## 🛠️ Test Utilities

### SystemTestHelper

Common helper functions for making requests and managing test data:

```elixir
# Make proxy request
{response, test_id} = SystemTestHelper.make_proxy_request(
  to: "https://example.com/api",
  method: :post,
  headers: [{"content-type", "application/json"}],
  body: ~s({"key": "value"})
)

# Wait for exchange to be recorded
exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

# Get system test tenant
tenant = SystemTestHelper.get_system_test_tenant()

# Update tenant protocol preference
{:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
```

### ProtocolAssertion

Protocol-specific assertions:

```elixir
# Assert protocol used
ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

# Assert header removed/present
ProtocolAssertion.assert_header_removed(exchange, "connection")
ProtocolAssertion.assert_header_present(exchange, "content-type")
```

### AlpnSimulator

Simulate different ALPN scenarios:

```elixir
# Start server advertising both h2 and http/1.1
{:ok, server_pid} = AlpnSimulator.start_scenario(:both, port: 9443)

# Start HTTP/2-only server
{:ok, server_pid} = AlpnSimulator.start_scenario(:h2_only, port: 9444)

# Cleanup
AlpnSimulator.stop(server_pid)
```

## 📝 Writing New Tests

### Test Template

```elixir
# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers (if needed)
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.MyTest do
  @moduledoc """
  Test description...

  Run with: ./system_test/run_system_test.sh system_test/my_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    :ok
  end

  describe "My test scenarios" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      %{tenant: tenant}
    end

    test "my test scenario", %{tenant: tenant} do
      # Test implementation
      assert true
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
```

> **The trailing runner is mandatory.** With `autorun: false` and no
> `ExUnit.run()`, the file loads, runs nothing, and exits 0. `run_system_test.sh`
> now fails any file that produces no ExUnit summary line rather than reporting
> it as a pass.

### Best Practices

1. **Always use `async: false`** - System tests share the proxy server
2. **Include `@moduletag :system_test`** - Enables filtering
3. **Clean up resources in `on_exit`** - Reset tenant settings, stop servers
4. **Use meaningful test names** - Describe what's being tested
5. **Log important events** - Helps with debugging failures
6. **Wait for exchanges** - Use `wait_for_exchange_by_test_id/2`
7. **Test both success and failure** - Cover error scenarios

## 🔍 Validation

Validate the test suite structure:

```bash
./scripts/validate_protocol_tests.sh
```

This checks:
- All expected test files present
- Proper test file structure
- Utility modules available
- CI configuration valid
- Documentation complete

## 📚 Documentation

For detailed information on protocol testing:

- **[Protocol Testing Guide](../docs/PROTOCOL_TESTING_GUIDE.md)** - Comprehensive guide
- **[Protocol Test Completion Summary](../docs/PROTOCOL_TEST_COMPLETION_SUMMARY.md)** - Implementation summary
- **[System Testing Overview](../docs/SYSTEM_TESTING.md)** - General system testing info

## 🤖 CI/CD

System tests run automatically in GitHub Actions:

```yaml
# .github/workflows/system-tests.yml
- name: Run protocol boundary system tests
  run: ./system_test/run_system_test.sh [test files...]
```

Tests run on:
- Push to `main` or `feat/*` branches
- Pull requests to `main`

## 🐛 Troubleshooting

### "Proxy server not running"

Start the proxy server before running tests:
```bash
iex -S mix phx.server
```

### "Exchange not found"

- Verify proxy server is processing requests
- Check database migrations are current
- Increase wait timeout in test

### Test timeouts

For large payload tests, increase task timeout:
```elixir
Task.await_many(tasks, 60_000)  # 60 seconds
```

### Port conflicts

Ensure `async: false` is set in test modules to prevent port conflicts.

## 📈 Test Statistics

- **Total test files:** 19 protocol tests + additional system tests
- **Total scenarios:** 200+ individual test cases
- **Code coverage:** HTTP/1.1 ↔ HTTP/2 conversion, ALPN, WebSocket, flow control, errors
- **Lines of test code:** ~11,000 lines

## 🔗 Related

- **Load Tests:** `../load_test/` - Performance and stress testing
- **Unit Tests:** `../test/` - Component-level unit tests
- **Integration Tests:** `../test/integration/` - In-process integration tests

---

**Last Updated:** February 2026
**Maintained By:** ReactiveProxy Team
