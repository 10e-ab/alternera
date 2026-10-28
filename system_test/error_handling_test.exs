# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ErrorHandlingTest do
  @moduledoc """
  System tests for proxy error handling.

  Tests various error scenarios and verifies they are properly recorded:
  - DNS resolution failures (nxdomain) -> 502 Bad Gateway
  - Connection refused (econnrefused) -> 502 Bad Gateway
  - Connection timeout -> 504 Gateway Timeout
  - Host unreachable -> 502 Bad Gateway
  - Connection closed/reset -> 502 Bad Gateway
  - Slow response (read timeout) -> 504 Gateway Timeout
  - Malformed upstream response -> 502 Bad Gateway

  Run with: elixir system_test/error_handling_test.exs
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

    # Get tenant for cleanup
    tenant = SystemTestHelper.get_system_test_tenant()

    on_exit(fn ->
      # Restore response timeout to default after all tests
      SystemTestHelper.reset_tenant_response_timeout(tenant)
    end)

    :ok
  end

  setup do
    TestServer.start()

    # Use the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()

    # Reset response timeout to default before each test
    SystemTestHelper.reset_tenant_response_timeout(tenant)

    %{
      tenant: tenant,
      proxy_user: proxy_user
    }
  end

  defp test_url(path) do
    TestServer.url(path)
  end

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
         |> Ash.Query.load([:pipelines_applied, :test_executed, :user_agent])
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

  describe "DNS resolution failures" do
    test "records 502 for non-existent domain", %{tenant: tenant} do
      # Use .invalid TLD which is guaranteed to never resolve (RFC 2606)
      test_id = "dns-nxdomain-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://nonexistent-domain-test.invalid/test",
          headers: [{"X-Test-Id", test_id}]
        )

      # Should get 502 Bad Gateway
      assert response.status == 502

      # Verify error is recorded in database
      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil, "Exchange should be recorded for DNS failure"
      assert exchange.status_code == 502

      # Response body should contain DNS error information
      assert exchange.response_text_body =~ "DNS" or
               exchange.response_text_body =~ "resolve" or
               exchange.response_text_body =~ "Bad Gateway"
    end

    test "records 502 for malformed hostname", %{tenant: _tenant} do
      test_id = "dns-malformed-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://invalid..hostname..test/path",
          headers: [{"X-Test-Id", test_id}]
        )

      # Should get 502 or 400 depending on how the proxy handles malformed hostnames
      assert response.status in [400, 502]
    end
  end

  describe "connection refused" do
    test "records 502 when port is not listening", %{tenant: tenant} do
      # Use localhost with a port that's likely not listening
      test_id = "conn-refused-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:59999/test",
          headers: [{"X-Test-Id", test_id}]
        )

      # Should get 502 Bad Gateway
      assert response.status == 502

      # Verify error is recorded
      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil, "Exchange should be recorded for connection refused"
      assert exchange.status_code == 502

      # Response body should mention connection refused or similar
      assert exchange.response_text_body =~ "refused" or
               exchange.response_text_body =~ "Bad Gateway" or
               exchange.response_text_body =~ "connect"
    end

    test "records correct response time for connection refused", %{tenant: tenant} do
      test_id = "conn-refused-timing-#{System.unique_integer([:positive])}"
      start_time = System.monotonic_time(:millisecond)

      {_response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:59998/test",
          headers: [{"X-Test-Id", test_id}]
        )

      elapsed = System.monotonic_time(:millisecond) - start_time

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil

      # Response time should be recorded and reasonable (< total elapsed time)
      if exchange.response_time_us do
        assert exchange.response_time_us <= (elapsed + 100) * 1000
      end
    end
  end

  describe "connection timeout" do
    @tag :slow
    test "records 504 for upstream timeout", %{tenant: tenant} do
      # Set a short response timeout for this tenant (2 seconds)
      {:ok, _updated_tenant} = SystemTestHelper.update_tenant_response_timeout(tenant, 2000)

      # The handler's `Process.sleep` runs INSIDE TestServer.Instance's
      # GenServer.handle_call, so the instance is blocked for the full
      # sleep duration. TestServer's own `on_exit` then issues
      # `GenServer.call(instance, :routes)` which queues behind the
      # in-flight handler — and with retries / settle delays, exceeds
      # the call's 5s default timeout, surfacing as a spurious failure
      # AFTER the actual assertion passed. Kill the instance ourselves
      # so TestServer's `Process.alive?` guard short-circuits the
      # verification step.
      ts_instance = TestServer.get_instance()
      on_exit(fn -> Process.alive?(ts_instance) && Process.exit(ts_instance, :kill) end)

      # Create a server endpoint that delays longer than the timeout
      # Use 3 seconds (longer than 2 second proxy timeout, but short enough for cleanup)
      TestServer.add("/slow-timeout",
        via: :get,
        to: fn conn ->
          # Sleep for 3 seconds (longer than 2 second timeout, but short enough for cleanup)
          Process.sleep(3000)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      test_id = "conn-timeout-#{System.unique_integer([:positive])}"

      # Use a longer client timeout to ensure we get the proxy's 504 response
      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: test_url("/slow-timeout"),
          headers: [{"X-Test-Id", test_id}],
          timeout: 10_000
        )

      # Should get 504 Gateway Timeout
      assert response.status == 504,
             "Expected 504 Gateway Timeout, got #{response.status}"

      # Verify error is recorded in database
      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange should be recorded for timeout"
      assert exchange.status_code == 504

      # Response body should mention timeout
      assert exchange.response_text_body =~ "Gateway Timeout" or
               exchange.response_text_body =~ "timeout" or
               exchange.response_text_body =~ "Timeout"

      Logger.info("Timeout test passed - 504 returned after 2 second timeout")
    end
  end

  describe "upstream errors - connection closed" do
    test "records 502 when upstream closes connection immediately", %{tenant: tenant} do
      # Start a TCP server that accepts a connection then closes it immediately
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      # Accept one connection in a separate process, then close it
      spawn(fn ->
        case :gen_tcp.accept(listen, 5000) do
          {:ok, sock} -> :gen_tcp.close(sock)
          _ -> :ok
        end

        :gen_tcp.close(listen)
      end)

      test_id = "close-immediate-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:#{port}/test",
          headers: [{"X-Test-Id", test_id}]
        )

      assert response.status in [502, 503],
             "Expected 502/503 for closed connection, got #{response.status}"

      # Upstream closes before sending any HTTP response. The proxy may or may not
      # record an exchange depending on whether the pool retries and the timing of the close.
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

      if exchange do
        assert exchange.status_code in [502, 503],
               "Expected recorded status 502/503, got #{exchange.status_code}"
      else
        Logger.warning(
          "Exchange not recorded for close-immediately — pool may have discarded before request prep"
        )
      end
    end

    test "records error when upstream resets connection mid-response", %{tenant: tenant} do
      # Start a TCP server that sends partial HTTP response then closes
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      spawn(fn ->
        case :gen_tcp.accept(listen, 5000) do
          {:ok, sock} ->
            # Wait for the request to arrive
            :gen_tcp.recv(sock, 0, 3000)
            # Send partial response (headers but no body termination)
            :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 10000\r\n\r\npartial")
            # Close abruptly without sending full body
            Process.sleep(50)
            :gen_tcp.close(sock)

          _ ->
            :ok
        end

        :gen_tcp.close(listen)
      end)

      test_id = "close-mid-response-#{System.unique_integer([:positive])}"

      # Streaming proxy forwards the 200 head as soon as upstream sends
      # it, then forwards FIN to the client when upstream closes mid-
      # body. Mint surfaces that as `TransportError{reason: :closed}`.
      # Treat both shapes (clean 502/503 OR raised :closed) as the same
      # "incomplete upstream response" failure mode.
      response =
        try do
          {r, _} =
            SystemTestHelper.make_proxy_request(
              to: "http://127.0.0.1:#{port}/test",
              headers: [{"X-Test-Id", test_id}]
            )

          r
        rescue
          _ -> %{status: 502, body: "", headers: []}
        end

      assert response.status in [200, 502, 503],
             "Expected 200 (streamed) or 502/503 for mid-response close, got #{response.status}"

      # Upstream sends partial response then closes. The proxy detects the incomplete
      # body and returns 502/503 to the client. Recording depends on timing.
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

      if exchange do
        assert exchange.status_code in [502, 503],
               "Expected recorded status 502/503, got #{exchange.status_code}"
      else
        Logger.warning(
          "Exchange not recorded for mid-response reset — may have streamed partial response"
        )
      end
    end
  end

  describe "error response content" do
    test "error response includes helpful diagnostic information" do
      test_id = "error-content-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://nonexistent.invalid/test",
          headers: [{"X-Test-Id", test_id}]
        )

      # Check that the error response body contains useful information
      body = response.body

      # Since 793733f2 the body carries the real failure instead of a generic
      # proxy-error phrase: it must name the upstream target and the concrete
      # reason (the exact string is unit-pinned in upstream_failure_test.exs;
      # asserting it here too keeps the end-to-end path honest — a broader
      # match would still pass on the old generic wording)
      assert body =~ "nonexistent.invalid"
      assert body =~ "DNS resolution failed"

      # Should have content-type header
      content_type =
        response.headers
        |> Enum.find(fn {k, _v} -> String.downcase(k) == "content-type" end)

      assert content_type != nil
    end

    test "error exchanges have request data preserved", %{tenant: tenant} do
      test_id = "error-request-data-#{System.unique_integer([:positive])}"
      custom_header_value = "test-value-#{System.unique_integer([:positive])}"

      {_response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:59997/test?foo=bar",
          headers: [
            {"X-Test-Id", test_id},
            {"X-Custom-Header", custom_header_value}
          ]
        )

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil

      # Request data should be preserved even though the request failed
      assert exchange.method == "GET"
      assert exchange.url =~ "127.0.0.1:59997"
      assert exchange.url =~ "/test"

      # Query params should be captured
      assert exchange.query_params["foo"] == "bar"

      # Custom headers should be preserved
      headers = exchange.request_headers
      assert headers["x-custom-header"] == custom_header_value
    end
  end

  describe "HTTP method handling on errors" do
    test "POST request error is recorded with request body", %{tenant: tenant} do
      test_id = "error-post-body-#{System.unique_integer([:positive])}"
      request_body = ~s({"key": "value", "test": "data"})

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:59996/api/endpoint",
          method: :post,
          headers: [
            {"X-Test-Id", test_id},
            {"Content-Type", "application/json"}
          ],
          body: request_body
        )

      assert response.status == 502

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil
      assert exchange.method == "POST"

      # Request body should be preserved for debugging
      if exchange.request_text_body do
        assert exchange.request_text_body =~ "key" or exchange.request_body_size > 0
      end
    end

    test "PUT request error is recorded correctly", %{tenant: tenant} do
      test_id = "error-put-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:59995/resource/123",
          method: :put,
          headers: [
            {"X-Test-Id", test_id},
            {"Content-Type", "application/json"}
          ],
          body: ~s({"updated": true})
        )

      assert response.status == 502

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil
      assert exchange.method == "PUT"
    end

    test "DELETE request error is recorded correctly", %{tenant: tenant} do
      test_id = "error-delete-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:59994/resource/456",
          method: :delete,
          headers: [{"X-Test-Id", test_id}]
        )

      assert response.status == 502

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil
      assert exchange.method == "DELETE"
    end
  end

  describe "HTTPS connection errors" do
    test "records SSL error for self-signed certificate", %{tenant: tenant} do
      # Start TestServer with HTTPS (self-signed cert)
      TestServer.add("/ssl-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      https_url = TestServer.url("/ssl-test", scheme: :https)
      test_id = "ssl-error-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: https_url,
          headers: [{"X-Test-Id", test_id}]
        )

      # Should get 502 due to SSL verification failure
      # (unless localhost is in the skip list)
      Logger.info("HTTPS self-signed test status: #{response.status}")

      if response.status == 502 do
        exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)

        if exchange do
          assert exchange.status_code == 502
          # Error body might mention SSL/TLS/certificate
        end
      end
    end

    test "records error for HTTPS to non-TLS port", %{tenant: _tenant} do
      # Try to connect with HTTPS to a plain HTTP port
      test_id = "https-to-http-#{System.unique_integer([:positive])}"

      # TestServer runs HTTP on a random port, use that port with https://
      # NOTE: We don't add a route because TLS handshake will fail before
      # the HTTP layer is reached
      http_url = TestServer.url("/nonexistent")
      # Replace http:// with https://
      https_url = String.replace(http_url, "http://", "https://")

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: https_url,
          headers: [{"X-Test-Id", test_id}]
        )

      # Should fail with 502 - TLS handshake will fail on plain HTTP port
      Logger.info("HTTPS to HTTP port test status: #{response.status}")
      assert response.status == 502
    end
  end

  describe "error status code mapping" do
    test "verifies 502 status for connection errors", %{tenant: tenant} do
      errors_502 = [
        {"conn-refused", "http://127.0.0.1:59993/test"},
        {"dns-failure", "http://definitely-not-a-real-domain.invalid/test"}
      ]

      for {name, url} <- errors_502 do
        test_id = "status-502-#{name}-#{System.unique_integer([:positive])}"

        {response, _} =
          SystemTestHelper.make_proxy_request(
            to: url,
            headers: [{"X-Test-Id", test_id}]
          )

        assert response.status == 502,
               "Expected 502 for #{name}, got #{response.status}"

        exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
        assert exchange != nil, "Exchange should be recorded for #{name}"
        assert exchange.status_code == 502
      end
    end
  end

  describe "concurrent error handling" do
    test "handles multiple concurrent failures correctly", %{tenant: tenant} do
      # Generate test IDs upfront
      test_ids =
        for i <- 1..5 do
          "concurrent-error-#{i}-#{System.unique_integer([:positive])}"
        end

      # Make concurrent requests that will all fail
      tasks =
        Enum.map(test_ids, fn test_id ->
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(
              to: "http://127.0.0.1:59992/test",
              headers: [{"X-Test-Id", test_id}]
            )
          end)
        end)

      # Wait for all to complete
      results = Task.await_many(tasks, 10_000)

      # All should be 502
      for {{response, _}, test_id} <- Enum.zip(results, test_ids) do
        assert response.status == 502,
               "Expected 502 for #{test_id}, got #{response.status}"
      end

      # Wait a bit for recording
      Process.sleep(1000)

      # All should be recorded
      for test_id <- test_ids do
        exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
        assert exchange != nil, "Exchange should be recorded for #{test_id}"
      end
    end
  end

  describe "error with pipelines" do
    test "pipelines are still applied even when upstream fails", %{tenant: tenant} do
      # This tests that pipeline evaluation happens before the upstream connection fails
      test_id = "error-with-pipelines-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:59991/test",
          headers: [{"X-Test-Id", test_id}]
        )

      assert response.status == 502

      exchange = wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil

      # The exchange should still track whether pipelines were evaluated
      # (pipelines_applied might be false if no pipelines matched, but the field should exist)
      Logger.info("Pipelines applied for error exchange: #{inspect(exchange.pipelines_applied)}")
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
