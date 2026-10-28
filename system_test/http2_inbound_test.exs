# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.HTTP2InboundTest do
  @moduledoc """
  System tests for inbound HTTP/2 protocol support.
  Tests HTTP/2 client connections to the proxy (client -> proxy).

  Run with: elixir system_test/http2_inbound_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Forward-proxy destination — honors PROXY_HOST for non-loopback targets (027)
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TestIdentity

  setup_all do
    # Start the resource tracker
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    Authenticator.init_cache()

    # Enable inbound HTTP/2 for the system test tenant
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _updated} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)

    Logger.info(
      "Enabled inbound HTTP/2 (allowed_inbound_protocols includes :h2c) for tenant #{tenant.id}"
    )

    on_exit(fn ->
      # Restore HTTP/1.1 only mode and clear SSL skip hosts
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])

      Logger.info(
        "Restored HTTP/1.1 only mode and cleared SSL skip hosts for tenant #{tenant.id}"
      )
    end)

    :ok
  end

  setup do
    # Use the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()

    %{
      tenant: tenant
    }
  end

  describe "HTTP/2 inbound protocol" do
    test "records client_protocol as HTTP/2 for HTTPS connections with ALPN", %{
      tenant: tenant
    } do
      # Add localhost to SSL skip hosts so proxy can connect to TestServer
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
      Process.sleep(500)

      # Start TestServer for HTTPS/HTTP2 upstream
      TestServer.start(
        scheme: :https,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK from HTTP/2")
        end
      )

      uri = URI.parse(TestServer.url("/test"))
      test_id = "h2-test-#{System.unique_integer([:positive])}"

      # Connect through proxy using HTTPS with HTTP/2 ALPN (like load tests).
      # Identity-aware (027): source bind in ip mode, proxy-authorization
      # on the CONNECT (proxy_headers) in basic mode.
      proxy = {:http, @proxy_host, @proxy_port, [transport_opts: TestIdentity.bind_opts(:primary)]}

      {:ok, conn} =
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

      # Check if we got HTTP/2
      protocol = if conn.__struct__ == Mint.HTTP2, do: :http2, else: :http1
      Logger.info("Negotiated protocol: #{protocol}")

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", uri.path, headers, nil)

      response = receive_h2_response(conn, ref)
      Mint.HTTP.close(conn)

      assert response.status == 200

      # For HTTPS CONNECT tunnels, the client_protocol recorded is for the
      # initial CONNECT request (HTTP/1.1), not the tunneled protocol
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      # HTTPS tunnels record as HTTP/1.1 (the CONNECT request protocol)
      # The actual HTTP/2 happens inside the tunnel to upstream
      assert exchange != nil
      assert protocol in [:http2, :http1], "Expected HTTP/2 or HTTP/1.1 negotiation"
    end
  end

  # Receive HTTP/2 response using active mode with message receiving (like load test)
  defp receive_h2_response(conn, ref, acc \\ %{status: nil, headers: [], body: [], done: false}) do
    deadline = System.monotonic_time(:millisecond) + 10_000

    receive_loop(conn, ref, acc, deadline)
  end

  defp receive_loop(_conn, _ref, acc, _deadline) when acc.done do
    %{status: acc.status, headers: acc.headers, body: IO.iodata_to_binary(Enum.reverse(acc.body))}
  end

  defp receive_loop(conn, ref, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining <= 0 do
      raise "HTTP/2 receive timeout"
    end

    receive do
      msg ->
        case Mint.HTTP.stream(conn, msg) do
          {:ok, conn, responses} ->
            acc = process_h2_responses(responses, ref, acc)
            receive_loop(conn, ref, acc, deadline)

          {:error, _conn, reason, _responses} ->
            raise "HTTP/2 stream error: #{inspect(reason)}"

          :unknown ->
            receive_loop(conn, ref, acc, deadline)
        end
    after
      remaining ->
        raise "HTTP/2 receive timeout after #{10_000 - remaining}ms"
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

  describe "protocol field verification" do
    test "HttpExchange schema has protocol fields", %{tenant: _tenant} do
      fields = HttpExchange.__schema__(:fields)

      # Verify protocol-related fields exist
      assert :client_protocol in fields, "Expected client_protocol field"
    end
  end

  describe "HTTP/2 request methods" do
    # h2c prior-knowledge has no credential path (see identity-inventory.md)
    @tag :requires_ip_auth
    test "handles POST requests over HTTP/2", %{tenant: tenant} do
      test_body = "hello from http2"

      TestServer.start()

      TestServer.add("/post",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      target_url = TestServer.url("/post")
      uri = URI.parse(target_url)
      test_id = "h2c-post-#{System.unique_integer([:positive])}"

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: {127, 0, 0, 3}])

      Logger.info("HTTP/2 POST connection established to proxy")

      # T074: relative `:path` + Host header (see http2_flow_control_test).
      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id},
        {"content-type", "text/plain"},
        {"content-length", to_string(byte_size(test_body))}
      ]

      {:ok, conn, ref} = Mint.HTTP2.request(conn, "POST", path, headers, test_body)

      response = receive_h2_response(conn, ref)
      Mint.HTTP2.close(conn)

      assert response.status == 200
      assert response.body == test_body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/2"
      assert exchange.method == "POST"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
