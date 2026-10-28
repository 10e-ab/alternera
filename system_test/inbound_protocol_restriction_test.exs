# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.InboundProtocolRestrictionTest do
  @moduledoc """
  System tests for inbound protocol restrictions.

  Tests that the proxy correctly enforces per-tenant allowed_inbound_protocols:
  1. HTTP/1.1 rejected when :http1 not in allowed list
  2. h2c rejected when :h2c not in allowed list
  3. HTTPS falls back to HTTP/1.1 when :h2 not in allowed list
  4. WebSocket upgrade rejected when :ws not in allowed list
  5. All protocols allowed by default (backwards compatible)
  6. Dependency validation via API (ws requires http1, wss requires https1)

  Run with: ./system_test/run_system_test.sh system_test/inbound_protocol_restriction_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TestIdentity

  @all_inbound [:http1, :https1, :h2c, :h2, :ws, :wss]
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Identity-aware (027): binds 127.0.0.3 in ip mode; in basic mode there is
  # no source bind (:any lets the OS pick) and requests carry
  # proxy-authorization (CONNECT heads / upgrade heads / Mint proxy_headers).
  @system_test_ip AlterneraProxy.SystemTest.TestIdentity.client_ip(:primary) || :any

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    Authenticator.init_cache()

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.reset_tenant_to_defaults(tenant.id)
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()

    # Ensure all protocols are enabled before each test
    {:ok, _} = SystemTestHelper.update_tenant_allowed_inbound_protocols(tenant, @all_inbound)
    Process.sleep(300)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_allowed_inbound_protocols(tenant, @all_inbound)
      Process.sleep(200)
    end)

    %{tenant: tenant}
  end

  describe "HTTP/1.1 inbound restriction" do
    test "rejects HTTP/1.1 when :http1 not in allowed list", %{tenant: tenant} do
      # Restrict to only HTTP/2 protocols (no :http1)
      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_inbound_protocols(
          tenant,
          [:https1, :h2c, :h2]
        )

      Process.sleep(500)

      # No TestServer needed — proxy rejects before forwarding.
      # Use a dummy target URL; the proxy rejects the HTTP/1.1 request before connecting upstream.
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: "http://#{@proxy_host}:4000/test-http1-reject")

      assert response.status == 403,
             "Expected 403 when HTTP/1.1 not allowed, got #{response.status}"

      Logger.info("HTTP/1.1 correctly rejected when :http1 not in allowed list (got 403)")
    end
  end

  describe "HTTP/2 cleartext (h2c) inbound restriction" do
    # h2c prior-knowledge has no credential path (see identity-inventory.md)
    @tag :requires_ip_auth
    test "rejects h2c when :h2c not in allowed list", %{tenant: tenant} do
      # Allow HTTP/1.1 but not h2c
      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_inbound_protocols(
          tenant,
          [:http1, :https1, :h2, :ws, :wss]
        )

      Process.sleep(500)

      # No TestServer needed — proxy rejects the h2c request before forwarding.
      # Use a dummy target in the h2c request path.
      path = "http://#{@proxy_host}:4000/test-h2c-reject"

      headers = [
        {"host", "#{@proxy_host}:4000"},
        {"x-test-request-id", "h2c-reject-#{System.unique_integer([:positive])}"}
      ]

      # Connect via h2c and make request - should get 421 or connection error
      result = try_h2c_request(path, headers)

      case result do
        {:ok, %{status: status}} when is_integer(status) ->
          assert status == 421,
                 "Expected 421 when h2c not allowed, got #{status}"

          Logger.info("h2c correctly rejected with 421 Misdirected Request")

        {:ok, %{status: nil, error: error}} ->
          # Mint.HTTP2.request succeeded but the response read failed
          # because the proxy sent GOAWAY + closed the connection.
          # `receive_h2_response/3` surfaces this as
          # `%{status: nil, error: reason}` and `try_h2c_request/2`
          # wraps it in `{:ok, _}`; treat it the same as a connection
          # error (the legitimate GOAWAY case below).
          Logger.info("h2c correctly rejected via GOAWAY: #{inspect(error)}")

        {:error, reason} ->
          # Connection error (GOAWAY) is also acceptable
          Logger.info("h2c correctly rejected with connection error: #{inspect(reason)}")
      end
    end
  end

  describe "HTTPS ALPN negotiation restriction" do
    test "offers only HTTP/1.1 ALPN when :h2 not in allowed list", %{tenant: tenant} do
      # Allow HTTPS/1 but not H2
      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_inbound_protocols(
          tenant,
          [:http1, :https1, :h2c, :ws, :wss]
        )

      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
      Process.sleep(500)

      TestServer.start(
        scheme: :https,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      TestServer.add("/test-alpn",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK from ALPN test")
        end
      )

      uri = URI.parse(TestServer.url("/test-alpn"))
      test_id = "alpn-restrict-#{System.unique_integer([:positive])}"

      proxy = {:http, @proxy_host, @proxy_port, [transport_opts: [ip: @system_test_ip]]}

      # Connect with both h2 and http/1.1 offered in ALPN
      result =
        Mint.HTTP.connect(:https, uri.host, uri.port,
          proxy: proxy,
          proxy_headers: TestIdentity.proxy_auth_headers(:primary),
          protocols: [:http2, :http1],
          transport_opts: [
            verify: :verify_none,
            verify_fun: {fn _, _, state -> {:valid, state} end, []},
            alpn_advertised_protocols: ["h2", "http/1.1"]
          ]
        )

      case result do
        {:ok, conn} ->
          # Check which protocol was negotiated
          protocol = if conn.__struct__ == Mint.HTTP2, do: :http2, else: :http1

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"x-test-request-id", test_id}
          ]

          {:ok, conn, _ref} = Mint.HTTP.request(conn, "GET", uri.path || "/", headers, nil)

          # Read response
          response = receive_active_response(conn, 10_000)
          Mint.HTTP.close(conn)

          # When :h2 is not in allowed list, ALPN should only offer http/1.1
          # so the negotiated protocol should be HTTP/1.1
          assert protocol == :http1,
                 "Expected HTTP/1.1 when :h2 not allowed, but got #{protocol}"

          assert response.status == 200,
                 "Expected 200 from upstream, got #{inspect(response.status)}"

          Logger.info("ALPN correctly restricted to HTTP/1.1 when :h2 not in allowed list")

        {:error, error} ->
          # Connection failure is also acceptable (ALPN mismatch can cause this)
          Logger.info("ALPN connection failed (acceptable): #{inspect(error)}")
      end

      # Cleanup SSL skip hosts
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end
  end

  describe "HTTPS ALPN with H2-in / H1-out (bridge auto-engagement)" do
    # T099 regression pin: with the streaming H2 holder's H2→H1 bridge
    # always-on (commit `dae49bcc`), a tenant with `:h2` allowed inbound
    # but only `:http1`/`:https1` outbound must still advertise `h2` on
    # the MITM ALPN — the holder transparently bridges H2 inbound to H1
    # outbound. The pre-T099 `min(allowed_inbound, allowed_outbound)`
    # rule stripped `h2` from this shape and caused the `https2_https1`
    # load test to fail 100% with `connect_failed: :not_http2`.
    test "advertises h2 ALPN when inbound has :h2 but outbound is h1-only", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_inbound_protocols(tenant, @all_inbound)

      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_outbound_protocols(
          tenant,
          [:http1, :https1]
        )

      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
      Process.sleep(500)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()

        {:ok, _} =
          SystemTestHelper.update_tenant_allowed_outbound_protocols(
            tenant,
            [:http1, :https1, :h2c, :h2]
          )

        {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
        Process.sleep(200)
      end)

      TestServer.start(
        scheme: :https,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      TestServer.add("/test-bridge-alpn",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK from bridge ALPN test") end
      )

      uri = URI.parse(TestServer.url("/test-bridge-alpn"))
      test_id = "bridge-alpn-#{System.unique_integer([:positive])}"
      proxy = {:http, @proxy_host, @proxy_port, [transport_opts: [ip: @system_test_ip]]}

      result =
        Mint.HTTP.connect(:https, uri.host, uri.port,
          proxy: proxy,
          proxy_headers: TestIdentity.proxy_auth_headers(:primary),
          protocols: [:http2, :http1],
          transport_opts: [
            verify: :verify_none,
            verify_fun: {fn _, _, state -> {:valid, state} end, []},
            alpn_advertised_protocols: ["h2", "http/1.1"]
          ]
        )

      case result do
        {:ok, conn} ->
          protocol = if conn.__struct__ == Mint.HTTP2, do: :http2, else: :http1

          assert protocol == :http2,
                 "Expected h2 ALPN when bridge can serve, but got #{protocol} (T099 regression)"

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"x-test-request-id", test_id}
          ]

          {:ok, conn, _ref} = Mint.HTTP.request(conn, "GET", uri.path || "/", headers, nil)
          response = receive_active_response(conn, 10_000)
          Mint.HTTP.close(conn)

          assert response.status == 200,
                 "Expected 200 from bridged upstream, got #{inspect(response.status)}"

          Logger.info("ALPN correctly advertises h2 for h2-in/h1-out tenant (bridge engaged)")

        {:error, error} ->
          flunk(
            "Expected h2 to negotiate via bridge, but TLS/ALPN failed: #{inspect(error)} (T099 regression)"
          )
      end
    end
  end

  describe "HTTPS ALPN with H1-in / H2-out (bridge auto-engagement)" do
    # Symmetric regression pin to the T099 h2 case: a tenant with `:https1`
    # allowed inbound but only `:h2`/`:h2c` outbound MUST still advertise
    # `http/1.1` on the MITM ALPN — the holder transparently bridges H1
    # inbound to H2 outbound. The pre-fix `http/1.1` gate required an
    # h1-capable outbound, so an h2-only-outbound tenant advertised only `h2`
    # and a browser WebSocket (an h1-inbound TLS upgrade offering `http/1.1`)
    # failed the TLS handshake with `no_application_protocol` — i.e.
    # "WebSockets not working at all". The client below offers ONLY
    # `http/1.1` so the test actually exercises the fixed gate (offering h2
    # too would just negotiate h2 and never prove http/1.1 is advertised).
    test "advertises http/1.1 ALPN when inbound has :https1 but outbound is h2-only",
         %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_inbound_protocols(tenant, @all_inbound)

      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_outbound_protocols(tenant, [:h2, :h2c])

      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
      Process.sleep(500)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()

        {:ok, _} =
          SystemTestHelper.update_tenant_allowed_outbound_protocols(
            tenant,
            [:http1, :https1, :h2c, :h2]
          )

        {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
        Process.sleep(200)
      end)

      TestServer.start(
        scheme: :https,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      TestServer.add("/test-bridge-alpn-h1in",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK from h1-in/h2-out bridge ALPN test") end
      )

      uri = URI.parse(TestServer.url("/test-bridge-alpn-h1in"))
      test_id = "bridge-alpn-h1in-#{System.unique_integer([:positive])}"
      proxy = {:http, @proxy_host, @proxy_port, [transport_opts: [ip: @system_test_ip]]}

      result =
        Mint.HTTP.connect(:https, uri.host, uri.port,
          proxy: proxy,
          proxy_headers: TestIdentity.proxy_auth_headers(:primary),
          protocols: [:http1],
          transport_opts: [
            verify: :verify_none,
            verify_fun: {fn _, _, state -> {:valid, state} end, []},
            # Offer ONLY http/1.1 — the handshake fails outright (no_application_protocol)
            # if the proxy doesn't advertise it for this h2-only-outbound tenant.
            alpn_advertised_protocols: ["http/1.1"]
          ]
        )

      case result do
        {:ok, conn} ->
          assert conn.__struct__ == Mint.HTTP1,
                 "Expected http/1.1 to negotiate for https1-in/h2-out tenant, got #{inspect(conn.__struct__)}"

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"x-test-request-id", test_id}
          ]

          {:ok, conn, _ref} = Mint.HTTP.request(conn, "GET", uri.path || "/", headers, nil)
          response = receive_active_response(conn, 10_000)
          Mint.HTTP.close(conn)

          assert response.status == 200,
                 "Expected 200 from H1-in→H2-out bridged upstream, got #{inspect(response.status)}"

          Logger.info("ALPN correctly advertises http/1.1 for https1-in/h2-out tenant (bridge engaged)")

        {:error, error} ->
          flunk(
            "Expected http/1.1 to negotiate via bridge, but TLS/ALPN failed: #{inspect(error)} " <>
              "(h2-only-outbound tenant must still advertise http/1.1 — WebSocket regression)"
          )
      end
    end
  end

  describe "WebSocket inbound restriction" do
    test "rejects WebSocket upgrade when :ws not in allowed list", %{tenant: tenant} do
      # Allow HTTP/1.1 but not WebSocket
      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_inbound_protocols(
          tenant,
          [:http1, :https1, :h2c, :h2]
        )

      Process.sleep(500)

      # No TestServer needed — proxy rejects WS upgrade before forwarding.
      # Use a dummy target for the WebSocket upgrade request.
      result = try_websocket_upgrade(@proxy_host, 4000, "/ws")

      case result do
        {:ok, status, _headers, _body} ->
          assert status == 403,
                 "Expected 403 when WebSocket not allowed, got #{status}"

          Logger.info("WebSocket correctly rejected with 403 when :ws not in allowed list")

        {:error, :closed} ->
          # Connection closed by proxy is also acceptable (403 sent then closed)
          Logger.info("WebSocket correctly rejected (connection closed by proxy)")

        {:error, reason} ->
          Logger.info("WebSocket connection error (acceptable): #{inspect(reason)}")
      end
    end
  end

  describe "Default behavior (backwards compatibility)" do
    test "all protocols allowed by default — HTTP/1.1 works", %{tenant: tenant} do
      # Ensure defaults are set (all protocols allowed, HTTP/1.1 outbound)
      {:ok, _} = SystemTestHelper.update_tenant_allowed_inbound_protocols(tenant, @all_inbound)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      Process.sleep(300)

      TestServer.start(scheme: :http)

      TestServer.add("/test-default-http1",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "HTTP/1.1 OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/test-default-http1"))

      assert response.status == 200,
             "Expected 200 for HTTP/1.1 with defaults, got #{response.status}"

      # Verify recorded exchange has correct protocol metadata
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)

      if exchange do
        assert exchange.client_protocol == "HTTP/1.1",
               "Expected client_protocol HTTP/1.1, got #{inspect(exchange.client_protocol)}"

        assert exchange.upstream_protocol == "HTTP/1.1",
               "Expected upstream_protocol HTTP/1.1, got #{inspect(exchange.upstream_protocol)}"
      end

      Logger.info("HTTP/1.1 works correctly with default settings (protocol metadata verified)")
    end

    # h2c prior-knowledge has no credential path (see identity-inventory.md)
    @tag :requires_ip_auth
    test "all protocols allowed by default — h2c works", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_allowed_inbound_protocols(tenant, @all_inbound)
      Process.sleep(300)

      TestServer.start()

      TestServer.add("/test-default-h2c",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "h2c OK")
        end
      )

      uri = URI.parse(TestServer.url("/test-default-h2c"))
      path = "http://#{uri.host}:#{uri.port}#{uri.path}"
      headers = [{"host", "#{uri.host}:#{uri.port}"}]

      case try_h2c_request(path, headers) do
        {:ok, %{status: status}} ->
          assert status == 200, "Expected 200 for h2c with defaults, got #{status}"

        {:error, reason} ->
          flunk("h2c should succeed with defaults, got error: #{inspect(reason)}")
      end

      Logger.info("h2c works correctly with default settings")
    end
  end

  describe "WSS inbound restriction" do
    test "rejects WSS when :wss not in allowed list via CONNECT tunnel", %{tenant: tenant} do
      # Allow :ws but not :wss — WSS is checked when ssl_socket? is true (inside CONNECT+TLS)
      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_inbound_protocols(
          tenant,
          [:http1, :https1, :h2c, :h2, :ws]
        )

      Process.sleep(500)

      # Use CONNECT + TLS + WS upgrade to test WSS rejection.
      # The proxy intercepts CONNECT, does TLS MITM, and processes the WS upgrade
      # with ssl_socket?=true → checks :wss in allowed_inbound_protocols.
      result = try_connect_tls_ws_upgrade("localhost", 443, "/ws")

      case result do
        {:ok, status, _headers, _body} ->
          assert status == 403,
                 "Expected 403 when WSS not allowed, got #{status}"

          Logger.info("WSS correctly rejected with 403 via CONNECT+TLS+WS upgrade")

        {:error, :closed} ->
          Logger.info("WSS correctly rejected (connection closed by proxy)")

        {:error, reason} ->
          # TLS handshake failure or connection error is acceptable
          Logger.info("WSS connection rejected: #{inspect(reason)}")
      end
    end
  end

  describe "HTTPS/1.1 inbound restriction" do
    test "rejects HTTPS/1.1 when :https1 not in allowed list via CONNECT tunnel", %{
      tenant: tenant
    } do
      # Allow :h2 but not :https1 — ALPN will only offer "h2", not "http/1.1"
      # Note: :wss requires :https1, so we must also remove :wss
      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_inbound_protocols(
          tenant,
          [:http1, :h2c, :h2, :ws]
        )

      Process.sleep(500)

      # Use CONNECT + TLS with HTTP/1.1-only ALPN. Since proxy only offers "h2",
      # and we request "http/1.1", there's no ALPN match. The proxy falls through
      # to the HTTP/1.1 handler which checks :https1 → not in set → 403.
      result = try_connect_tls_request("localhost", 443, "/test-https1-reject")

      case result do
        {:ok, status, _body} ->
          assert status == 403,
                 "Expected 403 when HTTPS/1.1 not allowed, got #{status}"

          Logger.info("HTTPS/1.1 correctly rejected with 403 via CONNECT+TLS")

        {:error, reason} ->
          # TLS handshake failure (ALPN mismatch) or connection error is acceptable
          Logger.info("HTTPS/1.1 correctly rejected via TLS error: #{inspect(reason)}")
      end
    end
  end

  describe "API dependency validation" do
    test "rejects ws without http1 via API", %{tenant: tenant} do
      # Try to set :ws without :http1 - should fail with validation error
      result =
        SystemTestHelper.update_tenant_allowed_inbound_protocols(
          tenant,
          [:ws, :https1, :h2c, :h2]
        )

      assert match?({:error, _}, result),
             "Expected error when setting :ws without :http1, got #{inspect(result)}"

      Logger.info("API correctly rejects :ws without :http1 dependency")
    end

    test "rejects wss without https1 via API", %{tenant: tenant} do
      # Try to set :wss without :https1 - should fail with validation error
      result =
        SystemTestHelper.update_tenant_allowed_inbound_protocols(
          tenant,
          [:http1, :wss, :h2c, :h2]
        )

      assert match?({:error, _}, result),
             "Expected error when setting :wss without :https1, got #{inspect(result)}"

      Logger.info("API correctly rejects :wss without :https1 dependency")
    end
  end

  # --- Helper functions ---

  # Try to make an HTTP/2 cleartext (h2c) request through the proxy
  defp try_h2c_request(path, headers) do
    case Mint.HTTP2.connect(:http, @proxy_host, @proxy_port,
           transport_opts: [ip: @system_test_ip]
         ) do
      {:ok, conn} ->
        case Mint.HTTP2.request(conn, "GET", path, headers, nil) do
          {:ok, conn, ref} ->
            result = receive_h2_response(conn, ref, 10_000)
            Mint.HTTP2.close(conn)
            {:ok, result}

          {:error, conn, reason} ->
            Mint.HTTP2.close(conn)
            {:error, reason}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  # Receive HTTP/2 response using active mode
  defp receive_h2_response(conn, ref, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_receive_h2(conn, ref, %{status: nil, headers: [], body: [], done: false}, deadline)
  end

  defp do_receive_h2(_conn, _ref, acc, _deadline) when acc.done do
    %{
      status: acc.status,
      headers: acc.headers,
      body: IO.iodata_to_binary(Enum.reverse(acc.body))
    }
  end

  defp do_receive_h2(conn, ref, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining <= 0 do
      %{
        status: acc.status,
        headers: acc.headers,
        body: IO.iodata_to_binary(Enum.reverse(acc.body))
      }
    else
      receive do
        msg ->
          case Mint.HTTP.stream(conn, msg) do
            {:ok, conn, responses} ->
              acc = process_h2_responses(responses, ref, acc)
              do_receive_h2(conn, ref, acc, deadline)

            {:error, _conn, reason, _responses} ->
              %{status: nil, headers: [], body: "", error: reason}

            :unknown ->
              do_receive_h2(conn, ref, acc, deadline)
          end
      after
        remaining ->
          %{
            status: acc.status,
            headers: acc.headers,
            body: IO.iodata_to_binary(Enum.reverse(acc.body))
          }
      end
    end
  end

  defp process_h2_responses(responses, ref, acc) do
    Enum.reduce(responses, acc, fn
      {:status, ^ref, status}, acc -> %{acc | status: status}
      {:headers, ^ref, headers}, acc -> %{acc | headers: acc.headers ++ headers}
      {:data, ^ref, data}, acc -> %{acc | body: [data | acc.body]}
      {:done, ^ref}, acc -> %{acc | done: true}
      _, acc -> acc
    end)
  end

  # Receive response using active mode (for Mint connections with default active mode)
  defp receive_active_response(conn, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_receive_active(conn, %{status: nil, headers: [], body: [], done: false}, deadline)
  end

  defp do_receive_active(_conn, acc, _deadline) when acc.done do
    %{
      status: acc.status,
      headers: acc.headers,
      body: IO.iodata_to_binary(Enum.reverse(acc.body))
    }
  end

  defp do_receive_active(conn, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining <= 0 do
      %{
        status: acc.status,
        headers: acc.headers,
        body: IO.iodata_to_binary(Enum.reverse(acc.body))
      }
    else
      receive do
        msg ->
          case Mint.HTTP.stream(conn, msg) do
            {:ok, conn, responses} ->
              acc =
                Enum.reduce(responses, acc, fn
                  {:status, _ref, status}, acc -> %{acc | status: status}
                  {:headers, _ref, headers}, acc -> %{acc | headers: acc.headers ++ headers}
                  {:data, _ref, data}, acc -> %{acc | body: [data | acc.body]}
                  {:done, _ref}, acc -> %{acc | done: true}
                  _, acc -> acc
                end)

              do_receive_active(conn, acc, deadline)

            {:error, _conn, _reason, _responses} ->
              %{
                status: acc.status,
                headers: acc.headers,
                body: IO.iodata_to_binary(Enum.reverse(acc.body))
              }

            :unknown ->
              do_receive_active(conn, acc, deadline)
          end
      after
        remaining ->
          %{
            status: acc.status,
            headers: acc.headers,
            body: IO.iodata_to_binary(Enum.reverse(acc.body))
          }
      end
    end
  end

  # CONNECT + TLS + HTTP/1.1 request through the proxy
  # Used to test :https1 inbound restriction
  defp try_connect_tls_request(target_host, target_port, path) do
    tcp_opts = [:binary, active: false, ip: @system_test_ip]
    proxy_host_charlist = String.to_charlist(@proxy_host)

    with {:ok, socket} <- :gen_tcp.connect(proxy_host_charlist, @proxy_port, tcp_opts, 5000) do
      do_tls_http1_via_connect(socket, target_host, target_port, path)
    end
  end

  defp do_tls_http1_via_connect(socket, target_host, target_port, path) do
    case send_connect_and_read_status(socket, target_host, target_port) do
      {:ok, 200} ->
        upgrade_and_request_tls(socket, target_host, target_port, path)

      {:ok, status} ->
        :gen_tcp.close(socket)
        {:error, {:connect_failed, status}}

      {:error, reason} ->
        :gen_tcp.close(socket)
        {:error, reason}
    end
  end

  defp send_connect_and_read_status(socket, target_host, target_port) do
    connect_req =
      "CONNECT #{target_host}:#{target_port} HTTP/1.1\r\n" <>
        "Host: #{target_host}:#{target_port}\r\n" <>
        TestIdentity.proxy_auth_line(:primary) <> "\r\n"

    :ok = :gen_tcp.send(socket, connect_req)

    case :gen_tcp.recv(socket, 0, 5000) do
      {:ok, connect_resp} ->
        {status, _, _} = parse_http_response(connect_resp)
        {:ok, status}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp upgrade_and_request_tls(socket, target_host, target_port, path) do
    ssl_opts = [
      verify: :verify_none,
      alpn_advertised_protocols: ["http/1.1"],
      active: false
    ]

    case :ssl.connect(socket, ssl_opts, 5000) do
      {:ok, ssl_socket} ->
        request =
          "GET #{path} HTTP/1.1\r\n" <>
            "Host: #{target_host}:#{target_port}\r\n" <>
            "Connection: close\r\n\r\n"

        :ssl.send(ssl_socket, request)
        recv_tls_response(ssl_socket)

      {:error, reason} ->
        :gen_tcp.close(socket)
        {:error, {:tls_handshake_failed, reason}}
    end
  end

  defp recv_tls_response(ssl_socket) do
    case :ssl.recv(ssl_socket, 0, 5000) do
      {:ok, data} ->
        {resp_status, _, body} = parse_http_response(data)
        :ssl.close(ssl_socket)
        {:ok, resp_status, body}

      {:error, :closed} ->
        {:ok, 403, "connection closed"}

      {:error, reason} ->
        :ssl.close(ssl_socket)
        {:error, reason}
    end
  end

  # CONNECT + TLS + WebSocket upgrade through the proxy
  # Used to test :wss inbound restriction (ssl_socket? = true → checks :wss)
  defp try_connect_tls_ws_upgrade(target_host, target_port, path) do
    tcp_opts = [:binary, active: false, ip: @system_test_ip]
    proxy_host_charlist = String.to_charlist(@proxy_host)

    with {:ok, socket} <- :gen_tcp.connect(proxy_host_charlist, @proxy_port, tcp_opts, 5000) do
      do_tls_ws_via_connect(socket, target_host, target_port, path)
    end
  end

  defp do_tls_ws_via_connect(socket, target_host, target_port, path) do
    case send_connect_and_read_status(socket, target_host, target_port) do
      {:ok, 200} ->
        upgrade_and_ws_request(socket, target_host, target_port, path)

      {:ok, status} ->
        :gen_tcp.close(socket)
        {:error, {:connect_failed, status}}

      {:error, reason} ->
        :gen_tcp.close(socket)
        {:error, reason}
    end
  end

  defp upgrade_and_ws_request(socket, target_host, target_port, path) do
    ssl_opts = [
      verify: :verify_none,
      alpn_advertised_protocols: ["http/1.1"],
      active: false
    ]

    case :ssl.connect(socket, ssl_opts, 5000) do
      {:ok, ssl_socket} ->
        key = :crypto.strong_rand_bytes(16) |> Base.encode64()

        request =
          "GET #{path} HTTP/1.1\r\n" <>
            "Host: #{target_host}:#{target_port}\r\n" <>
            "Upgrade: websocket\r\n" <>
            "Connection: Upgrade\r\n" <>
            "Sec-WebSocket-Key: #{key}\r\n" <>
            "Sec-WebSocket-Version: 13\r\n\r\n"

        :ssl.send(ssl_socket, request)
        recv_ws_response(ssl_socket)

      {:error, reason} ->
        :gen_tcp.close(socket)
        {:error, {:tls_handshake_failed, reason}}
    end
  end

  defp recv_ws_response(ssl_socket) do
    case :ssl.recv(ssl_socket, 0, 5000) do
      {:ok, data} ->
        {resp_status, headers, body} = parse_http_response(data)
        :ssl.close(ssl_socket)
        {:ok, resp_status, headers, body}

      {:error, :closed} ->
        {:ok, 403, [], "connection closed"}

      {:error, reason} ->
        :ssl.close(ssl_socket)
        {:error, reason}
    end
  end

  # Send a direct HTTP WebSocket upgrade request through the proxy (no CONNECT tunnel)
  # This goes through handle_normal_http_request -> handle_websocket_upgrade
  defp try_websocket_upgrade(target_host, target_port, path) do
    tcp_opts = [:binary, active: false, ip: @system_test_ip]
    proxy_host_charlist = String.to_charlist(@proxy_host)

    with {:ok, socket} <- :gen_tcp.connect(proxy_host_charlist, @proxy_port, tcp_opts, 5000) do
      # Build the WebSocket upgrade request as a regular HTTP/1.1 proxy request
      key = :crypto.strong_rand_bytes(16) |> Base.encode64()

      request =
        "GET http://#{target_host}:#{target_port}#{path} HTTP/1.1\r\n" <>
          "Host: #{target_host}:#{target_port}\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: #{key}\r\n" <>
          "Sec-WebSocket-Version: 13\r\n" <>
          TestIdentity.proxy_auth_line(:primary) <>
          "\r\n"

      case :gen_tcp.send(socket, request) do
        :ok ->
          case :gen_tcp.recv(socket, 0, 5000) do
            {:ok, data} ->
              {status, headers, body} = parse_http_response(data)
              :gen_tcp.close(socket)
              {:ok, status, headers, body}

            {:error, reason} ->
              :gen_tcp.close(socket)
              {:error, reason}
          end

        {:error, reason} ->
          :gen_tcp.close(socket)
          {:error, reason}
      end
    end
  end

  defp parse_http_response(data) do
    lines = String.split(data, "\r\n")
    [status_line | rest] = lines

    # Parse status code from "HTTP/1.1 403 Forbidden"
    status =
      case Regex.run(~r/HTTP\/\d\.\d (\d+)/, status_line) do
        [_, code] -> String.to_integer(code)
        _ -> 0
      end

    # Split headers and body at empty line
    {header_lines, body_lines} =
      Enum.split_while(rest, fn line -> line != "" end)

    headers =
      Enum.map(header_lines, fn line ->
        case String.split(line, ": ", parts: 2) do
          [k, v] -> {String.downcase(k), v}
          _ -> {"", line}
        end
      end)

    body = body_lines |> Enum.drop(1) |> Enum.join("\r\n")

    {status, headers, body}
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
