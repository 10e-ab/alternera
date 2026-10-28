# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.HTTP2PoolRecoveryTest do
  @moduledoc """
  System tests for HTTP/2 connection pool recovery after upstream server restarts.

  These tests verify that the proxy correctly cleans up dead HTTP/2 connection pools
  and creates new pools when upstream servers are restarted. This was a regression
  where dead pools lingered in the ETS registry, causing new requests to be routed
  to the dead pool instead of creating a fresh connection.

  Bug: When an HTTP/2 connection died (upstream shutdown, GOAWAY, TCP close),
  the pool process transitioned to :disconnected state instead of stopping.
  The lingering process caused pool_capacity_ratio to return {:alive, 0.0},
  making it appear as the "best" (least loaded) pool for new requests.

  Fix: Dead pools now stop immediately via {:stop, :normal}, triggering
  terminate/3 which cleans up the ETS registry key. New pools are created
  on demand.

  Run with: ./system_test/run_system_test.sh system_test/http2_pool_recovery_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper

  # Fixed port for our h2c mock server — must be stable across restarts
  @h2c_port 19_876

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

    # Configure tenant for HTTP/2 outbound (h2c — cleartext HTTP/2)
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    Logger.info("Configured tenant for HTTP/2 outbound")

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    # Ensure no leftover server from a previous test
    stop_h2c_server()
    %{tenant: tenant}
  end

  describe "pool recovery after upstream restart" do
    test "requests succeed after upstream server restart on same port", %{tenant: _tenant} do
      # Phase 1: Start upstream and make requests to establish HTTP/2 pool
      {:ok, _pid} = start_h2c_server(@h2c_port)
      Logger.info("Started h2c server (phase 1) on port #{@h2c_port}")

      for i <- 1..5 do
        {response, _test_id} =
          SystemTestHelper.make_proxy_request(
            to: "http://localhost:#{@h2c_port}/hello?phase=1&i=#{i}"
          )

        assert response.status == 200,
               "Phase 1 request #{i} failed with status #{response.status}: #{response.body}"

        assert response.body =~ "hello"
      end

      Logger.info("Phase 1: 5 requests succeeded through proxy")

      # Phase 2: Stop upstream — this kills the HTTP/2 connection
      stop_h2c_server()
      # Wait for the proxy to detect the dead connection
      Process.sleep(500)
      Logger.info("Stopped h2c server, waited for pool cleanup")

      # Phase 3: Restart upstream on the SAME port
      {:ok, _pid} = start_h2c_server(@h2c_port)
      Logger.info("Started h2c server (phase 3) on port #{@h2c_port}")

      # Phase 4: Make requests — these should succeed with a new pool
      for i <- 1..5 do
        {response, _test_id} =
          SystemTestHelper.make_proxy_request(
            to: "http://localhost:#{@h2c_port}/hello?phase=3&i=#{i}"
          )

        assert response.status == 200,
               "Phase 3 request #{i} failed with status #{response.status}: #{response.body}. " <>
                 "This indicates the proxy is routing to a stale/dead HTTP/2 pool."
      end

      Logger.info("Phase 3: 5 requests succeeded after upstream restart")

      # Cleanup
      stop_h2c_server()
    end

    test "rapid upstream cycling — multiple restart cycles", %{tenant: _tenant} do
      for cycle <- 1..4 do
        # Start server
        {:ok, _pid} = start_h2c_server(@h2c_port)

        # Make requests
        for i <- 1..3 do
          {response, _test_id} =
            SystemTestHelper.make_proxy_request(
              to: "http://localhost:#{@h2c_port}/hello?cycle=#{cycle}&i=#{i}"
            )

          assert response.status == 200,
                 "Cycle #{cycle} request #{i} failed: #{response.status} #{response.body}"
        end

        Logger.info("Cycle #{cycle}: 3 requests succeeded")

        # Stop server
        stop_h2c_server()
        Process.sleep(300)
      end

      Logger.info("All 4 restart cycles completed successfully")
    end

    test "proxy returns error when upstream is down, then recovers", %{tenant: tenant} do
      # Phase 1: Establish connection
      {:ok, _pid} = start_h2c_server(@h2c_port)

      {response, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: "http://localhost:#{@h2c_port}/hello?phase=establish"
        )

      assert response.status == 200

      exchange1 =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1, timeout: 5000)

      assert exchange1 != nil

      # Phase 2: Stop upstream — requests should fail with 502
      stop_h2c_server()
      Process.sleep(300)

      {response, test_id2} =
        SystemTestHelper.make_proxy_request(to: "http://localhost:#{@h2c_port}/hello?phase=down")

      assert response.status in [502, 503],
             "Expected 502/503 when upstream is down, got #{response.status}"

      Logger.info("Correctly got #{response.status} when upstream is down")

      # Exchange may not be recorded for 502 failures (conditional)
      exchange2 =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2, timeout: 3000)

      if exchange2 != nil do
        assert exchange2.status_code in [502, 503]
      end

      # Phase 3: Restart upstream — requests should succeed again
      {:ok, _pid} = start_h2c_server(@h2c_port)

      {response, test_id3} =
        SystemTestHelper.make_proxy_request(
          to: "http://localhost:#{@h2c_port}/hello?phase=recovered"
        )

      assert response.status == 200,
             "Expected 200 after recovery, got #{response.status}: #{response.body}"

      Logger.info("Recovery successful — requests work after upstream restart")

      exchange3 =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id3, timeout: 5000)

      assert exchange3 != nil

      stop_h2c_server()
    end

    test "concurrent requests succeed after upstream restart", %{tenant: tenant} do
      # Phase 1: Establish pool
      {:ok, _pid} = start_h2c_server(@h2c_port)

      {response, test_id_warmup} =
        SystemTestHelper.make_proxy_request(
          to: "http://localhost:#{@h2c_port}/hello?phase=warmup"
        )

      assert response.status == 200

      exchange_warmup =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id_warmup, timeout: 5000)

      assert exchange_warmup != nil

      # Phase 2: Restart upstream
      stop_h2c_server()
      Process.sleep(300)
      {:ok, _pid} = start_h2c_server(@h2c_port)

      # Phase 3: Send concurrent requests after restart
      tasks =
        for i <- 1..10 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(
              to: "http://localhost:#{@h2c_port}/hello?concurrent=#{i}"
            )
          end)
        end

      results = Task.await_many(tasks, 10_000)

      successes =
        Enum.count(results, fn {response, _test_id} ->
          response.status == 200
        end)

      assert successes == 10,
             "Expected all 10 concurrent requests to succeed after restart, got #{successes}/10"

      Logger.info("All 10 concurrent requests succeeded after upstream restart")

      stop_h2c_server()
    end

    test "exchanges are recorded for requests before and after restart", %{tenant: tenant} do
      {:ok, _pid} = start_h2c_server(@h2c_port)

      # Request before restart
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: "http://localhost:#{@h2c_port}/hello?phase=before"
        )

      assert response1.status == 200

      # Restart upstream
      stop_h2c_server()
      Process.sleep(300)
      {:ok, _pid} = start_h2c_server(@h2c_port)

      # Request after restart
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: "http://localhost:#{@h2c_port}/hello?phase=after")

      assert response2.status == 200

      # Verify both exchanges are recorded (use longer timeout for bulk insert buffer)
      exchange1 =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1, timeout: 5000)

      assert exchange1 != nil, "Exchange before restart should be recorded"
      assert exchange1.status_code == 200

      exchange2 =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2, timeout: 5000)

      assert exchange2 != nil, "Exchange after restart should be recorded"
      assert exchange2.status_code == 200

      Logger.info("Both exchanges recorded — before: #{test_id1}, after: #{test_id2}")

      stop_h2c_server()
    end
  end

  # ---------------------------------------------------------------------------
  # h2c Mock Server — Bandit-based HTTP/2 cleartext server
  # ---------------------------------------------------------------------------

  defp start_h2c_server(port) do
    opts = [
      plug: __MODULE__.H2cRouter,
      port: port,
      scheme: :http,
      startup_log: false,
      thousand_island_options: [
        num_acceptors: 10,
        transport_options: [{:reuseaddr, true}]
      ],
      http_2_options: [
        default_local_settings: [max_concurrent_streams: 100]
      ]
    ]

    # Stop any existing server to avoid orphaned processes and port conflicts
    stop_h2c_server()

    case Bandit.start_link(opts) do
      {:ok, pid} ->
        Process.put(:h2c_test_server_pid, pid)
        {:ok, pid}

      {:error, reason} ->
        raise "Failed to start h2c server on port #{port}: #{inspect(reason)}"
    end
  end

  defp stop_h2c_server do
    case Process.get(:h2c_test_server_pid) do
      nil ->
        :ok

      pid ->
        if Process.alive?(pid) do
          try do
            Supervisor.stop(pid, :normal, 5000)
          catch
            :exit, _ -> :ok
          end
        end

        Process.delete(:h2c_test_server_pid)
        # Allow OS to release the port and proxy to detect the dead connection
        Process.sleep(100)
        :ok
    end
  end

  defmodule H2cRouter do
    @moduledoc false
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    get "/hello" do
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, "hello from h2c server")
    end

    post "/echo" do
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      conn
      |> put_resp_content_type("application/octet-stream")
      |> send_resp(200, body)
    end

    match _ do
      send_resp(conn, 404, "Not Found")
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
