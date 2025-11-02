defmodule ReactiveProxy.Proxy.MintHttp2PoolStreamingTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.MintHttp2Pool

  @moduletag :integration

  describe "HTTP/2 response streaming" do
    setup do
      # Start a pool for testing
      pool_name = :"test_http2_pool_#{:erlang.unique_integer([:positive])}"

      {:ok, _pid} =
        start_supervised({MintHttp2Pool, name: pool_name})

      {:ok, pool: pool_name}
    end

    test "streams response with callback", %{pool: pool} do
      # Track what we receive via callback
      test_pid = self()

      callback = fn message ->
        send(test_pid, {:callback, message})
      end

      # Make request to a server that supports HTTP/2
      # Using httpbin.dev which supports HTTP/2
      {:ok, response} =
        MintHttp2Pool.request(
          pool,
          :https,
          "httpbin.dev",
          443,
          "/bytes/1024",
          "GET",
          [],
          "",
          response_callback: callback,
          timeout: 10_000
        )

      # Verify we got streaming metadata
      assert response.private.streaming == true
      assert response.private.bytes_received == 1024
      assert response.body == ""

      # Verify callback was called with status
      assert_received {:callback, {:status, 200}}

      # Verify callback was called with headers
      assert_received {:callback, {:headers, headers}}
      assert is_list(headers)

      # Verify callback was called with data
      # Should receive at least one data chunk
      assert_received {:callback, {:data, chunk}}
      assert is_binary(chunk)
      assert byte_size(chunk) > 0
    end

    test "buffered mode still works (backward compatibility)", %{pool: pool} do
      # Make request WITHOUT callback - should buffer response
      {:ok, response} =
        MintHttp2Pool.request(
          pool,
          :https,
          "httpbin.dev",
          443,
          "/bytes/1024",
          "GET",
          [],
          "",
          timeout: 10_000
        )

      # Verify buffered response
      assert byte_size(response.body) == 1024
      assert response.status == 200
      # Should not have streaming metadata
      refute Map.get(response.private, :streaming)
    end

    test "streams large response efficiently", %{pool: pool} do
      # Track all chunks
      agent = start_supervised!({Agent, fn -> [] end})

      callback = fn
        {:data, chunk} ->
          Agent.update(agent, fn chunks -> [byte_size(chunk) | chunks] end)

        _ ->
          :ok
      end

      # Request 100KB of data
      {:ok, response} =
        MintHttp2Pool.request(
          pool,
          :https,
          "httpbin.dev",
          443,
          "/bytes/102400",
          "GET",
          [],
          "",
          response_callback: callback,
          timeout: 30_000
        )

      # Verify total bytes received
      assert response.private.bytes_received == 102_400

      # Verify we got multiple chunks (should be chunked by server)
      chunks = Agent.get(agent, & &1)
      assert length(chunks) > 1

      # Verify total matches
      assert Enum.sum(chunks) == 102_400
    end

    test "handles errors during streaming", %{pool: pool} do
      callback = fn _message -> :ok end

      # Request from non-existent host should fail
      assert {:error, _reason} =
               MintHttp2Pool.request(
                 pool,
                 :https,
                 "this-host-does-not-exist-12345.com",
                 443,
                 "/",
                 "GET",
                 [],
                 "",
                 response_callback: callback,
                 timeout: 5_000
               )
    end
  end
end
