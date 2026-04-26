# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ResponseBodySizeTest do
  @moduledoc """
  System tests for verifying response body size is recorded correctly.

  This test was created to reproduce an issue where large response bodies
  were being recorded with double their actual size (Content-Length header).
  The bug was observed with Maven downloads where ~40MB JAR files were
  recorded as ~80MB in the database.

  ## Root Cause (Fixed)

  The bug occurred when HTTP/2 requests fell back to HTTP/1.1 (or HTTP/1.1
  retries on :closed errors). The same streaming callback was reused, causing
  messages from both attempts to accumulate in the mailbox:

  1. HTTP/2 request starts, callback sends `{:streaming_response, data}` messages
  2. HTTP/2 fails (timeout, pool issue, etc.)
  3. Falls back to HTTP/1.1 with the SAME callback
  4. HTTP/1.1 also sends messages via the callback
  5. Both sets of messages drained = 2x the data

  ## Fix

  Messages are now tagged with a unique `streaming_request_id` (a ref) that is
  generated when the callback is created. The `process_streaming_loop` function
  only processes messages with matching request_id, discarding stale messages
  from failed retry/fallback attempts.

  See: `setup_response_streaming/4` and `process_streaming_loop/3` in
  `lib/reactive_proxy/proxy/http_proxy_server.ex`

  Run with: ./system_test/run_system_test.sh system_test/response_body_size_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  @moduletag :byte_faithful_incompatible
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  # Test various sizes to catch size-dependent bugs
  # The bug was observed with ~40MB files, so we test multiple sizes
  # Maximum file size for file storage: 20MB
  @test_sizes [
    # 100KB - small file
    100 * 1024,
    # 1MB - medium file
    1024 * 1024,
    # 5MB - larger file (approximate Maven dependency size)
    # This is the maximum size we can test with TestServer's 5-second dispatch timeout
    5 * 1024 * 1024
  ]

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

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    # Start TestServer for HTTP upstream
    TestServer.start(scheme: :http)

    # Get the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()

    # Enable file storage for localhost so we can capture large bodies
    {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
    Process.sleep(200)

    %{tenant: tenant}
  end

  describe "response body size recording" do
    for size <- @test_sizes do
      size_label =
        cond do
          size >= 1024 * 1024 -> "#{div(size, 1024 * 1024)}MB"
          size >= 1024 -> "#{div(size, 1024)}KB"
          true -> "#{size}B"
        end

      @tag timeout: 120_000
      test "records correct body size for #{size_label} response", %{tenant: tenant} do
        test_size = unquote(size)
        test_body = generate_test_body(test_size)
        actual_size = byte_size(test_body)

        # Sanity check our test body
        assert actual_size == test_size,
               "Test body size mismatch: expected #{test_size}, got #{actual_size}"

        path = "/response-size-#{test_size}"

        TestServer.add(path,
          via: :get,
          to: fn conn ->
            conn
            |> Plug.Conn.put_resp_header("content-type", "application/octet-stream")
            |> Plug.Conn.put_resp_header("content-length", Integer.to_string(actual_size))
            |> Plug.Conn.send_resp(200, test_body)
          end
        )

        test_id = "body-size-#{test_size}-#{System.unique_integer([:positive])}"

        {response, _} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url(path),
            headers: [{"x-test-request-id", test_id}]
          )

        assert response.status == 200

        # Verify the client received the correct body
        client_received_size = byte_size(response.body)

        assert client_received_size == actual_size,
               "Client received wrong body size: expected #{actual_size}, got #{client_received_size}"

        # Wait for exchange to be recorded
        exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 30_000)

        assert exchange != nil, "Exchange was not recorded"

        # Verify protocol fields are recorded

        # THE KEY ASSERTION: Recorded body size should match Content-Length
        # This is where the bug manifested - recorded size was double the actual
        assert exchange.response_body_size == actual_size,
               """
               BODY SIZE MISMATCH DETECTED!
               Content-Length header: #{actual_size} bytes
               Recorded body size: #{exchange.response_body_size} bytes
               Ratio: #{Float.round(exchange.response_body_size / actual_size, 2)}x

               This indicates the response body is being duplicated during proxy/recording.
               Expected ratio: 1.0x
               """

        # Also verify that if stored to file, the file size is correct
        if exchange.response_storage_type == :file and exchange.response_body_file_path do
          case File.stat(exchange.response_body_file_path) do
            {:ok, %{size: file_size}} ->
              assert file_size == actual_size,
                     "File size mismatch: expected #{actual_size}, got #{file_size}"

            {:error, reason} ->
              Logger.warning("Could not stat body file: #{inspect(reason)}")
          end
        end
      end
    end

    @tag timeout: 120_000
    test "records correct body size for chunked transfer encoding response", %{tenant: tenant} do
      # Generate a body that will be sent in chunks
      chunk_size = 64 * 1024
      num_chunks = 10
      chunks = for _ <- 1..num_chunks, do: generate_test_body(chunk_size)
      total_size = chunk_size * num_chunks

      TestServer.add("/chunked-size-test",
        via: :get,
        to: fn conn ->
          conn =
            conn
            |> Plug.Conn.put_resp_header("content-type", "application/octet-stream")
            |> Plug.Conn.send_chunked(200)

          Enum.reduce(chunks, conn, fn chunk, conn ->
            case Plug.Conn.chunk(conn, chunk) do
              {:ok, conn} -> conn
              {:error, _} -> conn
            end
          end)
        end
      )

      test_id = "body-chunked-size-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/chunked-size-test"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      # Client should receive correct total size
      client_received_size = byte_size(response.body)

      assert client_received_size == total_size,
             "Client received wrong body size for chunked: expected #{total_size}, got #{client_received_size}"

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 30_000)

      assert exchange != nil

      # Verify protocol fields are recorded

      # Recorded size should match total chunked body size
      assert exchange.response_body_size == total_size,
             """
             CHUNKED BODY SIZE MISMATCH!
             Expected (sum of chunks): #{total_size} bytes
             Recorded body size: #{exchange.response_body_size} bytes
             Ratio: #{Float.round(exchange.response_body_size / total_size, 2)}x
             """
    end

    @tag timeout: 120_000
    test "records correct body size when response has no Content-Length header", %{tenant: tenant} do
      # Some servers don't send Content-Length for dynamic responses
      test_body = generate_test_body(256 * 1024)
      actual_size = byte_size(test_body)

      TestServer.add("/no-content-length",
        via: :get,
        to: fn conn ->
          # Use send_chunked which doesn't set Content-Length
          conn =
            conn
            |> Plug.Conn.put_resp_header("content-type", "application/octet-stream")
            |> Plug.Conn.send_chunked(200)

          {:ok, conn} = Plug.Conn.chunk(conn, test_body)
          conn
        end
      )

      test_id = "body-no-cl-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/no-content-length"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 30_000)

      assert exchange != nil

      # Verify protocol fields are recorded

      # Even without Content-Length, recorded size should match actual bytes received
      assert exchange.response_body_size == actual_size,
             """
             BODY SIZE MISMATCH (no Content-Length)!
             Actual body size: #{actual_size} bytes
             Recorded body size: #{exchange.response_body_size} bytes
             """
    end
  end

  describe "request body size recording" do
    # Note: Request body tests use smaller sizes than response tests because
    # TestServer has a 5 second dispatch timeout that's too short for large
    # request bodies being proxied. The response body tests cover the larger sizes.
    @request_test_sizes [
      # 10KB - small file
      10 * 1024,
      # 64KB - mid-size request
      64 * 1024
    ]

    for size <- @request_test_sizes do
      size_label =
        cond do
          size >= 1024 * 1024 -> "#{div(size, 1024 * 1024)}MB"
          size >= 1024 -> "#{div(size, 1024)}KB"
          true -> "#{size}B"
        end

      @tag timeout: 120_000
      test "records correct body size for #{size_label} request", %{tenant: tenant} do
        test_size = unquote(size)
        test_body = generate_test_body(test_size)
        actual_size = byte_size(test_body)

        path = "/request-size-#{test_size}"

        TestServer.add(path,
          via: :post,
          to: fn conn ->
            {:ok, body, conn} = Plug.Conn.read_body(conn, read_timeout: 60_000)
            received_size = byte_size(body)

            conn
            |> Plug.Conn.put_resp_header("content-type", "application/json")
            |> Plug.Conn.send_resp(
              200,
              Jason.encode!(%{received_bytes: received_size})
            )
          end
        )

        test_id = "req-size-#{test_size}-#{System.unique_integer([:positive])}"

        {response, _} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url(path),
            method: :post,
            body: test_body,
            headers: [
              {"x-test-request-id", test_id},
              {"content-type", "application/octet-stream"},
              {"content-length", Integer.to_string(actual_size)}
            ]
          )

        assert response.status == 200

        # Verify the server received the correct size
        %{"received_bytes" => server_received} = Jason.decode!(response.body)

        assert server_received == actual_size,
               "Server received wrong body size: expected #{actual_size}, got #{server_received}"

        exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 30_000)

        assert exchange != nil

        # Verify protocol fields are recorded

        # Recorded request body size should match
        assert exchange.request_body_size == actual_size,
               """
               REQUEST BODY SIZE MISMATCH!
               Content-Length header: #{actual_size} bytes
               Recorded body size: #{exchange.request_body_size} bytes
               Ratio: #{Float.round(exchange.request_body_size / actual_size, 2)}x
               """
      end
    end
  end

  # Generate a test body of specified size with varied content
  # (not just repeated chars to catch compression issues)
  defp generate_test_body(size) do
    # Use a mix of random-looking data to avoid accidental compression
    :crypto.strong_rand_bytes(size)
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
