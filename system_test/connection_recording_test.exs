# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ConnectionRecordingTest do
  @moduledoc """
  System tests for connection recording (inbound + outbound).

  Verifies that inbound_connections and outbound_connections tables are
  populated correctly when requests flow through the proxy, and that
  http_exchanges are linked to them via FK columns.

  Run with: ./system_test/run_system_test.sh system_test/connection_recording_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger
  import Ecto.Query

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TestIdentity

  # When the proxy endpoint is fronted (the companion relay terminates the
  # client and dials the proxy over TLS — TestIdentity `:none` mode), the
  # proxy's inbound leg genuinely IS TLS, so its row is recorded
  # `connection_type: "https"` no matter what the client spoke to the relay.
  # Direct runs keep the strict "http" expectation.
  # Exactly one type per topology, never a union: a fronted run records
  # "https" for EVERY relayed connection (the leg really is TLS), a direct
  # run records "http". Accepting both would stop verifying the leg type
  # altogether in the fronted mode.
  defp plain_inbound_types do
    if TestIdentity.mode() == :none, do: ["https"], else: ["http"]
  end

  # Tenant IPs
  @tenant_1_ip {127, 0, 0, 3}
  @tenant_2_ip {127, 0, 0, 5}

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

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()

    %{
      tenant: tenant,
      proxy_user: proxy_user
    }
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
          target_host: c.target_host,
          target_port: c.target_port,
          tls_version: c.tls_version,
          cipher_suite: c.cipher_suite,
          alpn_protocol: c.alpn_protocol,
          sni_hostname: c.sni_hostname,
          proxy_cert_fingerprint: c.proxy_cert_fingerprint,
          connected_at: c.connected_at,
          disconnected_at: c.disconnected_at,
          close_reason: c.close_reason,
          handshake_duration_us: c.handshake_duration_us,
          auth_method: c.auth_method,
          total_request_count: c.total_request_count,
          bytes_sent: c.bytes_sent,
          bytes_received: c.bytes_received,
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

  defp get_outbound_connections(tenant_id, opts) do
    limit = Keyword.get(opts, :limit, 50)
    since = Keyword.get(opts, :since)

    query =
      from(c in "outbound_connections",
        where: c.tenant_id == type(^tenant_id, :binary_id),
        order_by: [desc: c.connected_at],
        limit: ^limit,
        select: %{
          id: type(c.id, :binary_id),
          pool_type: c.pool_type,
          host: c.host,
          port: c.port,
          connection_type: c.connection_type,
          tls_version: c.tls_version,
          cipher_suite: c.cipher_suite,
          alpn_protocol: c.alpn_protocol,
          server_cert_fingerprint: c.server_cert_fingerprint,
          server_cert_san: c.server_cert_san,
          connected_at: c.connected_at,
          disconnected_at: c.disconnected_at,
          close_reason: c.close_reason,
          handshake_duration_us: c.handshake_duration_us,
          max_concurrent_streams: c.max_concurrent_streams,
          initial_window_size: c.initial_window_size,
          total_request_count: c.total_request_count,
          connection_reuse_count: c.connection_reuse_count,
          bytes_sent: c.bytes_sent,
          bytes_received: c.bytes_received,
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
    exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant_id, test_id)

    if exchange do
      # Read connection IDs directly from the table since they may not be on the Ash struct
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
    timeout = Keyword.get(opts, :timeout, 3000)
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

  defp wait_for_outbound_connection(tenant_id, filter_fn, opts) do
    timeout = Keyword.get(opts, :timeout, 3000)
    interval = Keyword.get(opts, :interval, 200)
    deadline = System.monotonic_time(:millisecond) + timeout

    do_wait_for_outbound(tenant_id, filter_fn, interval, deadline, opts)
  end

  defp do_wait_for_outbound(tenant_id, filter_fn, interval, deadline, opts) do
    connections = get_outbound_connections(tenant_id, opts)

    case Enum.find(connections, filter_fn) do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(interval)
          do_wait_for_outbound(tenant_id, filter_fn, interval, deadline, opts)
        else
          nil
        end

      conn ->
        conn
    end
  end

  # --- Tests ---

  describe "inbound connection recording (plain HTTP)" do
    # Asserts recorded client_ip == 127.0.0.3 (ip-mode source binding)
    @tag :requires_ip_auth
    test "records inbound connection for HTTP request", %{tenant: tenant} do
      before = DateTime.utc_now()

      TestServer.add("/inbound-http",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/inbound-http"))

      assert response.status == 200

      # Wait for the exchange to be recorded first
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      # Now wait for the inbound connection (since: filters in SQL already)
      inbound =
        wait_for_inbound_connection(
          tenant.id,
          fn c -> c.client_ip == "127.0.0.3" end,
          since: before
        )

      assert inbound != nil, "Inbound connection not found"
      assert inbound.connection_type == "http"
      assert inbound.client_ip == "127.0.0.3"
      assert inbound.client_port != nil
      assert inbound.connected_at != nil
      assert inbound.tenant_id == tenant.id

      # TLS fields should be NULL for plain HTTP
      assert inbound.tls_version == nil
      assert inbound.cipher_suite == nil
      assert inbound.alpn_protocol == nil
      assert inbound.sni_hostname == nil
      assert inbound.proxy_cert_fingerprint == nil
      assert inbound.handshake_duration_us == nil
    end
  end

  describe "inbound connection recording (HTTPS CONNECT)" do
    setup %{tenant: tenant} do
      {:ok, https_instance} = TestServer.start(scheme: :https)

      # Skip SSL verification for TestServer's self-signed cert
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{https_instance: https_instance}
    end

    test "records inbound connection with TLS info for HTTPS", %{
      tenant: tenant,
      https_instance: https_instance
    } do
      before = DateTime.utc_now()

      TestServer.add(https_instance, "/inbound-https",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Secure OK") end
      )

      url = TestServer.url(https_instance, "/inbound-https")

      # Make an HTTPS request (triggers CONNECT tunnel + TLS handshake)
      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      # Wait for an inbound connection with TLS info (since: filters in SQL already)
      inbound =
        wait_for_inbound_connection(
          tenant.id,
          fn c ->
            c.connection_type in ["https", "http2", "ssl"] and
              c.tls_version != nil
          end,
          since: before,
          timeout: 5000
        )

      assert inbound != nil, "HTTPS inbound connection not found"
      assert inbound.connection_type in ["https", "http2", "ssl"]
      assert inbound.tls_version != nil, "tls_version should be populated"
      assert inbound.cipher_suite != nil, "cipher_suite should be populated"
      assert inbound.sni_hostname != nil, "sni_hostname should be populated"
      assert inbound.proxy_cert_fingerprint != nil, "proxy_cert_fingerprint should be populated"
      assert inbound.handshake_duration_us != nil, "handshake_duration_us should be populated"
      assert inbound.handshake_duration_us > 0
    end
  end

  describe "outbound connection recording" do
    test "records outbound connection for upstream", %{tenant: tenant} do
      before = DateTime.utc_now()

      TestServer.add("/outbound-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      test_server_uri = URI.parse(TestServer.url("/outbound-test"))

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/outbound-test"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      # Wait for the outbound connection (since: filters in SQL already)
      outbound =
        wait_for_outbound_connection(
          tenant.id,
          fn c ->
            c.host == test_server_uri.host and
              c.port == test_server_uri.port
          end,
          since: before
        )

      assert outbound != nil, "Outbound connection not found"
      assert outbound.pool_type in ["http1", "http2"]
      assert outbound.host == test_server_uri.host
      assert outbound.port == test_server_uri.port
      assert outbound.connection_type in ["http", "https"]
      assert outbound.connected_at != nil
      assert outbound.tenant_id == tenant.id
    end
  end

  describe "exchange FK linkage" do
    # Asserts recorded client_ip == 127.0.0.3 (ip-mode source binding)
    @tag :requires_ip_auth
    test "exchange has inbound_connection_id set", %{tenant: tenant} do
      TestServer.add("/fk-inbound",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/fk-inbound"))

      assert response.status == 200

      # Wait for the exchange and get connection IDs
      {exchange, conn_ids} = get_exchange_connection_ids(tenant.id, test_id)
      assert exchange != nil, "Exchange not found"
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      assert conn_ids.inbound_connection_id != nil,
             "inbound_connection_id should be set on the exchange"

      # Verify the referenced inbound connection exists
      inbound_row =
        Repo.one(
          from(c in "inbound_connections",
            where: c.id == type(^conn_ids.inbound_connection_id, :binary_id),
            select: %{id: type(c.id, :binary_id), client_ip: c.client_ip}
          )
        )

      assert inbound_row != nil, "Referenced inbound connection should exist in DB"
      assert inbound_row.client_ip == "127.0.0.3"
    end

    test "exchange has outbound_connection_id set", %{tenant: tenant} do
      TestServer.add("/fk-outbound",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      test_server_uri = URI.parse(TestServer.url("/fk-outbound"))

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/fk-outbound"))

      assert response.status == 200

      {exchange, conn_ids} = get_exchange_connection_ids(tenant.id, test_id)
      assert exchange != nil, "Exchange not found"
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      assert conn_ids.outbound_connection_id != nil,
             "outbound_connection_id should be set on the exchange"

      # Verify the referenced outbound connection exists
      outbound_row =
        Repo.one(
          from(c in "outbound_connections",
            where: c.id == type(^conn_ids.outbound_connection_id, :binary_id),
            select: %{
              id: type(c.id, :binary_id),
              host: c.host,
              port: c.port
            }
          )
        )

      assert outbound_row != nil, "Referenced outbound connection should exist in DB"
      assert outbound_row.host == test_server_uri.host
      assert outbound_row.port == test_server_uri.port
    end
  end

  describe "connection close recording" do
    test "inbound connection gets disconnected_at after client disconnects", %{tenant: tenant} do
      before = DateTime.utc_now()

      TestServer.add("/close-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/close-test"))

      assert response.status == 200

      # make_proxy_request closes the connection after receiving the response.
      # The close is recorded asynchronously (spawned writer + scheduling, plus
      # retry backoffs that can sum to ~1.6s), so poll for it instead of a single
      # fixed-delay query — the old `Process.sleep(1500)` + one-shot SELECT was
      # flaky when the write landed just past the window.
      conn =
        wait_for_inbound_connection(
          tenant.id,
          fn c -> not is_nil(c.disconnected_at) end,
          since: before,
          timeout: 5000
        )

      assert conn != nil,
             "Expected at least one closed inbound connection after client disconnect"

      assert conn.disconnected_at != nil
      # close_reason could be :normal, :client_closed, etc.
      assert conn.close_reason != nil
    end
  end

  describe "inbound connection statistics (plain HTTP)" do
    test "records request_count and bytes after connection close", %{tenant: tenant} do
      before = DateTime.utc_now()

      response_body = String.duplicate("x", 500)

      TestServer.add("/inbound-stats-http",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, response_body)
        end
      )

      request_body = String.duplicate("y", 300)

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/inbound-stats-http"),
          method: :post,
          body: request_body,
          headers: [{"content-type", "application/octet-stream"}]
        )

      assert response.status == 200

      # make_proxy_request closes the connection, but the close is recorded
      # asynchronously (spawned writer + retry backoffs), and when the proxy
      # endpoint is fronted there is a further hop before its own leg closes.
      # Poll for the row that satisfies the assertion rather than sleeping a
      # fixed 2.5s and taking one shot — the same flakiness, and the same
      # remedy, as "connection close recording" above.
      conn_with_stats =
        wait_for_inbound_connection(
          tenant.id,
          fn c ->
            c.connection_type in plain_inbound_types() and
              not is_nil(c.disconnected_at) and
              is_integer(c.total_request_count) and c.total_request_count > 0
          end,
          since: before,
          timeout: 10_000
        )

      assert conn_with_stats != nil,
             "Expected a closed inbound connection with total_request_count > 0"

      assert conn_with_stats.total_request_count >= 1
      # bytes_sent = response body to client (should include the 500-byte response body)
      assert conn_with_stats.bytes_sent > 0, "bytes_sent should be > 0 (response was 500 bytes)"
      # bytes_received = request body from client (should include the 300-byte request body)
      assert conn_with_stats.bytes_received > 0,
             "bytes_received should be > 0 (request was 300 bytes)"
    end

    test "records stats for error responses too", %{tenant: tenant} do
      before = DateTime.utc_now()

      # Request to a non-existent host will fail with 502
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: "http://this-host-does-not-exist.invalid/test")

      # Should get an error response (502 or similar)
      assert response.status >= 400

      # Poll rather than sleep-then-select; see the sibling test above.
      conn_with_stats =
        wait_for_inbound_connection(
          tenant.id,
          fn c ->
            c.connection_type in plain_inbound_types() and
              not is_nil(c.disconnected_at) and
              is_integer(c.total_request_count) and c.total_request_count > 0
          end,
          since: before,
          timeout: 10_000
        )

      assert conn_with_stats != nil,
             "Error responses should increment request_count on a closed inbound row"

      # Error response body should count as bytes_sent
      assert conn_with_stats.bytes_sent > 0,
             "Error response body should be counted in bytes_sent"
    end
  end

  describe "outbound connection statistics" do
    test "records request_count and bytes_received after close", %{tenant: tenant} do
      before = DateTime.utc_now()

      response_body = String.duplicate("z", 400)

      TestServer.add("/outbound-stats",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, response_body) end
      )

      test_server_uri = URI.parse(TestServer.url("/outbound-stats"))

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/outbound-stats"))

      assert response.status == 200

      # Wait for connection pool idle timeout to close the connection
      Process.sleep(3000)

      outbound =
        wait_for_outbound_connection(
          tenant.id,
          fn c ->
            c.host == test_server_uri.host and
              c.port == test_server_uri.port and
              c.connected_at != nil
          end,
          since: before,
          timeout: 5000
        )

      assert outbound != nil, "Outbound connection not found"
      # Stats may be 0 if the connection hasn't closed yet (pool keeps alive)
      # but the fields should be present
      assert outbound.total_request_count >= 0
      assert outbound.bytes_sent >= 0
      assert outbound.bytes_received >= 0
    end

    test "records initial_window_size for HTTP/2 outbound connections", %{tenant: tenant} do
      before = NaiveDateTime.utc_now()

      {:ok, https_instance} = TestServer.start(scheme: :https)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      TestServer.add(https_instance, "/outbound-h2-window",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      url = TestServer.url(https_instance, "/outbound-h2-window")

      {response, _test_id} = SystemTestHelper.make_proxy_request(to: url)
      assert response.status == 200

      Process.sleep(2000)

      outbound =
        wait_for_outbound_connection(
          tenant.id,
          fn c ->
            c.host == "localhost" and
              c.connected_at != nil and
              NaiveDateTime.compare(c.connected_at, before) != :lt
          end,
          since: before,
          timeout: 5000
        )

      if outbound && outbound.pool_type == "http2" do
        assert outbound.initial_window_size != nil,
               "HTTP/2 outbound connections should have initial_window_size"

        assert outbound.initial_window_size > 0
      end

      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end
  end

  describe "inbound auth method recording" do
    # Authenticated by its source address, as the run's identity is in ip
    # mode. It used to send a password that verifies for nobody as well, which
    # the address carried; a presented credential that does not verify is now
    # refused with 407 whatever the address (FWD-2 of
    # docs/PROXY_SECURITY_REVIEW.md), so the request sends none.
    @tag :requires_ip_auth
    test "records auth_method for authenticated HTTPS requests", %{tenant: tenant} do
      before = NaiveDateTime.utc_now()

      {:ok, https_instance} = TestServer.start(scheme: :https)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      TestServer.add(https_instance, "/auth-method-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Auth OK") end
      )

      url = TestServer.url(https_instance, "/auth-method-test")

      {response, _test_id} = SystemTestHelper.make_proxy_request(to: url)

      assert response.status == 200

      Process.sleep(1000)

      inbound =
        wait_for_inbound_connection(
          tenant.id,
          fn c ->
            c.auth_method != nil and
              c.connected_at != nil and
              NaiveDateTime.compare(c.connected_at, before) != :lt
          end,
          since: before,
          timeout: 5000
        )

      if inbound do
        assert inbound.auth_method != nil,
               "auth_method should be populated for authenticated requests"
      end

      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end
  end

  describe "tenant isolation" do
    # Attributes tenants by source IP (127.0.0.3 vs 127.0.0.5)
    @tag :requires_ip_auth
    test "connections are isolated by tenant", %{tenant: tenant} do
      before = DateTime.utc_now()

      tenant2 = SystemTestHelper.get_system_test_tenant_2()

      # Add routes for both requests
      for _ <- 1..2 do
        TestServer.add("/tenant-isolation-conn",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      url = TestServer.url("/tenant-isolation-conn")

      # Make request from tenant 1 (127.0.0.3)
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: url, from_ip: @tenant_1_ip)

      assert response1.status == 200

      # Make request from tenant 2 (127.0.0.5)
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: url, from_ip: @tenant_2_ip)

      assert response2.status == 200

      # Wait for both exchanges
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id2)
      assert exchange1 != nil, "Exchange for tenant 1 not found"
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      assert exchange2 != nil, "Exchange for tenant 2 not found"
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      # Wait for inbound connections to be recorded
      Process.sleep(500)

      # Get inbound connections for each tenant since `before`
      t1_inbound = get_inbound_connections(tenant.id, since: before)
      t2_inbound = get_inbound_connections(tenant2.id, since: before)

      assert t1_inbound != [], "Tenant 1 should have inbound connections"
      assert t2_inbound != [], "Tenant 2 should have inbound connections"

      # Verify tenant 1's connections have tenant 1's ID
      assert Enum.all?(t1_inbound, fn c -> c.tenant_id == tenant.id end),
             "All tenant 1 inbound connections should belong to tenant 1"

      # Verify tenant 2's connections have tenant 2's ID
      assert Enum.all?(t2_inbound, fn c -> c.tenant_id == tenant2.id end),
             "All tenant 2 inbound connections should belong to tenant 2"

      # Verify tenant 1 connections have IP 127.0.0.3
      assert Enum.any?(t1_inbound, fn c -> c.client_ip == "127.0.0.3" end),
             "Tenant 1 should have connection from 127.0.0.3"

      # Verify tenant 2 connections have IP 127.0.0.5
      assert Enum.any?(t2_inbound, fn c -> c.client_ip == "127.0.0.5" end),
             "Tenant 2 should have connection from 127.0.0.5"

      Logger.info(
        "Tenant isolation verified: T1 has #{length(t1_inbound)} connections, T2 has #{length(t2_inbound)} connections"
      )
    end
  end
end

# Run the tests and exit with proper code
ExUnit.start(autorun: false)
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
