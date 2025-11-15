defmodule ReactiveProxy.Integration.Http2MultiplexingTest do
  use ReactiveProxy.IntegrationCase
  alias ReactiveProxy.Proxy.HttpClientV2

  @moduletag :integration
  @moduletag :http2

  describe "HTTP/2 multiplexing" do
    test "sends multiple concurrent requests over single connection" do
      # Arrange
      server_url = "https://http2.golang.org"
      paths = ["/reqinfo", "/clockstream", "/gophertiles", "/file/go.src.tar.gz"]

      # Act: Connect once and send multiple requests
      {:ok, conn} = HttpClientV2.connect(server_url, protocols: [:http2])

      tasks =
        Enum.map(paths, fn path ->
          Task.async(fn ->
            HttpClientV2.request(conn, :get, path, [], "")
          end)
        end)

      responses = Task.await_many(tasks, 10_000)

      # Assert: All requests should succeed over same connection
      assert length(responses) == length(paths)

      Enum.each(responses, fn {:ok, response} ->
        assert response.status in 200..299
      end)

      # Verify single connection was used
      {:ok, conn_stats} = HttpClientV2.get_connection_stats(conn)
      assert conn_stats.connection_count == 1
      assert conn_stats.stream_count == length(paths)
    end

    test "handles stream IDs correctly for concurrent requests" do
      # Arrange
      server_url = "https://httpbin.dev"
      request_count = 10

      # Act: Send concurrent requests
      {:ok, conn} = HttpClientV2.connect(server_url, protocols: [:http2])

      stream_ids =
        Enum.map(1..request_count, fn i ->
          {:ok, stream_id} =
            HttpClientV2.start_request(
              conn,
              :get,
              "/delay/#{rem(i, 3)}",
              [],
              ""
            )

          stream_id
        end)

      # Assert: Stream IDs should be unique and odd (client-initiated)
      assert length(Enum.uniq(stream_ids)) == request_count

      Enum.each(stream_ids, fn id ->
        # Client stream IDs are odd
        assert rem(id, 2) == 1
        assert id > 0
      end)
    end

    test "respects max concurrent streams setting" do
      # Arrange
      server_url = "https://http2.pro/api/v1"

      # Act: Connect and check server's max streams setting
      {:ok, conn} = HttpClientV2.connect(server_url, protocols: [:http2])
      {:ok, settings} = HttpClientV2.get_remote_settings(conn)
      max_streams = settings.max_concurrent_streams

      # Try to exceed max concurrent streams
      tasks =
        Enum.map(1..(max_streams + 5), fn _i ->
          Task.async(fn ->
            start_time = System.monotonic_time(:millisecond)
            result = HttpClientV2.request(conn, :get, "/delay/1", [], "")
            end_time = System.monotonic_time(:millisecond)
            {result, end_time - start_time}
          end)
        end)

      results = Task.await_many(tasks, 30_000)

      # Assert: All should succeed but some should be queued
      assert Enum.all?(results, fn {result, _time} ->
               match?({:ok, _}, result)
             end)

      # Some requests should have been delayed due to stream limit
      times = Enum.map(results, fn {_result, time} -> time end)
      assert Enum.max(times) > Enum.min(times) + 500
    end

    test "handles stream priority correctly" do
      # Arrange
      server_url = "https://http2.golang.org"

      # Act: Send requests with different priorities
      {:ok, conn} = HttpClientV2.connect(server_url, protocols: [:http2])

      high_priority_task =
        Task.async(fn ->
          HttpClientV2.request(conn, :get, "/", [], "",
            stream_priority: %{weight: 256, exclusive: true}
          )
        end)

      low_priority_tasks =
        Enum.map(1..5, fn _ ->
          Task.async(fn ->
            HttpClientV2.request(conn, :get, "/file/go.src.tar.gz", [], "",
              stream_priority: %{weight: 1, exclusive: false}
            )
          end)
        end)

      # Assert: High priority should complete
      {:ok, high_response} = Task.await(high_priority_task, 5_000)
      assert high_response.status == 200

      # Low priority should also complete but potentially slower
      low_responses = Task.await_many(low_priority_tasks, 30_000)
      assert Enum.all?(low_responses, fn {:ok, resp} -> resp.status == 200 end)
    end

    test "handles flow control windows per stream" do
      # Arrange
      server_url = "https://httpbin.dev"
      # 1MB
      large_body = String.duplicate("x", 1024 * 1024)

      # Act: Send multiple large requests concurrently
      {:ok, conn} = HttpClientV2.connect(server_url, protocols: [:http2])

      tasks =
        Enum.map(1..3, fn _i ->
          Task.async(fn ->
            HttpClientV2.request(
              conn,
              :post,
              "/post",
              [{"content-type", "text/plain"}],
              large_body
            )
          end)
        end)

      responses = Task.await_many(tasks, 30_000)

      # Assert: All should succeed with flow control
      assert Enum.all?(responses, fn {:ok, resp} ->
               resp.status == 200
             end)

      # Check window updates were handled
      {:ok, stats} = HttpClientV2.get_connection_stats(conn)
      assert stats.window_updates_sent > 0
      assert stats.window_updates_received > 0
    end

    test "reuses connection for subsequent requests" do
      # Arrange
      server_url = "https://http2.golang.org"

      # Act: Sequential requests on same connection
      {:ok, conn} = HttpClientV2.connect(server_url, protocols: [:http2])

      results =
        Enum.map(1..5, fn _i ->
          # Small delay between requests
          Process.sleep(100)
          HttpClientV2.request(conn, :get, "/", [], "")
        end)

      # Assert: All use the same connection
      assert Enum.all?(results, fn {:ok, resp} -> resp.status == 200 end)

      {:ok, final_stats} = HttpClientV2.get_connection_stats(conn)
      assert final_stats.connection_count == 1
      assert final_stats.stream_count == 5
      # First doesn't count as reuse
      assert final_stats.reused_count == 4
    end

    test "handles server push streams" do
      # Arrange: Server that supports push
      server_url = "https://http2.golang.org"

      # Act: Request resource that triggers push
      {:ok, conn} =
        HttpClientV2.connect(server_url,
          protocols: [:http2],
          accept_push: true
        )

      {:ok, response} = HttpClientV2.request(conn, :get, "/serverpush", [], "")

      # Wait for any push promises
      Process.sleep(500)
      {:ok, push_streams} = HttpClientV2.get_push_streams(conn)

      # Assert: Should handle push if server sends it
      assert response.status == 200
      # Push streams would have even IDs (server-initiated)
      Enum.each(push_streams, fn stream ->
        assert rem(stream.id, 2) == 0
        assert stream.promised_path != nil
      end)
    end
  end
end
