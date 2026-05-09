# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.FlowControlInteropTest do
  @moduledoc """
  System tests for flow control interoperability between HTTP/1.1 and HTTP/2.

  HTTP/1.1 and HTTP/2 handle flow control differently:

  **HTTP/1.1:**
  - No explicit flow control (relies on TCP backpressure)
  - Chunked transfer encoding for streaming
  - Server controls pace via chunk sending

  **HTTP/2:**
  - Explicit flow control with WINDOW_UPDATE frames
  - Connection-level and stream-level windows
  - Initial window size: 65,535 bytes (default)
  - Receiver must send WINDOW_UPDATE to allow more data

  This test ensures the proxy correctly mediates between these models:
  - HTTP/1.1 chunked → HTTP/2 flow control
  - HTTP/2 flow control → HTTP/1.1 chunked
  - Large payloads don't deadlock
  - Backpressure is respected

  Run with: ./system_test/run_system_test.sh system_test/flow_control_interop_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  # Three describe blocks here use H2-only upstreams to exercise
  # HTTP/1 inbound → HTTP/2 outbound bridging. The streaming path
  # explicitly does not bridge protocols (FR-016: ALPN pinned to
  # http/1.1 on H1 codec; H2 codec is H2→H2). One body assertion
  # also asserts the recorded body is the decoded chunked plaintext,
  # which doesn't hold on byte-faithful capture (FR-007/FR-009).
  # Tests stay tagged until either bridging lands or they're rewritten
  # for streaming semantics.
  @moduletag :byte_faithful_incompatible
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.{ProtocolAssertion, SystemTestHelper}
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

  describe "Large payload streaming (HTTP/2 flow control)" do
    setup do
      # HTTP/2-only upstream
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: false],
            http_2_options: [enabled: true]
          ]
        }
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "1MB request body respects HTTP/2 flow control", %{tenant: tenant} do
      # 1MB payload - larger than default HTTP/2 window (65KB)
      large_body = String.duplicate("x", 1_000_000)

      TestServer.add("/large-upload",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          size = byte_size(body)

          Plug.Conn.send_resp(conn, 200, "Received: #{size} bytes")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/large-upload"),
          method: :post,
          body: large_body
        )

      assert response.status == 200
      assert response.body == "Received: 1000000 bytes"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 1_000_000
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      # Verify flow control was respected (no timeout, no error)
      Logger.info("""
      ✓ 1MB request body with HTTP/2 flow control
        Upload complete
        Flow control respected
      """)
    end

    test "1MB response body respects HTTP/2 flow control", %{tenant: tenant} do
      large_response = String.duplicate("y", 1_000_000)

      TestServer.add("/large-download",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, large_response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/large-download"))

      assert response.status == 200
      assert byte_size(response.body) == 1_000_000

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.response_body_size == 1_000_000
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      # Verify data integrity
      ProtocolAssertion.assert_body_integrity(
        large_response,
        response.body,
        checksum_type: :md5
      )

      Logger.info("""
      ✓ 1MB response body with HTTP/2 flow control
        Download complete
        Data integrity verified
      """)
    end

    test "10MB payload doesn't deadlock with flow control", %{tenant: tenant} do
      # Very large payload - tests that proxy doesn't deadlock on flow control
      chunk_size = 100_000
      chunk_count = 100
      chunk_data = String.duplicate("z", chunk_size)
      expected_size = chunk_size * chunk_count

      TestServer.add("/very-large-upload",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn, length: 20_000_000, read_timeout: 60_000)
          size = byte_size(body)

          Plug.Conn.send_resp(conn, 200, "Size: #{size}")
        end
      )

      # Create large body
      large_body = String.duplicate(chunk_data, chunk_count)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/very-large-upload"),
          method: :post,
          body: large_body
        )

      assert response.status == 200
      assert response.body == "Size: #{expected_size}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == expected_size

      Logger.info("""
      ✓ 10MB payload without deadlock
        Size: #{expected_size} bytes
        No flow control deadlock
      """)
    end
  end

  describe "Streaming with HTTP/1.1 chunked encoding" do
    setup do
      # HTTP/1.1-only upstream
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: true],
            http_2_options: [enabled: false]
          ]
        }
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "large chunked response from HTTP/1.1 upstream", %{tenant: tenant} do
      # Streaming response with multiple chunks
      chunk_size = 100_000
      chunk_count = 20
      chunk_data = String.duplicate("a", chunk_size)
      expected_size = chunk_size * chunk_count

      TestServer.add("/chunked-stream",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.send_chunked(conn, 200)

          Enum.reduce(1..chunk_count, conn, fn _i, conn ->
            {:ok, conn} = Plug.Conn.chunk(conn, chunk_data)
            conn
          end)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/chunked-stream"))

      assert response.status == 200
      assert byte_size(response.body) == expected_size

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.response_body_size == expected_size
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("""
      ✓ Large chunked HTTP/1.1 response
        Chunks: #{chunk_count}
        Total size: #{expected_size} bytes
      """)
    end

    test "large chunked request to HTTP/1.1 upstream", %{tenant: tenant} do
      large_body = String.duplicate("b", 500_000)

      TestServer.add("/chunked-upload",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Size: #{byte_size(body)}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/chunked-upload"),
          method: :post,
          body: large_body
        )

      assert response.status == 200
      assert response.body == "Size: 500000"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 500_000

      Logger.info("""
      ✓ Large chunked request to HTTP/1.1
        Size: 500KB
        Chunked encoding handled
      """)
    end
  end

  describe "Concurrent streaming requests" do
    setup do
      # Server supporting both protocols
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "concurrent large uploads don't interfere", %{tenant: tenant} do
      # Create unique routes for each concurrent upload
      for i <- 1..10 do
        TestServer.add("/concurrent-upload-#{i}",
          via: :post,
          to: fn conn ->
            read_all = fn read_all, conn, acc ->
              case Plug.Conn.read_body(conn) do
                {:ok, data, conn} -> {acc <> data, conn}
                {:more, data, conn} -> read_all.(read_all, conn, acc <> data)
              end
            end

            {body, conn} = read_all.(read_all, conn, "")
            # Small delay to ensure concurrency
            Process.sleep(10)
            Plug.Conn.send_resp(conn, 200, "Size: #{byte_size(body)}")
          end
        )
      end

      # Pre-generate URLs before spawning tasks (TestServer is process-local)
      urls = for i <- 1..10, do: TestServer.url("/concurrent-upload-#{i}")

      # Make concurrent uploads
      tasks =
        for {url, i} <- Enum.with_index(urls, 1) do
          Task.async(fn ->
            body = String.duplicate("#{i}", 100_000)

            SystemTestHelper.make_proxy_request(
              to: url,
              method: :post,
              body: body
            )
          end)
        end

      results = Task.await_many(tasks, 30_000)

      # All should succeed
      success_count =
        results
        |> Enum.count(fn {response, _test_id} -> response.status == 200 end)

      assert success_count == 10

      Logger.info("""
      ✓ Concurrent large uploads
        10 concurrent uploads
        Each 50KB
        All succeeded
      """)
    end

    test "concurrent large downloads don't interfere", %{tenant: tenant} do
      response_data = String.duplicate("download data\n", 10_000)

      # Create unique routes for each concurrent download
      for i <- 1..10 do
        TestServer.add("/concurrent-download-#{i}",
          via: :get,
          to: fn conn ->
            # Small delay
            Process.sleep(10)
            Plug.Conn.send_resp(conn, 200, response_data)
          end
        )
      end

      # Pre-generate URLs before spawning tasks (TestServer is process-local)
      urls = for i <- 1..10, do: TestServer.url("/concurrent-download-#{i}")

      # Make concurrent downloads
      tasks =
        for url <- urls do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: url)
          end)
        end

      results = Task.await_many(tasks, 30_000)

      # All should succeed with correct data
      for {response, _test_id} <- results do
        assert response.status == 200
        assert response.body == response_data
      end

      Logger.info("""
      ✓ Concurrent large downloads
        10 concurrent downloads
        Each ~140KB
        All succeeded with correct data
      """)
    end
  end

  describe "Backpressure handling" do
    setup do
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "slow client doesn't block other requests", %{tenant: tenant} do
      # Create a slow-consuming endpoint
      TestServer.add("/slow-response",
        via: :get,
        to: fn conn ->
          # Send response slowly
          conn = Plug.Conn.send_chunked(conn, 200)

          # Send data in chunks with delays
          Enum.reduce(1..5, conn, fn i, conn ->
            Process.sleep(100)
            {:ok, conn} = Plug.Conn.chunk(conn, "Chunk #{i}\n")
            conn
          end)
        end
      )

      # Create unique routes for each fast request
      for i <- 1..5 do
        TestServer.add("/fast-response-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "Fast")
          end
        )
      end

      # Capture URLs before spawning tasks
      slow_url = TestServer.url("/slow-response")

      # Start slow request
      slow_task =
        Task.async(fn ->
          SystemTestHelper.make_proxy_request(to: slow_url)
        end)

      # Make fast requests while slow request is in progress
      Process.sleep(50)

      for i <- 1..5 do
        {response, _test_id} =
          SystemTestHelper.make_proxy_request(to: TestServer.url("/fast-response-#{i}"))

        assert response.status == 200
        assert response.body == "Fast"
      end

      # Wait for slow request to complete
      {slow_response, _test_id} = Task.await(slow_task, 10_000)
      assert slow_response.status == 200

      Logger.info("""
      ✓ Slow client doesn't block other requests
        1 slow streaming response
        5 fast responses completed during slow response
      """)
    end
  end

  describe "Edge cases in flow control" do
    setup do
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "empty body doesn't cause flow control issues", %{tenant: tenant} do
      TestServer.add("/empty-body",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Size: #{byte_size(body)}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/empty-body"),
          method: :post,
          body: ""
        )

      assert response.status == 200
      assert response.body == "Size: 0"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 0

      Logger.info("✓ Empty body handled without flow control issues")
    end

    test "single byte body works correctly", %{tenant: tenant} do
      TestServer.add("/tiny-body",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Body: #{body}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/tiny-body"),
          method: :post,
          body: "x"
        )

      assert response.status == 200
      assert response.body == "Body: x"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 1

      Logger.info("✓ Single byte body handled correctly")
    end

    test "exactly window size body (65KB) works", %{tenant: tenant} do
      # HTTP/2 default initial window size is 65,535 bytes
      window_size_body = String.duplicate("w", 65_535)

      TestServer.add("/window-size-body",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Size: #{byte_size(body)}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/window-size-body"),
          method: :post,
          body: window_size_body
        )

      assert response.status == 200
      assert response.body == "Size: 65535"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 65_535

      Logger.info("✓ Exactly window-size body (65KB) handled correctly")
    end

    test "just over window size body (66KB) works", %{tenant: tenant} do
      # Slightly larger than window - requires WINDOW_UPDATE
      over_window_body = String.duplicate("v", 66_000)

      TestServer.add("/over-window-body",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Size: #{byte_size(body)}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/over-window-body"),
          method: :post,
          body: over_window_body
        )

      assert response.status == 200
      assert response.body == "Size: 66000"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 66_000

      Logger.info("✓ Over window-size body (66KB) required WINDOW_UPDATE")
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
