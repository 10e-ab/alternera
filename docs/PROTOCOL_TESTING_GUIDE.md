# Protocol Testing Guide

How to write system tests that cover multiple HTTP protocols correctly.

## The Two Protocol Dimensions

Every proxy request has two independent protocol axes:

| Axis | Description | Field in exchange |
|------|-------------|-------------------|
| **Inbound** | Client → Proxy | `exchange.client_protocol` |
| **Outbound** | Proxy → Upstream | `exchange.upstream_protocol` |

Tests should be explicit about which axis they care about.

---

## Protocols Supported

### Inbound (client → proxy)
| Atom | Description | `client_protocol` in DB |
|------|-------------|------------------------|
| `:http1` | HTTP/1.1 cleartext | `"HTTP/1.1"` |
| `:h2c` | HTTP/2 cleartext (prior knowledge) | `"HTTP/2"` |

> TLS inbound through CONNECT is covered by `https_protocol_configs/0`: inside
> an intercepted tunnel the proxy negotiates ALPN, and an h2 client records
> `client_protocol` `"HTTP/2"` (the `:http2_https` entry). Direct TLS to the
> proxy port (secure ingress) is not part of this matrix.

### Outbound (proxy → upstream)
Configure via `SystemTestHelper.update_tenant_outbound_protocol/2`:
- `:http1` — force HTTP/1.1 to upstream
- `:http2` — allow HTTP/2 / h2c to upstream

For HTTPS upstreams, start `TestServer` with `scheme: :https` and configure
`update_tenant_ssl_skip_hosts/2` to skip certificate verification for `localhost`.

---

## How to Parameterise Over Protocols

Use ExUnit's `parameterize:` option — not separate describe blocks, not duplicated tests.

```elixir
use ExUnit.Case,
  async: false,
  parameterize: [
    %{
      protocol: :http1,
      protocol_name: "HTTP/1.1",
      inbound_protocol: :http1,
      expected_client_protocol: "HTTP/1.1"
    },
    %{
      protocol: :h2c,
      protocol_name: "HTTP/2 (h2c)",
      inbound_protocol: :http2,
      expected_client_protocol: "HTTP/2"
    }
  ]
```

Pre-built configurations are available in `ProtocolRequestHelper`:

| Helper | Protocols |
|--------|-----------|
| `protocol_configs/0` | `:http1`, `:http2` (HTTPS CONNECT) |
| `http_protocol_configs/0` | `:http1`, `:h2c` (`:h2c` is dropped in basic identity mode — prior knowledge has no credential path) |
| `https_protocol_configs/0` | HTTPS/1.1 and HTTPS/2 via CONNECT |
| `cleartext_protocol_matrix/0` | http1→http1, http2→http1 |
| `full_protocol_matrix/0` | All 5 combinations including HTTPS |

---

## Making Protocol-Aware Requests

Always use `ProtocolRequestHelper.make_request/1`, not `SystemTestHelper.make_proxy_request/1`.

`make_request` returns `{:ok, response, req_id}` where `req_id` is the
`x-test-request-id` value that can be looked up in the database.

```elixir
{:ok, response, req_id} = ProtocolRequestHelper.make_request(
  protocol: ctx.protocol,   # :http1 or :h2c
  url: url,
  headers: [...],
  method: :get
)
```

> `response.protocol` is a convenience atom (`:http1` / `:http2`) reflecting what
> Mint negotiated, useful for quick checks. For authoritative assertions, always
> use the exchange record from the database.

---

## Asserting on the Protocol Used

The authoritative source is the exchange recorded in the database:

```elixir
# Make the request and capture req_id
{:ok, response, req_id} = ProtocolRequestHelper.make_request(...)

# Wait for the exchange to be recorded
exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, req_id)
assert exchange != nil

# Assert inbound protocol (client → proxy)
assert exchange.client_protocol == ctx.expected_client_protocol
# e.g. "HTTP/1.1" or "HTTP/2"

# Assert outbound protocol (proxy → upstream)
assert exchange.upstream_protocol == "HTTP/1.1"
# TestServer uses HTTP/1.1 unless started with h2c support
```

For HTTPS tests there is currently no DB field that records whether the proxy
used TLS to reach the upstream. A successful response from an `https://`
TestServer is itself sufficient proof.

---

## Setup Pattern for Protocol Tests

```elixir
# setup_all (once per parameterized variant)
setup_all context do
  tenant = SystemTestHelper.get_system_test_tenant()
  {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, context.inbound_protocol)
  {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

  on_exit(fn ->
    t = SystemTestHelper.get_system_test_tenant()
    SystemTestHelper.update_tenant_inbound_protocol(t, :http1)
    SystemTestHelper.update_tenant_outbound_protocol(t, :http2)
  end)

  :ok
end

# setup (per test)
setup do
  TestServer.start(scheme: :http)
  tenant = SystemTestHelper.get_system_test_tenant()
  %{tenant: tenant}
end
```

For HTTPS upstreams, add to setup:

```elixir
setup do
  {:ok, https_instance} = TestServer.start(scheme: :https)
  tenant = SystemTestHelper.get_system_test_tenant()
  {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

  on_exit(fn ->
    t = SystemTestHelper.get_system_test_tenant()
    SystemTestHelper.update_tenant_ssl_skip_hosts(t, [])
  end)

  %{tenant: tenant, https_instance: https_instance}
end
```

---

## Required File Loads

Test files that use `ProtocolRequestHelper` must explicitly require it:

```elixir
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/protocol_request_helper.ex")  # ← required for make_request
AlterneraProxy.SystemTest.Bootstrap.start()
```

Forgetting the `require_file` causes a runtime `UndefinedFunctionError` that
is easy to miss locally if the module was already loaded by a previous test.

---

## Key Variables: Don't Mix `proxy_test_id` and `req_id`

When a test sends a `ALTERNERA-PROXY-TEST-ID` header (for spy/mock matching)
**and** needs to look up the exchange, keep the two IDs separate:

```elixir
# ID embedded in the ALTERNERA-PROXY-TEST-ID header (for matching/labels)
proxy_test_id = "my-test-#{System.unique_integer([:positive])}"

# ID auto-generated by make_request for x-test-request-id (for DB lookup)
{:ok, response, req_id} = ProtocolRequestHelper.make_request(
  protocol: :h2c,
  url: url,
  headers: [{"alternera-proxy-test-id", proxy_test_id}]
)

exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, req_id)
```

---

## Reference: Existing Multi-Protocol Test Files

| File | Protocols covered | Pattern |
|------|-------------------|---------|
| `protocol_features_test.exs` | http1, h2c | `parameterize:` |
| `protocol_common_features_test.exs` | http1, h2c | `parameterize:` |
| `protocol_matrix_test.exs` | full matrix (5 combos) | `parameterize: full_protocol_matrix()` |
| `http2_to_http2_passthrough_test.exs` | h2c → h2c | `setup_all` |
| `proxy_header_passthrough_test.exs` | http1, HTTPS, h2c | separate describe blocks |
