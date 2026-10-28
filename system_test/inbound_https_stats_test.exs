# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.InboundHttpsStatsTest do
  @moduledoc """
  System tests verifying that inbound HTTPS connection statistics
  (total_request_count, bytes_sent, bytes_received) are recorded correctly.

  This tests a known bug where the HTTPS/SSL request path does not
  accumulate connection stats like the plain HTTP path does.

  Run with: ./system_test/run_system_test.sh system_test/inbound_https_stats_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger
  import Ecto.Query

  @moduletag :system_test

  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Forward-proxy destination — honors PROXY_HOST for non-loopback targets (027)
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TestIdentity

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
    {:ok, https_instance} = TestServer.start(scheme: :https)

    tenant = SystemTestHelper.get_system_test_tenant()

    # Skip SSL verification for TestServer's self-signed cert
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    %{
      tenant: tenant,
      https_instance: https_instance
    }
  end

  describe "inbound HTTPS connection statistics" do
    test "records request_count and bytes for HTTPS requests", %{
      tenant: tenant,
      https_instance: https_instance
    } do
      before = DateTime.utc_now()

      response_body = String.duplicate("R", 500)
      request_body = String.duplicate("Q", 300)

      TestServer.add(https_instance, "/https-stats",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, response_body)
        end
      )

      url = TestServer.url(https_instance, "/https-stats")

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          method: :post,
          body: request_body,
          headers: [{"content-type", "application/octet-stream"}]
        )

      assert response.status == 200

      # Wait for async close recording after client disconnects
      Process.sleep(3000)

      closed =
        Repo.all(
          from(c in "inbound_connections",
            where:
              c.tenant_id == type(^tenant.id, :binary_id) and
                c.connection_type in ["https", "http2"] and
                c.connected_at >= ^before and
                not is_nil(c.disconnected_at),
            select: %{
              id: type(c.id, :binary_id),
              connection_type: c.connection_type,
              total_request_count: c.total_request_count,
              bytes_sent: c.bytes_sent,
              bytes_received: c.bytes_received
            },
            order_by: [desc: c.connected_at],
            limit: 10
          )
        )

      assert closed != [],
             "Expected at least one closed HTTPS inbound connection after #{before}"

      conn_with_stats = Enum.find(closed, fn c -> c.total_request_count > 0 end)

      assert conn_with_stats != nil,
             "Expected at least one HTTPS inbound connection with total_request_count > 0, got: #{inspect(closed)}"

      assert conn_with_stats.total_request_count >= 1

      assert conn_with_stats.bytes_sent > 0,
             "bytes_sent should be > 0 (response was #{byte_size(response_body)} bytes)"

      assert conn_with_stats.bytes_received > 0,
             "bytes_received should be > 0 (request was #{byte_size(request_body)} bytes)"
    end

    test "records stats for multiple HTTPS requests on same connection", %{
      tenant: tenant,
      https_instance: https_instance
    } do
      before = DateTime.utc_now()

      # Add multiple routes
      for i <- 1..3 do
        TestServer.add(https_instance, "/https-multi-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "Response #{i}")
          end
        )
      end

      base_url = TestServer.url(https_instance, "")
      uri = URI.parse(base_url)

      # Make 3 requests on the same keep-alive connection using raw Mint.
      # Identity-aware (027): source bind in ip mode, proxy-authorization
      # on the CONNECT (proxy_headers) in basic mode.
      proxy_transport_opts = TestIdentity.bind_opts(:primary)

      {:ok, conn} =
        Mint.HTTP.connect(:https, uri.host, uri.port,
          mode: :passive,
          proxy: {:http, @proxy_host, @proxy_port, [transport_opts: proxy_transport_opts]},
          proxy_headers: TestIdentity.proxy_auth_headers(:primary),
          transport_opts: [verify: :verify_none]
        )

      # Send 3 requests on the same connection
      conn =
        Enum.reduce(1..3, conn, fn i, conn ->
          {:ok, conn, ref} =
            Mint.HTTP.request(
              conn,
              "GET",
              "/https-multi-#{i}",
              [
                {"host", "#{uri.host}:#{uri.port}"},
                {"x-test-request-id", "multi-#{i}-#{System.unique_integer([:positive])}"}
              ],
              nil
            )

          result = receive_response(conn, ref)
          assert result.status == 200
          result.conn
        end)

      # Close connection
      Mint.HTTP.close(conn)

      # Wait for async close recording
      Process.sleep(3000)

      closed =
        Repo.all(
          from(c in "inbound_connections",
            where:
              c.tenant_id == type(^tenant.id, :binary_id) and
                c.connection_type in ["https", "http2"] and
                c.connected_at >= ^before and
                not is_nil(c.disconnected_at),
            select: %{
              id: type(c.id, :binary_id),
              connection_type: c.connection_type,
              total_request_count: c.total_request_count,
              bytes_sent: c.bytes_sent,
              bytes_received: c.bytes_received
            },
            order_by: [desc: c.connected_at],
            limit: 10
          )
        )

      assert closed != [],
             "Expected at least one closed HTTPS inbound connection"

      conn_with_stats = Enum.find(closed, fn c -> c.total_request_count >= 3 end)

      assert conn_with_stats != nil,
             "Expected an HTTPS inbound connection with total_request_count >= 3 (3 requests on keep-alive), got: #{inspect(closed)}"

      assert conn_with_stats.bytes_sent > 0, "bytes_sent should be > 0"
    end
  end

  # Helper to receive a full response from Mint in passive mode
  defp receive_response(conn, ref, acc \\ %{status: nil, headers: [], body: []}) do
    case Mint.HTTP.recv(conn, 0, 10_000) do
      {:ok, conn, responses} ->
        acc = process_responses(responses, ref, acc)

        if acc[:done] do
          Map.put(acc, :conn, conn)
        else
          receive_response(conn, ref, acc)
        end

      {:error, conn, reason, _responses} ->
        Logger.error("Error receiving response: #{inspect(reason)}")
        Map.put(acc, :conn, conn)
    end
  end

  defp process_responses([], _ref, acc), do: acc

  defp process_responses([{:status, ref, status} | rest], ref, acc) do
    process_responses(rest, ref, %{acc | status: status})
  end

  defp process_responses([{:headers, ref, headers} | rest], ref, acc) do
    process_responses(rest, ref, %{acc | headers: acc.headers ++ headers})
  end

  defp process_responses([{:data, ref, data} | rest], ref, acc) do
    process_responses(rest, ref, %{acc | body: [data | acc.body]})
  end

  defp process_responses([{:done, ref} | rest], ref, acc) do
    process_responses(rest, ref, Map.put(acc, :done, true))
  end

  defp process_responses([_other | rest], ref, acc) do
    process_responses(rest, ref, acc)
  end
end

# Run the tests and exit with proper code
ExUnit.start(autorun: false)
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
