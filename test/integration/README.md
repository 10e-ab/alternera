# Integration Tests for ReactiveProxy

This directory contains end-to-end integration tests for the ReactiveProxy server.

## Prerequisites

**IMPORTANT**: These tests require a running instance of ReactiveProxy with authentication configured.

### ⚠️ Current Limitation

**These tests currently have a database environment mismatch issue:**
- Tests run in TEST environment → query `reactive_proxy_test` database
- Proxy runs in DEV environment → writes to `reactive_proxy_dev` database
- **Result**: Tests can't find the exchanges the proxy recorded

**Workaround options:**
1. **Manual verification**: Run the proxy, make requests, check the dev database manually
2. **Use the web UI**: View exchanges at http://localhost:4000/monitor
3. **Query dev database**: Use `psql` to verify recordings in `reactive_proxy_dev`

**TODO**: Refactor tests to either:
- Start the proxy programmatically in test environment, OR
- Configure tests to query the dev database instead

### Setup Steps

1. **Start the proxy server** (in terminal 1):
   ```bash
   mix phx.server
   ```

   The server should be running on `http://localhost:8888` (proxy) and `http://localhost:4000` (web UI).

2. **Ensure authentication is configured**:
   - The proxy requires authentication (Basic, IP-based, or API key)
   - For testing, ensure your local IP (`127.0.0.1` or `127.0.0.2`) is whitelisted
   - Or set up a test user with credentials

3. **Verify proxy is accessible**:
   ```bash
   curl --proxy http://localhost:8888 -k https://httpbin.org/get
   ```

   If you get a 407 error, authentication is not configured correctly.

## Running Tests

### Run all integration tests

```bash
MIX_ENV=test mix test --only integration
```

### Run specific test file

```bash
# HTTP/2 body capture tests
MIX_ENV=test mix test test/integration/http2_body_capture_test.exs --only integration

# Streaming modes tests (HTTP/1.1 vs HTTP/2)
MIX_ENV=test mix test test/integration/streaming_modes_test.exs --only integration
```

### Run with trace for debugging

```bash
MIX_ENV=test mix test test/integration/streaming_modes_test.exs --only integration --trace
```

### Run with max failures limit

```bash
MIX_ENV=test mix test --only integration --max-failures 3
```

## Test Categories

### `http2_body_capture_test.exs`

Tests HTTP/2 streaming body capture functionality:

- ✅ GET response body capture via streaming
- ✅ POST request/response body capture
- ✅ Binary response body capture (images)
- ✅ Large file storage (5MB+)
- ✅ Duplicate entry prevention
- ✅ Error response body capture (502, 404, etc)

### `streaming_modes_test.exs`

Tests different HTTP streaming modes:

**HTTP/1.1 Chunked Transfer Encoding:**
- ✅ `/stream/{n}` endpoint (chunked JSON stream)
- ✅ `/drip` endpoint (timed chunked stream)
- ✅ Large chunked responses

**HTTP/1.1 with Content-Length:**
- ✅ `/bytes/{n}` endpoint (explicit Content-Length)
- ✅ `/json` endpoint (JSON with Content-Length)
- ✅ POST request body with Content-Length

**HTTP/2 Streaming (DATA frames):**
- ✅ Streamed response without Content-Length
- ✅ Response with optional Content-Length header
- ✅ POST with request/response bodies
- ✅ Large streamed response (1MB+)

**Mixed Protocol Comparison:**
- ✅ Same endpoint via HTTP/1.1 and HTTP/2
- ✅ No duplicate entries across protocols

**Edge Cases:**
- ✅ Empty response body (204 No Content)
- ✅ Redirect responses (301/302)

## Test Endpoints

These tests use the following public test services:

- **httpbin.org** - HTTP testing service
  - `/stream/{n}` - Returns n JSON objects with chunked encoding
  - `/drip?duration=N&numbytes=N` - Drips data over time (chunked)
  - `/bytes/{n}` - Returns exactly n random bytes (Content-Length)
  - `/json` - Returns sample JSON (Content-Length)
  - `/post` - Echoes POST data back
  - `/status/{code}` - Returns specific status code
  - `/redirect-to?url={url}` - Redirects to URL

## Database Verification

All tests verify that:

1. **Exchanges are recorded** in the `http_exchanges` table
2. **Request bodies are captured** (for POST/PUT/PATCH)
3. **Response bodies are captured** (for all responses)
4. **Body sizes are accurate** (`response_body_size` matches actual bytes)
5. **Storage type is appropriate** (`inline_text`, `inline_binary`, or `file`)
6. **No duplicate entries** (exactly one entry per request)
7. **Protocol is tracked** (`client_protocol` = "HTTP/1.1" or "HTTP/2")

## Troubleshooting

### Tests are excluded

If you see "All tests have been excluded", make sure to use `--only integration`:

```bash
MIX_ENV=test mix test --only integration
```

### Authentication errors (407)

If tests fail with authentication errors:

1. Check that the proxy is running
2. Verify your IP is whitelisted in the database
3. Or configure test credentials in the test setup

### No exchange found in database

If `exchange` is `nil` in tests:

1. Check that the proxy server is actually running
2. Verify the proxy is listening on port 8888
3. Check proxy logs for errors: `tail -f logs/error.log`
4. Increase the sleep duration after curl commands

### Timeouts

Some tests (especially large file tests) may timeout. You can:

1. Increase the `Process.sleep()` duration in the test
2. Add `@tag timeout: 120000` to slow tests
3. Check network connectivity to httpbin.org

## Performance

These tests make real HTTP requests through the proxy, so they:

- **Are slower** than unit tests (2-30 seconds each)
- **Require network access** to httpbin.org
- **Cannot run in parallel** (marked `async: false`)
- **Clean the database** before each test

Total test suite runtime: ~2-5 minutes depending on network speed.

## Adding New Tests

When adding new integration tests:

1. Mark with `@moduletag :integration`
2. Use `async: false` to prevent database conflicts
3. Clean `HttpExchange` table in setup
4. Add appropriate `Process.sleep()` for async recording
5. Use `fragment()` for flexible URL matching
6. Verify both body capture AND database recording
7. Document what you're testing in the test name

## Example Test Structure

```elixir
test "captures [specific scenario]" do
  # Make request through proxy
  {_output, 0} = System.cmd("curl", [
    "--proxy", "http://localhost:8888",
    "--http2",  # or --http1.1
    "-k",
    "https://httpbin.org/endpoint",
    "-s"
  ])

  # Wait for async database recording
  Process.sleep(500)

  # Query database
  exchange = from(e in HttpExchange,
    where: fragment("url LIKE ?", "%httpbin.org/endpoint%"),
    order_by: [desc: e.requested_at],
    limit: 1
  ) |> Repo.one()

  # Verify exchange was recorded
  assert exchange != nil
  assert exchange.status_code == 200

  # Verify body capture
  assert exchange.response_body_size > 0
  assert exchange.response_storage_type in ["inline_text", "inline_binary"]
end
```

## CI/CD Integration

These tests are **not suitable** for standard CI/CD without:

1. Running proxy server in background
2. Configuring test authentication
3. Ensuring httpbin.org is accessible
4. Handling longer test times

Consider creating a separate CI job for integration tests.
