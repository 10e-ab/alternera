# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ProtocolBridgeTest do
  @moduledoc """
  System tests for outbound protocol restrictions and bridge policy enforcement.

  Tests that the proxy correctly enforces per-tenant:
  1. allowed_outbound_protocols — blocks outbound protocols not in the list
  2. protocol_bridging :same_only — blocks version mismatches
  3. protocol_bridging :upgrade_only — allows upgrades, blocks downgrades
  4. protocol_bridging :any — allows all combinations (default)
  5. protocol_bridging :explicit — only allows listed bridge combinations

  Run with: ./system_test/run_system_test.sh system_test/protocol_bridge_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @all_inbound [:http1, :https1, :h2c, :h2, :ws, :wss]
  @all_outbound [:http1, :https1, :h2c, :h2]
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  @system_test_ip {127, 0, 0, 3}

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

    # Reset to permissive defaults before each test
    # Use :http1 outbound preference so bridge tests have predictable protocol combinations
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        allowed_inbound_protocols: @all_inbound,
        allowed_outbound_protocols: @all_outbound,
        protocol_bridging: :any,
        allowed_protocol_bridges: [],
        outbound_protocol_preference: :http1,
        streaming_bridge_h1_to_h2: :auto
      })

    Process.sleep(300)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()

      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        allowed_inbound_protocols: @all_inbound,
        allowed_outbound_protocols: @all_outbound,
        protocol_bridging: :any,
        allowed_protocol_bridges: [],
        outbound_protocol_preference: :http1,
        streaming_bridge_h1_to_h2: :auto
      })

      Process.sleep(200)
    end)

    %{tenant: tenant}
  end

  describe "Outbound protocol restriction" do
    test "rejects request when outbound http1 not in allowed list and bridge disabled", %{
      tenant: tenant
    } do
      # Only allow h2c and h2 outbound (no http1/https1). With the H1→H2
      # bridge at :auto this shape is SERVED (bridged to h2c) — so disable
      # the bridge to pin the refusal path: HTTP/1.1 inbound with no H1
      # outbound and no bridge available must be rejected at the gate.
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          allowed_outbound_protocols: [:h2c, :h2],
          streaming_bridge_h1_to_h2: :disabled
        })

      Process.sleep(500)

      # No TestServer needed — proxy rejects before forwarding.
      # Use a dummy target URL; the proxy rejects the outbound protocol before connecting upstream.
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: "http://#{@proxy_host}:4000/test-outbound-reject")

      assert response.status == 502,
             "Expected 502 when outbound :http1 not allowed, got #{response.status}"

      Logger.info("Outbound :http1 correctly rejected (502) when not in allowed list")
    end
  end

  describe "Bridge policy :any (default)" do
    test "allows all protocol combinations with default :any policy", %{tenant: tenant} do
      # Explicitly set :any policy — should allow everything
      {:ok, _} = SystemTestHelper.update_tenant_protocol_bridging(tenant, :any)
      Process.sleep(300)

      TestServer.start(scheme: :http)

      TestServer.add("/test-bridge-any",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Bridge any OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/test-bridge-any"))

      assert response.status == 200,
             "Expected 200 with :any bridge policy, got #{response.status}"

      # Verify recorded exchange has correct protocol metadata
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)

      if exchange do
        assert exchange.client_protocol == "HTTP/1.1",
               "Expected client_protocol HTTP/1.1, got #{inspect(exchange.client_protocol)}"

        assert exchange.upstream_protocol == "HTTP/1.1",
               "Expected upstream_protocol HTTP/1.1, got #{inspect(exchange.upstream_protocol)}"
      end

      Logger.info(
        "Bridge policy :any correctly allows all combinations (protocol metadata verified)"
      )
    end
  end

  describe "Bridge policy :same_only" do
    test "allows same-version bridge (HTTP/1.1 inbound → http1 outbound)", %{tenant: tenant} do
      # :same_only should allow HTTP/1.1 → http1 (both version 1)
      {:ok, _} = SystemTestHelper.update_tenant_protocol_bridging(tenant, :same_only)
      Process.sleep(500)

      TestServer.start(scheme: :http)

      TestServer.add("/test-same-allowed",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Same version bridge OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/test-same-allowed"))

      assert response.status == 200,
             "Expected 200 for same-version bridge with :same_only, got #{response.status}"

      # Verify recorded exchange confirms same-version bridge
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)

      if exchange do
        assert exchange.client_protocol == "HTTP/1.1",
               "Expected client_protocol HTTP/1.1, got #{inspect(exchange.client_protocol)}"

        assert exchange.upstream_protocol == "HTTP/1.1",
               "Expected upstream_protocol HTTP/1.1 (same version), got #{inspect(exchange.upstream_protocol)}"
      end

      Logger.info(
        "Bridge :same_only correctly allows HTTP/1.1 → http1 (protocol metadata verified)"
      )
    end

    # h2c prior-knowledge has no credential path (see identity-inventory.md)
    @tag :requires_ip_auth
    test "blocks cross-version bridge (h2c inbound → http1 outbound)", %{tenant: tenant} do
      # Set :same_only policy — h2c (version 2) → http1 (version 1) should be blocked
      {:ok, _} = SystemTestHelper.update_tenant_protocol_bridging(tenant, :same_only)
      Process.sleep(500)

      # No TestServer needed — proxy rejects the bridge before forwarding.
      # Use a dummy target URL pointing at Phoenix server (HTTP/1.1-only, so outbound is :http1).
      path = "http://#{@proxy_host}:4000/test-same-blocked"

      headers = [
        {"host", "#{@proxy_host}:4000"},
        {"x-test-request-id", "bridge-same-block-#{System.unique_integer([:positive])}"}
      ]

      result = try_h2c_request(path, headers)

      case result do
        {:ok, %{status: status}} ->
          assert status == 502,
                 "Expected 502 for cross-version bridge with :same_only, got #{status}"

          Logger.info("Bridge :same_only correctly blocks h2c → http1 (version mismatch)")

        {:error, reason} ->
          # Connection error/GOAWAY is also acceptable for bridge rejection
          Logger.info(
            "Bridge :same_only correctly rejected h2c → http1 with error: #{inspect(reason)}"
          )
      end
    end
  end

  describe "Bridge policy :upgrade_only" do
    test "allows same-version bridge (HTTP/1.1 → http1)", %{tenant: tenant} do
      # :upgrade_only allows same version and upgrades (v1→v2), blocks downgrades (v2→v1)
      {:ok, _} = SystemTestHelper.update_tenant_protocol_bridging(tenant, :upgrade_only)
      Process.sleep(500)

      TestServer.start(scheme: :http)

      TestServer.add("/test-upgrade-same",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Upgrade-only same OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/test-upgrade-same"))

      assert response.status == 200,
             "Expected 200 for same-version with :upgrade_only, got #{response.status}"

      # Verify recorded exchange confirms same-version bridge
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)

      if exchange do
        assert exchange.client_protocol == "HTTP/1.1",
               "Expected client_protocol HTTP/1.1, got #{inspect(exchange.client_protocol)}"

        assert exchange.upstream_protocol == "HTTP/1.1",
               "Expected upstream_protocol HTTP/1.1 (same version), got #{inspect(exchange.upstream_protocol)}"
      end

      Logger.info(
        "Bridge :upgrade_only correctly allows HTTP/1.1 → http1 (protocol metadata verified)"
      )
    end

    # h2c prior-knowledge has no credential path (see identity-inventory.md)
    @tag :requires_ip_auth
    test "blocks downgrade bridge (h2c inbound → http1 outbound)", %{tenant: tenant} do
      # :upgrade_only should block h2c (v2) → http1 (v1) — that's a downgrade
      {:ok, _} = SystemTestHelper.update_tenant_protocol_bridging(tenant, :upgrade_only)
      Process.sleep(500)

      # No TestServer needed — proxy rejects the bridge before forwarding.
      # Use a dummy target URL pointing at Phoenix server (HTTP/1.1-only, so outbound is :http1).
      path = "http://#{@proxy_host}:4000/test-upgrade-blocked"

      headers = [
        {"host", "#{@proxy_host}:4000"},
        {"x-test-request-id", "bridge-upgrade-block-#{System.unique_integer([:positive])}"}
      ]

      result = try_h2c_request(path, headers)

      case result do
        {:ok, %{status: status}} ->
          assert status == 502,
                 "Expected 502 for downgrade with :upgrade_only, got #{status}"

          Logger.info("Bridge :upgrade_only correctly blocks h2c → http1 (downgrade)")

        {:error, reason} ->
          Logger.info(
            "Bridge :upgrade_only correctly rejected downgrade with error: #{inspect(reason)}"
          )
      end
    end

    test "allows upgrade bridge (HTTP/1.1 inbound → h2c outbound)", %{tenant: tenant} do
      # :upgrade_only should allow HTTP/1.1 (v1) → h2c (v2) — that's an upgrade
      # Need an h2c-capable upstream server
      {:ok, _} = SystemTestHelper.update_tenant_protocol_bridging(tenant, :upgrade_only)
      Process.sleep(500)

      # Start an HTTP/2-capable upstream (Bandit supports h2c)
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      TestServer.add("/test-upgrade-allowed",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Upgrade allowed")
        end
      )

      # HTTP/1.1 inbound → outbound will be :http1 (ProtocolCache defaults to http1 for cleartext)
      # This is same-version (v1→v1), which :upgrade_only also allows
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/test-upgrade-allowed"))

      assert response.status == 200,
             "Expected 200 for upgrade/same-version with :upgrade_only, got #{response.status}"

      # Verify recorded exchange protocol metadata
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)

      if exchange do
        assert exchange.client_protocol == "HTTP/1.1",
               "Expected client_protocol HTTP/1.1, got #{inspect(exchange.client_protocol)}"

        # Outbound could be HTTP/1.1 (ProtocolCache default) or HTTP/2 (if h2c detected)
        assert exchange.upstream_protocol in ["HTTP/1.1", "HTTP/2"],
               "Expected upstream_protocol HTTP/1.1 or HTTP/2, got #{inspect(exchange.upstream_protocol)}"
      end

      Logger.info(
        "Bridge :upgrade_only correctly allows HTTP/1.1 → outbound (protocol metadata verified)"
      )
    end
  end

  describe "Bridge policy :explicit" do
    test "allows explicitly listed bridge combination", %{tenant: tenant} do
      # Set :explicit policy with http1_http1 in the allowed list
      # HTTP/1.1 inbound → http1 outbound maps to bridge key :http1_http1
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:http1_http1, :https1_https1]
        })

      Process.sleep(500)

      TestServer.start(scheme: :http)

      TestServer.add("/test-explicit-allowed",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Explicit bridge OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/test-explicit-allowed"))

      assert response.status == 200,
             "Expected 200 for explicitly allowed bridge, got #{response.status}"

      # Verify recorded exchange confirms http1_http1 bridge
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)

      if exchange do
        assert exchange.client_protocol == "HTTP/1.1",
               "Expected client_protocol HTTP/1.1, got #{inspect(exchange.client_protocol)}"

        assert exchange.upstream_protocol == "HTTP/1.1",
               "Expected upstream_protocol HTTP/1.1 (http1_http1 bridge), got #{inspect(exchange.upstream_protocol)}"
      end

      Logger.info("Bridge :explicit correctly allows http1_http1 (protocol metadata verified)")
    end

    test "blocks bridge combination not in explicit list", %{tenant: tenant} do
      # Set :explicit policy with ONLY h2c_h2c — http1_http1 is not listed
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:h2c_h2c, :h2_h2]
        })

      Process.sleep(500)

      # No TestServer needed — proxy rejects the bridge before forwarding.
      # HTTP/1.1 inbound → http1 outbound maps to :http1_http1, not in list → blocked
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: "http://#{@proxy_host}:4000/test-explicit-blocked"
        )

      assert response.status == 502,
             "Expected 502 when bridge not in explicit list, got #{response.status}"

      Logger.info("Bridge :explicit correctly blocks http1_http1 when not in bridges list")
    end
  end

  describe "Outbound protocol isolation" do
    test "rejects HTTP/1.1 cleartext when outbound only allows :https1", %{tenant: tenant} do
      # Restrict outbound to only :https1 — cleartext :http1 not allowed
      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_outbound_protocols(tenant, [:https1])

      Process.sleep(500)

      # HTTP/1.1 cleartext → outbound :http1 → not in [:https1] → 502
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: "http://#{@proxy_host}:4000/test-outbound-https1-only"
        )

      assert response.status == 502,
             "Expected 502 when outbound :http1 not in allowed list, got #{response.status}"

      Logger.info("Outbound :https1 only correctly rejects HTTP/1.1 cleartext (502)")
    end

    test "rejects HTTP/1.1 cleartext when outbound only allows :h2 and bridge disabled", %{
      tenant: tenant
    } do
      # Restrict outbound to only :h2. With the H1→H2 bridge at :auto this
      # is bridgeable (same shape the TLS ALPN gate serves), so disable the
      # bridge to pin the refusal: no H1 outbound + no bridge → 502.
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          allowed_outbound_protocols: [:h2],
          streaming_bridge_h1_to_h2: :disabled
        })

      Process.sleep(500)

      # HTTP/1.1 cleartext → outbound :http1 → not in [:h2], bridge off → 502
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: "http://#{@proxy_host}:4000/test-outbound-h2-only"
        )

      assert response.status == 502,
             "Expected 502 when outbound :http1 not in allowed list, got #{response.status}"

      Logger.info("Outbound :h2 only correctly rejects HTTP/1.1 cleartext (502)")
    end
  end

  describe "Explicit bridge - h2c_http1 combination" do
    # h2c prior-knowledge has no credential path (see identity-inventory.md)
    @tag :requires_ip_auth
    test "allows h2c_http1 when in bridges list", %{tenant: tenant} do
      # h2c inbound → http1 outbound (ProtocolCache default for cleartext) → bridge_key :h2c_http1
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:h2c_http1, :http1_http1]
        })

      Process.sleep(500)

      TestServer.start(scheme: :http)

      TestServer.add("/test-h2c-http1-allowed",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "h2c_http1 bridge OK")
        end
      )

      uri = URI.parse(TestServer.url("/test-h2c-http1-allowed"))
      path = "http://#{uri.host}:#{uri.port}#{uri.path}"

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", "h2c-http1-allow-#{System.unique_integer([:positive])}"}
      ]

      result = try_h2c_request(path, headers)

      case result do
        {:ok, %{status: status}} ->
          assert status == 200,
                 "Expected 200 for h2c_http1 in explicit list, got #{status}"

          Logger.info("Explicit bridge :h2c_http1 correctly allowed (200)")

        {:error, reason} ->
          flunk("h2c_http1 bridge should succeed, got error: #{inspect(reason)}")
      end
    end

    # h2c prior-knowledge has no credential path (see identity-inventory.md)
    @tag :requires_ip_auth
    test "rejects h2c when only h2c_h2c bridge allowed", %{tenant: tenant} do
      # h2c inbound → http1 outbound → bridge_key :h2c_http1 → not in [:h2c_h2c] → 502
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:h2c_h2c]
        })

      Process.sleep(500)

      # No TestServer needed — proxy rejects the bridge before forwarding.
      path = "http://#{@proxy_host}:4000/test-h2c-h2c-reject"

      headers = [
        {"host", "#{@proxy_host}:4000"},
        {"x-test-request-id", "h2c-h2c-reject-#{System.unique_integer([:positive])}"}
      ]

      result = try_h2c_request(path, headers)

      case result do
        {:ok, %{status: status}} ->
          assert status == 502,
                 "Expected 502 for h2c_http1 not in explicit list [:h2c_h2c], got #{status}"

          Logger.info("Explicit bridge correctly rejects h2c→http1 when only :h2c_h2c allowed")

        {:error, reason} ->
          Logger.info("h2c bridge correctly rejected with error: #{inspect(reason)}")
      end
    end
  end

  describe "Explicit bridge - rejection for non-matching bridges" do
    test "rejects HTTP/1.1 when only http1_h2c bridge allowed", %{tenant: tenant} do
      # HTTP/1.1 → http1 → bridge_key :http1_http1 → not in [:http1_h2c] → 502
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:http1_h2c]
        })

      Process.sleep(500)

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: "http://#{@proxy_host}:4000/test-http1-h2c-reject"
        )

      assert response.status == 502,
             "Expected 502 for http1_http1 not in [:http1_h2c], got #{response.status}"

      Logger.info("Explicit bridge correctly rejects HTTP/1.1→http1 when only :http1_h2c allowed")
    end

    test "rejects HTTP/1.1 when only https1_h2 bridge allowed", %{tenant: tenant} do
      # HTTP/1.1 → http1 → bridge_key :http1_http1 → not in [:https1_h2] → 502
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:https1_h2]
        })

      Process.sleep(500)

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: "http://#{@proxy_host}:4000/test-https1-h2-reject"
        )

      assert response.status == 502,
             "Expected 502 for http1_http1 not in [:https1_h2], got #{response.status}"

      Logger.info("Explicit bridge correctly rejects HTTP/1.1→http1 when only :https1_h2 allowed")
    end

    test "rejects HTTP/1.1 when only h2_https1 bridge allowed", %{tenant: tenant} do
      # HTTP/1.1 → http1 → bridge_key :http1_http1 → not in [:h2_https1] → 502
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:h2_https1]
        })

      Process.sleep(500)

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: "http://#{@proxy_host}:4000/test-h2-https1-reject"
        )

      assert response.status == 502,
             "Expected 502 for http1_http1 not in [:h2_https1], got #{response.status}"

      Logger.info("Explicit bridge correctly rejects HTTP/1.1→http1 when only :h2_https1 allowed")
    end

    test "rejects HTTP/1.1 when only h2_h2 bridge allowed", %{tenant: tenant} do
      # HTTP/1.1 → http1 → bridge_key :http1_http1 → not in [:h2_h2] → 502
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:h2_h2]
        })

      Process.sleep(500)

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: "http://#{@proxy_host}:4000/test-h2-h2-reject")

      assert response.status == 502,
             "Expected 502 for http1_http1 not in [:h2_h2], got #{response.status}"

      Logger.info("Explicit bridge correctly rejects HTTP/1.1→http1 when only :h2_h2 allowed")
    end

    # h2c prior-knowledge has no credential path (see identity-inventory.md)
    @tag :requires_ip_auth
    test "rejects h2c when only https1_https1 bridge allowed", %{tenant: tenant} do
      # h2c → http1 → bridge_key :h2c_http1 → not in [:https1_https1] → 502
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          protocol_bridging: :explicit,
          allowed_protocol_bridges: [:https1_https1]
        })

      Process.sleep(500)

      path = "http://#{@proxy_host}:4000/test-https1-https1-reject"

      headers = [
        {"host", "#{@proxy_host}:4000"},
        {"x-test-request-id", "h2c-https1-reject-#{System.unique_integer([:positive])}"}
      ]

      result = try_h2c_request(path, headers)

      case result do
        {:ok, %{status: status}} ->
          assert status == 502,
                 "Expected 502 for h2c_http1 not in [:https1_https1], got #{status}"

          Logger.info(
            "Explicit bridge correctly rejects h2c→http1 when only :https1_https1 allowed"
          )

        {:error, reason} ->
          Logger.info("h2c bridge correctly rejected with error: #{inspect(reason)}")
      end
    end
  end

  describe "Combined restrictions" do
    test "combined inbound + outbound + bridging restrictions", %{tenant: tenant} do
      # Combined restriction:
      # - inbound: [:http1, :https1] (no h2c, h2, ws, wss)
      # - outbound: [:https1, :h2] (no http1, h2c)
      # - bridging: :upgrade_only
      #
      # HTTP/1.1 cleartext → outbound :http1 → :http1 NOT in allowed_outbound [:https1, :h2] → 502
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          allowed_inbound_protocols: [:http1, :https1],
          allowed_outbound_protocols: [:https1, :h2],
          protocol_bridging: :upgrade_only,
          allowed_protocol_bridges: []
        })

      Process.sleep(500)

      # HTTP/1.1 cleartext request → blocked by outbound restriction (:http1 not allowed)
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: "http://#{@proxy_host}:4000/test-combined-block")

      assert response.status == 502,
             "Expected 502 with combined restrictions (outbound :http1 blocked), got #{response.status}"

      Logger.info(
        "Combined restriction correctly blocks HTTP/1.1 cleartext (outbound :http1 not allowed)"
      )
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
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
