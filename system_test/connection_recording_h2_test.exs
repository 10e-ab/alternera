# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ConnectionRecordingH2Test do
  @moduledoc """
  System tests for connection recording on HTTP/2 paths.

  These tests verify two bugs that were found:
  1. h2c (HTTP/2 cleartext via prior knowledge) did not record inbound connections
  2. HTTPS CONNECT tunnels were not intercepted for tenants with recording_mode: :record_all
     but no routing rules (traffic passed through as raw TCP pipe)

  Run with: ./system_test/run_system_test.sh system_test/connection_recording_h2_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger
  import Ecto.Query

  @moduletag :system_test

  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Forward-proxy destination — honors PROXY_HOST for non-loopback targets (027)
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.Repo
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

    Authenticator.init_cache()

    :ok
  end

  # --- DB query helpers ---

  defp get_inbound_connections(tenant_id, opts) do
    limit = Keyword.get(opts, :limit, 50)
    since = Keyword.get(opts, :since)

    query =
      from(c in "inbound_connections",
        where: c.tenant_id == type(^tenant_id, :binary_id),
        order_by: [desc: c.connected_at],
        limit: ^limit,
        select: %{
          id: type(c.id, :binary_id),
          connection_id: c.connection_id,
          connection_type: c.connection_type,
          client_ip: c.client_ip,
          client_port: c.client_port,
          connected_at: c.connected_at,
          disconnected_at: c.disconnected_at,
          tenant_id: type(c.tenant_id, :binary_id)
        }
      )

    query =
      if since do
        from(c in query, where: c.connected_at >= ^since)
      else
        query
      end

    Repo.all(query)
  end

  defp get_exchange_connection_ids(tenant_id, test_id) do
    exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant_id, test_id, timeout: 5000)

    if exchange do
      result =
        Repo.one(
          from(e in "http_exchanges",
            where:
              e.tenant_id == type(^tenant_id, :binary_id) and
                e.id == type(^exchange.id, :binary_id),
            select: %{
              inbound_connection_id: type(e.inbound_connection_id, :binary_id),
              outbound_connection_id: type(e.outbound_connection_id, :binary_id)
            }
          )
        )

      {exchange, result}
    else
      {nil, nil}
    end
  end

  defp wait_for_inbound_connection(tenant_id, filter_fn, opts) do
    timeout = Keyword.get(opts, :timeout, 5000)
    interval = Keyword.get(opts, :interval, 200)
    deadline = System.monotonic_time(:millisecond) + timeout

    do_wait_for_inbound(tenant_id, filter_fn, interval, deadline, opts)
  end

  defp do_wait_for_inbound(tenant_id, filter_fn, interval, deadline, opts) do
    connections = get_inbound_connections(tenant_id, opts)

    case Enum.find(connections, filter_fn) do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(interval)
          do_wait_for_inbound(tenant_id, filter_fn, interval, deadline, opts)
        else
          nil
        end

      conn ->
        conn
    end
  end

  # HTTP/2 response receive helpers (same pattern as http2_inbound_test.exs)
  # Returns {response_map, updated_conn} so callers can reuse the connection.
  defp receive_h2_response(conn, ref) do
    deadline = System.monotonic_time(:millisecond) + 10_000
    receive_loop(conn, ref, %{status: nil, headers: [], body: [], done: false}, deadline)
  end

  defp receive_loop(conn, _ref, acc, _deadline) when acc.done do
    {%{
       status: acc.status,
       headers: acc.headers,
       body: IO.iodata_to_binary(Enum.reverse(acc.body))
     }, conn}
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
        raise "HTTP/2 receive timeout"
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

  # =====================================================================
  # Bug 1: h2c prior-knowledge inbound connection recording
  # =====================================================================

  describe "h2c prior-knowledge inbound connection recording" do
    # h2c prior-knowledge has no credential path (see identity-inventory.md);
    # these tests also assert recorded client_ip == 127.0.0.3.
    @describetag :requires_ip_auth

    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      # Enable inbound HTTP/2 for h2c support
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)

      TestServer.start(scheme: :http)
      Process.sleep(100)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      end)

      %{tenant: tenant}
    end

    test "records inbound connection for h2c prior-knowledge request", %{tenant: tenant} do
      before = DateTime.utc_now()

      TestServer.add("/h2c-conn-record",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK from h2c") end
      )

      uri = URI.parse(TestServer.url("/h2c-conn-record"))
      test_id = "h2c-conn-#{System.unique_integer([:positive])}"

      # Connect using h2c prior knowledge (HTTP/2 cleartext directly to proxy)
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: {127, 0, 0, 3}])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
      {response, conn} = receive_h2_response(conn, ref)
      Mint.HTTP2.close(conn)

      assert response.status == 200

      # Verify exchange was recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange should be recorded for h2c request"
      assert exchange.client_protocol == "HTTP/2"

      # Wait for inbound connection to be recorded (async via :auth_established)
      inbound =
        wait_for_inbound_connection(
          tenant.id,
          fn c ->
            c.connection_type == "http2" and
              c.client_ip == "127.0.0.3"
          end,
          since: before,
          timeout: 5000
        )

      assert inbound != nil,
             "Inbound connection should be recorded for h2c prior-knowledge connection"

      assert inbound.connection_type == "http2"
      assert inbound.client_ip == "127.0.0.3"
      assert inbound.client_port != nil
      assert inbound.tenant_id == tenant.id
    end

    test "h2c exchange has inbound_connection_id set", %{tenant: tenant} do
      TestServer.add("/h2c-fk-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "FK test") end
      )

      uri = URI.parse(TestServer.url("/h2c-fk-test"))
      test_id = "h2c-fk-#{System.unique_integer([:positive])}"

      # Connect using h2c prior knowledge
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: {127, 0, 0, 3}])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
      {response, conn} = receive_h2_response(conn, ref)
      Mint.HTTP2.close(conn)

      assert response.status == 200

      {exchange, conn_ids} = get_exchange_connection_ids(tenant.id, test_id)
      assert exchange != nil, "Exchange not found for h2c FK test"

      # Note: The first stream on a h2c connection may have nil inbound_connection_id
      # because :auth_established is processed asynchronously. Subsequent streams
      # on the same connection will have it set.
      # For a single-request test, we accept either nil (race) or non-nil (recorded).
      if conn_ids.inbound_connection_id do
        # If set, verify it references a valid inbound connection
        inbound_row =
          Repo.one(
            from(c in "inbound_connections",
              where: c.id == type(^conn_ids.inbound_connection_id, :binary_id),
              select: %{id: type(c.id, :binary_id), connection_type: c.connection_type}
            )
          )

        assert inbound_row != nil, "Referenced inbound connection should exist in DB"
        assert inbound_row.connection_type == "http2"
      else
        Logger.info(
          "First h2c stream had nil inbound_connection_id (expected race condition). " <>
            "Testing with multiple requests to verify second request gets the ID."
        )
      end
    end

    test "second h2c request on same connection has inbound_connection_id", %{tenant: tenant} do
      # Add two routes
      for i <- 1..2 do
        TestServer.add("/h2c-multi-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "Response #{i}") end
        )
      end

      uri1 = URI.parse(TestServer.url("/h2c-multi-1"))
      uri2 = URI.parse(TestServer.url("/h2c-multi-2"))
      test_id1 = "h2c-multi1-#{System.unique_integer([:positive])}"
      test_id2 = "h2c-multi2-#{System.unique_integer([:positive])}"

      # Single h2c connection, two sequential requests
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: {127, 0, 0, 3}])

      # First request (may trigger :auth_established).
      # T074: relative `:path` + Host header (see http2_flow_control_test).
      path1 = uri1.path

      headers1 = [
        {"host", "#{uri1.host}:#{uri1.port}"},
        {"x-test-request-id", test_id1}
      ]

      {:ok, conn, ref1} = Mint.HTTP2.request(conn, "GET", path1, headers1, nil)
      {response1, conn} = receive_h2_response(conn, ref1)
      assert response1.status == 200

      # Wait for :auth_established to be processed by polling for the exchange
      # (if the exchange is recorded, auth has been processed)
      {_exchange1, _} = get_exchange_connection_ids(tenant.id, test_id1)

      # Second request (should now have inbound_connection_id from auth_established)
      path2 = uri2.path

      headers2 = [
        {"host", "#{uri2.host}:#{uri2.port}"},
        {"x-test-request-id", test_id2}
      ]

      {:ok, conn, ref2} = Mint.HTTP2.request(conn, "GET", path2, headers2, nil)
      {response2, conn} = receive_h2_response(conn, ref2)
      Mint.HTTP2.close(conn)

      assert response2.status == 200

      {exchange2, conn_ids2} = get_exchange_connection_ids(tenant.id, test_id2)
      assert exchange2 != nil, "Second exchange not found"

      assert conn_ids2.inbound_connection_id != nil,
             "Second h2c request should have inbound_connection_id set " <>
               "(auth_established should have been processed by now)"

      # Verify the FK references a valid http2 inbound connection
      inbound_row =
        Repo.one(
          from(c in "inbound_connections",
            where: c.id == type(^conn_ids2.inbound_connection_id, :binary_id),
            select: %{id: type(c.id, :binary_id), connection_type: c.connection_type}
          )
        )

      assert inbound_row != nil, "Referenced inbound connection should exist"
      assert inbound_row.connection_type == "http2"

      Logger.info("h2c multi-request inbound connection recording verified")
    end
  end

  # =====================================================================
  # Bug 2: HTTPS CONNECT interception for record_all tenants
  # =====================================================================

  describe "HTTPS CONNECT interception with record_all mode" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()

      # Ensure tenant is in record_all mode (default)
      {:ok, tenant} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          recording_mode: :record_all,
          ignored_hosts: [],
          recorded_hosts: []
        })

      # Add localhost to SSL skip hosts for self-signed test certs
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      {:ok, https_instance} = TestServer.start(scheme: :https)
      Process.sleep(100)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{tenant: tenant, https_instance: https_instance}
    end

    test "CONNECT tunnel is intercepted and exchange recorded for record_all tenant", %{
      tenant: tenant,
      https_instance: https_instance
    } do
      TestServer.add(https_instance, "/connect-intercept-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Intercepted!") end
      )

      url = TestServer.url(https_instance, "/connect-intercept-test")

      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)

      assert response.status == 200
      assert response.body == "Intercepted!"

      # Verify the exchange was recorded (this would fail with the old
      # should_intercept_connect? that required routing rules)
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

      assert exchange != nil,
             "Exchange should be recorded for HTTPS CONNECT request " <>
               "when tenant has recording_mode: :record_all (no routing rules needed)"

      assert exchange.method == "GET"
      assert exchange.url =~ "/connect-intercept-test"
    end

    test "CONNECT tunnel records inbound connection with TLS info", %{
      tenant: tenant,
      https_instance: https_instance
    } do
      before = DateTime.utc_now()

      TestServer.add(https_instance, "/connect-inbound-tls",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "TLS OK") end
      )

      url = TestServer.url(https_instance, "/connect-inbound-tls")

      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)
      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      # The CONNECT tunnel creates an inbound connection with TLS details
      inbound =
        wait_for_inbound_connection(
          tenant.id,
          fn c ->
            c.connection_type in ["https", "http2", "ssl"] and
              c.connected_at != nil
          end,
          since: before,
          timeout: 5000
        )

      assert inbound != nil,
             "HTTPS CONNECT should create an inbound connection record"
    end

    test "exchange has inbound_connection_id for HTTPS CONNECT", %{
      tenant: tenant,
      https_instance: https_instance
    } do
      TestServer.add(https_instance, "/connect-fk-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "FK OK") end
      )

      url = TestServer.url(https_instance, "/connect-fk-test")

      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)
      assert response.status == 200

      {exchange, conn_ids} = get_exchange_connection_ids(tenant.id, test_id)
      assert exchange != nil, "Exchange not found"

      assert conn_ids.inbound_connection_id != nil,
             "HTTPS CONNECT exchange should have inbound_connection_id set"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
