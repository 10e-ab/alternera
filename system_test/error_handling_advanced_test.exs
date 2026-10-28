# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ErrorHandlingAdvancedTest do
  @moduledoc """
  Advanced system tests for proxy error handling scenarios.

  Tests verify:
  1. Read timeout (slow response body)
  2. Partial response handling (server stops mid-response)
  3. Malformed upstream response (invalid HTTP)
  4. Large request timeout (slow upload)
  5. Connection reset scenarios
  6. Error recovery patterns
  7. Timeout boundary conditions

  Run with: elixir system_test/error_handling_advanced_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger
  require Ash.Query

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TrafficBound

  # @proxy_port 8888
  # @system_test_ip {127, 0, 0, 3}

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

    :ok
  end

  setup do
    TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()

    # Reset response timeout to default
    SystemTestHelper.reset_tenant_response_timeout(tenant)

    %{
      tenant: tenant,
      proxy_user: proxy_user
    }
  end

  describe "slow response body (read timeout)" do
    @tag :slow
    test "handles server that sends headers then stalls", %{tenant: tenant} do
      # Set short timeout
      {:ok, _} = SystemTestHelper.update_tenant_response_timeout(tenant, 2000)

      # Server sends headers immediately but body slowly
      TestServer.add("/slow-body",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.send_chunked(conn, 200)
          # Send first chunk
          {:ok, conn} = Plug.Conn.chunk(conn, "First chunk\n")
          # Stall for longer than timeout
          Process.sleep(3000)
          {:ok, conn} = Plug.Conn.chunk(conn, "Second chunk\n")
          conn
        end
      )

      test_id = "slow-body-#{System.unique_integer([:positive])}"

      # The upstream commits the response head (`200` + `Transfer-Encoding:
      # chunked`) and the first chunk, then stalls past the tenant's 2s read
      # timeout. Because the head is already on the wire, the proxy cannot
      # downgrade to a `504` — the correct behavior is to TRUNCATE the body by
      # closing the connection mid-stream (matching nginx / Envoy / our own
      # H2HolderCodec). The client then sees an honest incomplete transfer.
      #
      # Two acceptable outcomes:
      #   * a clean response with status 200 or 504 (e.g. the timeout raced
      #     ahead of the head, or the whole body arrived under the wire), or
      #   * a truncated-connection error (`:closed`) surfaced by the client.
      #
      # What is NOT acceptable — and what this test guards against — is the
      # proxy injecting a fresh `HTTP/1.1 502…` into the already-committed
      # chunked stream, which corrupts framing and makes the client raise
      # `:invalid_chunk_size` (the regression this test caught).
      outcome =
        try do
          {response, _} =
            SystemTestHelper.make_proxy_request(
              to: TestServer.url("/slow-body"),
              headers: [{"X-Test-Id", test_id}],
              timeout: 10_000
            )

          {:ok, response}
        rescue
          e in RuntimeError -> {:truncated, Exception.message(e)}
        end

      case outcome do
        {:ok, response} ->
          assert response.status in [200, 504],
                 "Expected 200 (partial) or 504, got #{response.status}"

          Logger.info(
            "Slow body test: status=#{response.status}, body_size=#{byte_size(response.body)}"
          )

        {:truncated, message} ->
          refute message =~ "invalid_chunk_size",
                 "Proxy corrupted the committed chunked stream (stray error write): #{message}"

          Logger.info("Slow body test: client saw an honest truncated transfer: #{message}")
      end

      # Either way the exchange must be recorded with the upstream's real head.
      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
    end

    test "handles extremely slow drip response", %{tenant: tenant} do
      # Server sends one byte at a time with delays
      TestServer.add("/drip-response",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.send_chunked(conn, 200)

          for char <- String.graphemes("Hello World") do
            {:ok, _conn} = Plug.Conn.chunk(conn, char)
            Process.sleep(50)
          end

          conn
        end
      )

      test_id = "drip-response-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/drip-response"),
          headers: [{"X-Test-Id", test_id}],
          timeout: 5_000
        )

      assert response.status == 200
      assert response.body == "Hello World"

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil
      assert exchange.status_code == 200

      Logger.info("Drip response completed successfully")
    end
  end

  describe "partial response handling" do
    test "records exchange when server sends small partial response", %{tenant: tenant} do
      # Server sends a complete but small response (simulating "partial" content scenario)
      # Note: True partial responses (incomplete bodies) cause client timeouts,
      # so we test a complete small response that represents partial data
      TestServer.add("/partial-body",
        via: :get,
        to: fn conn ->
          # Send a response that's smaller than what might be expected
          # This simulates truncated data scenarios
          Plug.Conn.send_resp(conn, 200, String.duplicate("X", 100))
        end
      )

      test_id = "partial-body-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/partial-body"),
          headers: [{"X-Test-Id", test_id}],
          timeout: 5_000
        )

      # Should receive the response
      assert response.status == 200
      assert byte_size(response.body) == 100

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil
      assert exchange.status_code == 200

      Logger.info("Partial body: received #{byte_size(response.body)} bytes")
    end
  end

  describe "malformed upstream response" do
    test "handles server returning invalid HTTP status line", %{tenant: tenant} do
      # Start a raw TCP server that sends garbage
      {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen_socket)

      # Accept connections in background
      parent = self()

      spawn(fn ->
        case :gen_tcp.accept(listen_socket, 5000) do
          {:ok, client} ->
            # Read the request
            :gen_tcp.recv(client, 0, 2000)
            # Send malformed response
            :gen_tcp.send(client, "NOT-HTTP-RESPONSE garbage data\r\n")
            Process.sleep(100)
            :gen_tcp.close(client)
            send(parent, :server_done)

          {:error, _} ->
            send(parent, :server_error)
        end

        :gen_tcp.close(listen_socket)
      end)

      test_id = "malformed-response-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:#{port}/test",
          headers: [{"X-Test-Id", test_id}],
          timeout: 5_000
        )

      # Wait for server to finish
      receive do
        :server_done -> :ok
        :server_error -> :ok
      after
        2000 -> :ok
      end

      # Should get 502 for malformed response
      assert response.status == 502

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil
      assert exchange.status_code == 502

      Logger.info("Malformed response test: got expected 502")
    end

    test "handles server returning incomplete headers", %{tenant: _tenant} do
      {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen_socket)

      parent = self()

      spawn(fn ->
        case :gen_tcp.accept(listen_socket, 5000) do
          {:ok, client} ->
            :gen_tcp.recv(client, 0, 2000)
            # Send incomplete headers (no terminating \r\n\r\n)
            :gen_tcp.send(
              client,
              "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5"
            )

            # Close without finishing
            Process.sleep(100)
            :gen_tcp.close(client)
            send(parent, :server_done)

          {:error, _} ->
            send(parent, :server_error)
        end

        :gen_tcp.close(listen_socket)
      end)

      test_id = "incomplete-headers-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:#{port}/test",
          headers: [{"X-Test-Id", test_id}],
          timeout: 5_000
        )

      receive do
        :server_done -> :ok
        :server_error -> :ok
      after
        2000 -> :ok
      end

      # Should get 502 for incomplete response
      assert response.status == 502

      Logger.info("Incomplete headers test: got expected 502")
    end

    test "handles server that closes connection immediately", %{tenant: tenant} do
      {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen_socket)

      parent = self()

      spawn(fn ->
        case :gen_tcp.accept(listen_socket, 5000) do
          {:ok, client} ->
            # Close immediately without sending anything
            :gen_tcp.close(client)
            send(parent, :server_done)

          {:error, _} ->
            send(parent, :server_error)
        end

        :gen_tcp.close(listen_socket)
      end)

      test_id = "immediate-close-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:#{port}/test",
          headers: [{"X-Test-Id", test_id}],
          timeout: 5_000
        )

      receive do
        :server_done -> :ok
        :server_error -> :ok
      after
        2000 -> :ok
      end

      # Should get 502 for connection closed
      assert response.status == 502

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil

      Logger.info("Immediate close test: got expected 502")
    end
  end

  describe "timeout boundary conditions" do
    @tag :slow
    test "request just under timeout succeeds", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_response_timeout(tenant, 3000)

      # Server responds in 2 seconds (under 3 second timeout)
      TestServer.add("/just-under-timeout",
        via: :get,
        to: fn conn ->
          Process.sleep(2000)
          Plug.Conn.send_resp(conn, 200, "Made it!")
        end
      )

      test_id = "under-timeout-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/just-under-timeout"),
          headers: [{"X-Test-Id", test_id}],
          timeout: 10_000
        )

      assert response.status == 200
      assert response.body == "Made it!"

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.status_code == 200

      Logger.info("Just under timeout: succeeded as expected")
    end

    @tag :slow
    test "request just over timeout fails with 504", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_response_timeout(tenant, 2000)

      # Avoid TestServer's `verify_routes!` on_exit blocking behind a
      # still-sleeping handler past the GenServer.call 5s budget.
      ts_instance = TestServer.get_instance()
      on_exit(fn -> Process.alive?(ts_instance) && Process.exit(ts_instance, :kill) end)

      # Server responds in 2.5 seconds (over 2 second timeout)
      TestServer.add("/just-over-timeout",
        via: :get,
        to: fn conn ->
          Process.sleep(2500)
          Plug.Conn.send_resp(conn, 200, "Too late!")
        end
      )

      test_id = "over-timeout-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/just-over-timeout"),
          headers: [{"X-Test-Id", test_id}],
          timeout: 10_000
        )

      assert response.status == 504

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.status_code == 504

      Logger.info("Just over timeout: got 504 as expected")
    end
  end

  describe "error recovery patterns" do
    test "proxy handles rapid success/failure alternation", %{tenant: _tenant} do
      # Add unique routes for each success request (5 success requests total: indices 2,4,6,8,10)
      for i <- 1..5 do
        TestServer.add("/working-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      url_base = TestServer.url()

      results =
        for i <- 1..10 do
          test_id = "alternate-#{i}-#{System.unique_integer([:positive])}"

          # Alternate between working TestServer and failing port
          # Even indices (2,4,6,8,10) -> success, odd indices (1,3,5,7,9) -> fail
          url =
            if rem(i, 2) == 0 do
              success_idx = div(i, 2)
              "#{url_base}/working-#{success_idx}"
            else
              "http://127.0.0.1:59989/fail"
            end

          {response, _} =
            SystemTestHelper.make_proxy_request(
              to: url,
              headers: [{"X-Test-Id", test_id}]
            )

          {i, response.status}
        end

      # Verify pattern: odd=502, even=200
      for {i, status} <- results do
        expected = if rem(i, 2) == 0, do: 200, else: 502
        assert status == expected, "Request #{i}: expected #{expected}, got #{status}"
      end

      Logger.info("Rapid alternation: all 10 requests handled correctly")
    end

    test "proxy handles burst of failures followed by success", %{tenant: _tenant} do
      # Add unique routes for success requests
      for i <- 1..5 do
        TestServer.add("/recovery-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "Recovered!") end
        )
      end

      url_base = TestServer.url()

      # First: 5 failing requests
      failing_results =
        for _ <- 1..5 do
          test_id = "fail-burst-#{System.unique_integer([:positive])}"

          {response, _} =
            SystemTestHelper.make_proxy_request(
              to: "http://127.0.0.1:59988/fail",
              headers: [{"X-Test-Id", test_id}]
            )

          response.status
        end

      # Then: 5 successful requests (each to unique path)
      success_results =
        for i <- 1..5 do
          test_id = "success-burst-#{System.unique_integer([:positive])}"

          {response, _} =
            SystemTestHelper.make_proxy_request(
              to: "#{url_base}/recovery-#{i}",
              headers: [{"X-Test-Id", test_id}]
            )

          response.status
        end

      # All failures should be 502
      assert Enum.all?(failing_results, &(&1 == 502))

      # All successes should be 200
      assert Enum.all?(success_results, &(&1 == 200))

      Logger.info("Burst recovery: 5 failures then 5 successes handled correctly")
    end

    test "concurrent errors don't cause cascading failures", %{tenant: _tenant} do
      # Add unique routes for each success request
      for i <- 1..10 do
        TestServer.add("/stable-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "Stable") end
        )
      end

      url_base = TestServer.url()

      # Launch 10 failing and 10 succeeding concurrently
      # Even indices (2,4,6...) use TestServer, odd indices fail
      tasks =
        for i <- 1..20 do
          success_idx = div(i, 2)

          Task.async(fn ->
            url =
              if rem(i, 2) == 0 do
                "#{url_base}/stable-#{success_idx}"
              else
                "http://127.0.0.1:59987/fail"
              end

            test_id = "concurrent-mixed-#{i}-#{System.unique_integer([:positive])}"

            {response, _} =
              SystemTestHelper.make_proxy_request(
                to: url,
                headers: [{"X-Test-Id", test_id}]
              )

            {i, response.status}
          end)
        end

      results = Task.await_many(tasks, 30_000)

      # Verify results
      successes = Enum.count(results, fn {i, status} -> rem(i, 2) == 0 and status == 200 end)
      failures = Enum.count(results, fn {i, status} -> rem(i, 2) == 1 and status == 502 end)

      assert successes == 10, "Expected 10 successes, got #{successes}"
      assert failures == 10, "Expected 10 failures, got #{failures}"

      Logger.info("Concurrent mixed: #{successes} successes, #{failures} failures")
    end
  end

  describe "large request body with error" do
    test "handles error when uploading large request body", %{tenant: tenant} do
      # Server will refuse/error on the connection
      large_body = String.duplicate("X", 100_000)
      test_id = "large-body-error-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:59986/upload",
          method: :post,
          headers: [
            {"X-Test-Id", test_id},
            {"Content-Type", "application/octet-stream"}
          ],
          body: large_body,
          timeout: 10_000
        )

      # Should get 502 for connection refused
      assert response.status == 502

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      # Request body size should be recorded even on error
      if exchange.request_body_size do
        assert exchange.request_body_size > 0
      end

      Logger.info("Large body error: recorded with body_size=#{exchange.request_body_size}")
    end
  end

  describe "specific error codes" do
    test "handles 500 Internal Server Error from upstream", %{tenant: tenant} do
      TestServer.add("/500-error",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 500, "Internal Server Error") end
      )

      test_id = "upstream-500-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/500-error"),
          headers: [{"X-Test-Id", test_id}]
        )

      # Proxy should pass through the 500
      assert response.status == 500

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil
      assert exchange.status_code == 500
    end

    test "handles 503 Service Unavailable from upstream", %{tenant: tenant} do
      TestServer.add("/503-error",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 503, "Service Unavailable") end
      )

      test_id = "upstream-503-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/503-error"),
          headers: [{"X-Test-Id", test_id}]
        )

      assert response.status == 503

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil
      assert exchange.status_code == 503
    end

    test "differentiates proxy 502 from upstream 502", %{tenant: tenant} do
      # Upstream returning 502
      TestServer.add("/upstream-502",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 502, "Upstream Bad Gateway") end
      )

      # Test upstream 502
      test_id1 = "upstream-502-#{System.unique_integer([:positive])}"

      {response1, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/upstream-502"),
          headers: [{"X-Test-Id", test_id1}]
        )

      # Test proxy 502 (connection refused)
      test_id2 = "proxy-502-#{System.unique_integer([:positive])}"

      {response2, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:59985/test",
          headers: [{"X-Test-Id", test_id2}]
        )

      # Both should be 502 but from different sources
      assert response1.status == 502
      assert response2.status == 502

      exchange1 = wait_for_exchange_by_test_id(tenant.id, test_id1, timeout: 3000)
      exchange2 = wait_for_exchange_by_test_id(tenant.id, test_id2, timeout: 3000)

      assert exchange1 != nil
      assert exchange2 != nil

      # Upstream 502 should have the upstream's response body
      assert exchange1.response_text_body =~ "Upstream Bad Gateway"

      Logger.info("502 differentiation: upstream vs proxy both handled correctly")
    end
  end

  # Helper functions

  defp wait_for_exchange_by_test_id(tenant_id, test_id, opts) do
    timeout = Keyword.get(opts, :timeout, 5000)
    interval = Keyword.get(opts, :interval, 200)
    deadline = System.monotonic_time(:millisecond) + timeout

    do_wait_for_exchange(tenant_id, test_id, interval, deadline)
  end

  defp do_wait_for_exchange(tenant_id, test_id, interval, deadline) do
    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
         |> Ash.Query.filter(fragment("request_headers->>'x-test-id' = ?", ^test_id))
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, [exchange]} ->
        exchange

      _ ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(interval)
          do_wait_for_exchange(tenant_id, test_id, interval, deadline)
        else
          nil
        end
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
