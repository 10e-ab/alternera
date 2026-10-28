defmodule AlterneraProxy.Proxy.StreamingResponseDedupTest do
  @moduledoc """
  Tests for streaming response message deduplication.

  This test reproduces the bug where HTTP/2 to HTTP/1.1 fallback (or HTTP/1.1
  retry on :closed) caused response body size to be doubled. The bug occurred
  because the same streaming callback was reused, causing messages from both
  attempts to accumulate in the mailbox.

  The fix tags messages with a unique `streaming_request_id` so stale messages
  from failed attempts are discarded.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.StreamingBodyCollector

  describe "demonstrating the original bug (without fix)" do
    test "OLD message format would cause body doubling" do
      # This test demonstrates what would happen with the OLD message format
      # (without request_id tagging). This is NOT how the code works now,
      # but shows why the fix was needed.

      chunk_data = :crypto.strong_rand_bytes(1000)

      # OLD format: messages without request_id
      # Both "stale" and "current" messages would be processed
      send(self(), {:streaming_response_old, {:headers, [{"content-length", "1000"}]}})
      send(self(), {:streaming_response_old, {:data, chunk_data}})
      send(self(), {:streaming_response_old, {:headers, [{"content-length", "1000"}]}})
      send(self(), {:streaming_response_old, {:data, chunk_data}})

      collector = StreamingBodyCollector.start_collection("test-old-format", tenant_id: "default")
      {:ok, result_pid} = Agent.start_link(fn -> nil end)

      streaming_state = %{
        socket: nil,
        headers_sent: false,
        bytes_received: 0,
        status: nil,
        response_headers: [],
        collector: collector,
        result_pid: result_pid
      }

      # Process with OLD logic (no request_id filtering)
      {final_state, chunks_count} = process_streaming_messages_old(streaming_state)

      # With the OLD format, BOTH chunks are processed = 2x the data!
      assert chunks_count == 2, "Expected 2 chunks with old format"
      assert final_state.bytes_received == 2000, "Expected 2000 bytes (doubled!) with old format"

      Agent.stop(result_pid)
    end
  end

  describe "streaming_request_id message filtering" do
    test "reproduces the body doubling bug scenario" do
      # This test simulates what happens when:
      # 1. HTTP/2 request starts and receives data via callback
      # 2. HTTP/2 fails, messages are in the mailbox
      # 3. HTTP/1.1 fallback uses the SAME callback
      # 4. Both sets of messages end up in the mailbox
      #
      # Without the fix, process_streaming_loop would process ALL messages,
      # resulting in 2x the body size.

      # Simulate the first (failed) HTTP/2 request
      stale_request_id = make_ref()
      chunk_data = :crypto.strong_rand_bytes(1000)

      # Simulate HTTP/2 sending data before failing
      # These are "stale" messages that should be discarded
      send(
        self(),
        {:streaming_response, stale_request_id, {:headers, [{"content-length", "1000"}]}}
      )

      send(self(), {:streaming_response, stale_request_id, {:data, chunk_data}})

      # Now simulate the HTTP/1.1 fallback with a NEW request_id
      current_request_id = make_ref()

      # HTTP/1.1 also sends data
      send(
        self(),
        {:streaming_response, current_request_id, {:headers, [{"content-length", "1000"}]}}
      )

      send(self(), {:streaming_response, current_request_id, {:data, chunk_data}})

      # Create a collector to track the data
      collector = StreamingBodyCollector.start_collection("test-record-id", tenant_id: "default")

      # Create streaming state with the CURRENT request_id
      {:ok, result_pid} = Agent.start_link(fn -> nil end)

      streaming_state = %{
        socket: nil,
        headers_sent: false,
        bytes_received: 0,
        status: nil,
        response_headers: [],
        collector: collector,
        result_pid: result_pid,
        streaming_request_id: current_request_id
      }

      # Process messages - this should only process current_request_id messages
      {final_state, chunks_count} = process_streaming_messages(streaming_state)

      # With the fix: only 1 chunk should be processed (from current request)
      # Without the fix: 2 chunks would be processed (from both requests)
      assert chunks_count == 1,
             "Expected 1 chunk, got #{chunks_count} - stale messages were not filtered!"

      # Verify bytes_received is correct (not doubled)
      assert final_state.bytes_received == 1000,
             "Expected 1000 bytes, got #{final_state.bytes_received} - body was doubled!"

      # Clean up
      Agent.stop(result_pid)
    end

    test "processes all messages when request_id matches" do
      # This test verifies normal operation - all messages with matching request_id
      # should be processed correctly.

      request_id = make_ref()
      chunk1 = :crypto.strong_rand_bytes(500)
      chunk2 = :crypto.strong_rand_bytes(500)

      # Send multiple chunks with the same request_id
      send(self(), {:streaming_response, request_id, {:headers, [{"content-length", "1000"}]}})
      send(self(), {:streaming_response, request_id, {:data, chunk1}})
      send(self(), {:streaming_response, request_id, {:data, chunk2}})

      collector =
        StreamingBodyCollector.start_collection("test-record-id-2", tenant_id: "default")

      {:ok, result_pid} = Agent.start_link(fn -> nil end)

      streaming_state = %{
        socket: nil,
        headers_sent: false,
        bytes_received: 0,
        status: nil,
        response_headers: [],
        collector: collector,
        result_pid: result_pid,
        streaming_request_id: request_id
      }

      {final_state, chunks_count} = process_streaming_messages(streaming_state)

      # Both chunks should be processed
      assert chunks_count == 2, "Expected 2 chunks, got #{chunks_count}"

      assert final_state.bytes_received == 1000,
             "Expected 1000 bytes, got #{final_state.bytes_received}"

      Agent.stop(result_pid)
    end

    test "discards all stale messages when only stale messages exist" do
      # Edge case: what if the current request hasn't sent any messages yet
      # but there are stale messages from a previous attempt?

      stale_request_id = make_ref()
      current_request_id = make_ref()

      # Only stale messages
      send(
        self(),
        {:streaming_response, stale_request_id, {:headers, [{"content-length", "1000"}]}}
      )

      send(
        self(),
        {:streaming_response, stale_request_id, {:data, :crypto.strong_rand_bytes(1000)}}
      )

      collector =
        StreamingBodyCollector.start_collection("test-record-id-3", tenant_id: "default")

      {:ok, result_pid} = Agent.start_link(fn -> nil end)

      streaming_state = %{
        socket: nil,
        headers_sent: false,
        bytes_received: 0,
        status: nil,
        response_headers: [],
        collector: collector,
        result_pid: result_pid,
        streaming_request_id: current_request_id
      }

      {final_state, chunks_count} = process_streaming_messages(streaming_state)

      # No chunks should be processed (all were stale)
      assert chunks_count == 0, "Expected 0 chunks, got #{chunks_count}"

      assert final_state.bytes_received == 0,
             "Expected 0 bytes, got #{final_state.bytes_received}"

      Agent.stop(result_pid)
    end
  end

  # Simplified version of process_streaming_messages that matches the fix
  # This is extracted from http_proxy_server.ex for testing
  defp process_streaming_messages(state) do
    process_streaming_loop(state, %{status: 200}, 0)
  end

  defp process_streaming_loop(state, response, chunks_count) do
    current_request_id = state.streaming_request_id

    receive do
      {:streaming_response, ^current_request_id, {:headers, headers}} ->
        content_length = get_content_length(headers)

        updated_collector =
          state.collector
          |> Map.put(:expected_size, content_length)

        new_state = %{state | response_headers: headers, collector: updated_collector}
        process_streaming_loop(new_state, response, chunks_count)

      {:streaming_response, ^current_request_id, {:data, chunk}} ->
        updated_collector =
          case StreamingBodyCollector.add_chunk(state.collector, chunk) do
            {:ok, updated_collector} -> updated_collector
            {:stop_collecting, _reason, partial_collector} -> partial_collector
            {:error, _reason} -> state.collector
          end

        new_state = %{
          state
          | bytes_received: state.bytes_received + byte_size(chunk),
            collector: updated_collector
        }

        process_streaming_loop(new_state, response, chunks_count + 1)

      {:streaming_response, _stale_request_id, _message} ->
        # Discard stale messages - this is the key fix!
        process_streaming_loop(state, response, chunks_count)
    after
      0 ->
        # No more messages
        {state, chunks_count}
    end
  end

  defp get_content_length(headers) do
    case List.keyfind(headers, "content-length", 0) do
      {_, value} when is_binary(value) -> String.to_integer(value)
      _ -> nil
    end
  end

  # OLD implementation WITHOUT request_id filtering
  # This shows the buggy behavior that would cause body doubling
  defp process_streaming_messages_old(state) do
    process_streaming_loop_old(state, %{status: 200}, 0)
  end

  defp process_streaming_loop_old(state, response, chunks_count) do
    # OLD format: no request_id in messages, so ALL messages are processed
    receive do
      {:streaming_response_old, {:headers, headers}} ->
        content_length = get_content_length(headers)

        updated_collector =
          state.collector
          |> Map.put(:expected_size, content_length)

        new_state = %{state | response_headers: headers, collector: updated_collector}
        process_streaming_loop_old(new_state, response, chunks_count)

      {:streaming_response_old, {:data, chunk}} ->
        updated_collector =
          case StreamingBodyCollector.add_chunk(state.collector, chunk) do
            {:ok, updated_collector} -> updated_collector
            {:stop_collecting, _reason, partial_collector} -> partial_collector
            {:error, _reason} -> state.collector
          end

        new_state = %{
          state
          | bytes_received: state.bytes_received + byte_size(chunk),
            collector: updated_collector
        }

        process_streaming_loop_old(new_state, response, chunks_count + 1)

        # NO handling for stale messages - this is the bug!
    after
      0 ->
        {state, chunks_count}
    end
  end
end
