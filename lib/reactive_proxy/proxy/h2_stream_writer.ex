defmodule ReactiveProxy.Proxy.H2StreamWriter do
  @moduledoc """
  Per-stream writer process for HTTP/2 responses.

  Handles the complete lifecycle of writing a response to a client:
  - Receives status, headers, data from upstream callback
  - Writes HEADERS frame (via HPAXWriterAgent for HPACK encoding)
  - Writes DATA frames directly to socket
  - Manages response collector for recording
  - Reports final state on completion

  ## Architecture

  This replaces the ETS-based state coordination with a simple process:

  ```
  MintHttp2Pool callback → send(writer, msg) → Writer process → ssl.send()
  ```

  Benefits:
  - Callback is trivial: `fn msg -> send(writer, msg) end`
  - All state in one process (no ETS)
  - Natural cleanup when process exits
  - Easy to understand and maintain

  ## Backpressure

  The callback uses synchronous calls (blocking) for data chunks. This provides
  natural backpressure: if the client is slow, ssl.send() blocks, which blocks
  the callback, which blocks MintHttp2Pool briefly. This prevents unbounded
  mailbox growth while only blocking for the duration of one chunk write.
  """

  require Logger

  alias ReactiveProxy.Proxy.HPAXWriterAgent
  alias ReactiveProxy.StreamingBodyCollector

  @frame_type_data 0x00

  defstruct [
    :socket,
    :socket_type,
    :connection_id,
    :stream_id,
    :parent_pid,
    :tenant_id,
    :max_frame_size,
    :decompression_enabled,
    :process_start_time,
    status: nil,
    headers: nil,
    headers_written: false,
    collector: nil,
    bytes_sent: 0,
    write_error: nil,
    prepared_request: nil,
    request_start_time: nil
  ]

  @doc """
  Start a writer process for a stream.

  Returns `{:ok, pid}` on success.

  The writer should be started BEFORE making the upstream request,
  so the callback can immediately forward messages to it.
  """
  def start_link(opts) do
    parent_pid = Keyword.fetch!(opts, :parent_pid)
    connection_id = Keyword.fetch!(opts, :connection_id)
    stream_id = Keyword.fetch!(opts, :stream_id)
    socket = Keyword.fetch!(opts, :socket)
    socket_type = Keyword.fetch!(opts, :socket_type)
    tenant_id = Keyword.get(opts, :tenant_id)
    max_frame_size = Keyword.get(opts, :max_frame_size, 16_384)
    decompression_enabled = Keyword.get(opts, :decompression_enabled, true)
    process_start_time = Keyword.get(opts, :process_start_time)

    state = %__MODULE__{
      socket: socket,
      socket_type: socket_type,
      connection_id: connection_id,
      stream_id: stream_id,
      parent_pid: parent_pid,
      tenant_id: tenant_id,
      max_frame_size: max_frame_size,
      decompression_enabled: decompression_enabled,
      process_start_time: process_start_time
    }

    pid = spawn_link(fn -> loop(state) end)
    {:ok, pid}
  end

  @doc """
  Build a callback that forwards messages to the writer with backpressure.

  For data chunks, uses synchronous calls to block until the chunk is written.
  This provides backpressure: if the client is slow, the callback blocks,
  which briefly blocks MintHttp2Pool, preventing unbounded mailbox growth.

  Status and headers use async sends since they're small and infrequent.
  """
  def build_callback(writer_pid) do
    fn msg ->
      case msg do
        {:data, _chunk} ->
          # Synchronous call for data - blocks until chunk is written to socket
          # This provides backpressure to upstream
          sync_call(writer_pid, {:upstream, msg})

        _ ->
          # Async for status/headers/recording_info/done - small, infrequent
          send(writer_pid, {:upstream, msg})
      end

      :ok
    end
  end

  # Simple synchronous call with infinity timeout (blocked by ssl.send)
  defp sync_call(pid, msg) do
    ref = make_ref()
    send(pid, {:sync, {self(), ref}, msg})

    receive do
      {:reply, ^ref, result} -> result
    end
  end

  # Main loop - receives messages and processes them
  defp loop(state) do
    receive do
      # Synchronous call for data chunks (provides backpressure)
      {:sync, {caller, ref}, {:upstream, {:data, chunk}}} ->
        state = handle_data(state, chunk)
        send(caller, {:reply, ref, :ok})
        loop(state)

      # Async messages for everything else
      {:upstream, {:status, status}} ->
        loop(%{state | status: status})

      {:upstream, {:headers, headers}} ->
        state = handle_headers(state, headers)
        loop(state)

      {:upstream, {:recording_info, prepared_request, request_start_time}} ->
        loop(%{
          state
          | prepared_request: prepared_request,
            request_start_time: request_start_time
        })

      {:upstream, {:done, upstream_result}} ->
        handle_done(state, upstream_result)

      {:stop, reason} ->
        handle_stop(state, reason)

      {:get_state, from} ->
        send(from, {:writer_state, state})
        loop(state)
    end
  end

  # Handle headers - write HEADERS frame to client, initialize collector
  defp handle_headers(state, headers) do
    status = state.status || 200

    case write_headers_frame(state, status, headers) do
      {:ok, :written, max_frame_size} ->
        # Initialize collector for response body capture
        collector = init_collector(state, headers)

        %{
          state
          | headers: headers,
            headers_written: true,
            collector: collector,
            max_frame_size: max_frame_size
        }

      {:error, reason} ->
        Logger.error(
          "[H2StreamWriter] Headers write failed for #{state.connection_id}:#{state.stream_id}: #{inspect(reason)}"
        )

        %{state | write_error: reason}
    end
  end

  # Handle data chunk - write DATA frame to client
  defp handle_data(%{write_error: error} = state, _chunk) when error != nil do
    # Skip writing if we already had an error
    state
  end

  defp handle_data(%{headers_written: false} = state, _chunk) do
    # Headers not written yet - this shouldn't happen in HTTP/2
    Logger.warning(
      "[H2StreamWriter] Data received before headers for #{state.stream_id}, ignoring"
    )

    state
  end

  defp handle_data(state, chunk) do
    # Update collector (for recording)
    collector = update_collector(state.collector, chunk)

    # Write DATA frame(s) to client
    case write_data_frames(state, chunk) do
      :ok ->
        %{state | collector: collector, bytes_sent: state.bytes_sent + byte_size(chunk)}

      {:error, reason} ->
        Logger.error(
          "[H2StreamWriter] Data write failed for #{state.stream_id}: #{inspect(reason)}"
        )

        %{state | collector: collector, write_error: reason}
    end
  end

  # Handle completion - write END_STREAM, notify parent
  # If headers weren't sent via callback (HTTP/1.1 fallback), write the full response
  defp handle_done(state, upstream_result) do
    state =
      case {state.headers_written, upstream_result} do
        {false, {:ok, %Req.Response{} = response}} ->
          # HTTP/1.1 fallback case - callback wasn't called, write full response
          write_full_response(state, response)

        {true, _} ->
          # HTTP/2 streaming case - headers already written, just send END_STREAM
          if state.write_error == nil do
            write_end_stream(state)
          end

          state

        {false, {:error, _reason}} ->
          # Error before headers - nothing to write
          state
      end

    # Notify parent of completion with timing
    task_complete_time = System.monotonic_time(:microsecond)

    send(
      state.parent_pid,
      {:stream_writer_complete, state.stream_id, upstream_result, task_complete_time,
       build_result(state)}
    )
  end

  # Write a full response (for HTTP/1.1 fallback where streaming callback wasn't used)
  defp write_full_response(state, response) do
    headers = response_headers_to_list(response.headers)
    status = response.status

    case write_headers_frame(state, status, headers) do
      {:ok, :written, max_frame_size} ->
        # Initialize collector
        collector = init_collector(state, headers)

        body = response.body || ""
        body_binary = if is_binary(body), do: body, else: ""

        # Write body if present
        {collector, bytes_sent, write_error} =
          if byte_size(body_binary) > 0 do
            updated_collector = update_collector(collector, body_binary)

            case write_data_frames(%{state | max_frame_size: max_frame_size}, body_binary) do
              :ok ->
                {updated_collector, byte_size(body_binary), nil}

              {:error, reason} ->
                Logger.error("[H2StreamWriter] Data write failed: #{inspect(reason)}")
                {updated_collector, 0, reason}
            end
          else
            {collector, 0, nil}
          end

        # Write END_STREAM
        if write_error == nil do
          write_end_stream(%{state | max_frame_size: max_frame_size})
        end

        %{
          state
          | status: status,
            headers: headers,
            headers_written: true,
            collector: collector,
            bytes_sent: bytes_sent,
            write_error: write_error,
            max_frame_size: max_frame_size
        }

      {:error, reason} ->
        Logger.error(
          "[H2StreamWriter] Headers write failed for fallback response: #{inspect(reason)}"
        )

        %{state | write_error: reason}
    end
  end

  # Convert Req.Response headers map to list format
  defp response_headers_to_list(headers) when is_map(headers) do
    Enum.flat_map(headers, fn {key, values} ->
      case values do
        [single] -> [{key, single}]
        multiple when is_list(multiple) -> Enum.map(multiple, &{key, &1})
        single when is_binary(single) -> [{key, single}]
      end
    end)
  end

  defp response_headers_to_list(headers) when is_list(headers), do: headers

  # Handle stop (e.g., upstream error before completion)
  defp handle_stop(state, reason) do
    Logger.debug("[H2StreamWriter] Stopped: #{inspect(reason)}")
    send(state.parent_pid, {:stream_writer_stopped, state.stream_id, reason, build_result(state)})
  end

  # Build result to send to parent
  # Note: Uses field names matching :stream_complete_direct for compatibility
  defp build_result(state) do
    %{
      prepared_request: state.prepared_request,
      request_start_time: state.request_start_time,
      process_start_time: state.process_start_time,
      bytes_sent: state.bytes_sent,
      headers_written: state.headers_written,
      direct_write_error: state.write_error,
      tenant_id: state.tenant_id,
      response_collector: state.collector,
      response_headers: state.headers
    }
  end

  # Initialize response collector for body capture
  defp init_collector(state, headers) do
    record_id = Ecto.UUID.generate()
    content_type = get_header(headers, "content-type")
    content_encoding = get_header(headers, "content-encoding")

    StreamingBodyCollector.start_collection(record_id,
      content_type: content_type,
      content_encoding: content_encoding,
      tenant_id: state.tenant_id,
      decompression_enabled: state.decompression_enabled
    )
  end

  # Update collector with chunk (with early-exit optimization)
  defp update_collector(nil, _chunk), do: nil

  defp update_collector(collector, chunk) do
    if collector.truncated_at_inline_threshold do
      # Already stopped - just update wire size
      %{collector | original_size: collector.original_size + byte_size(chunk)}
    else
      case StreamingBodyCollector.add_chunk(collector, chunk) do
        {:ok, updated} -> updated
        {:stop_collecting, _reason, partial} -> partial
        {:error, _reason} -> collector
      end
    end
  end

  # Write HEADERS frame using HPAXWriterAgent
  defp write_headers_frame(state, status, headers) do
    HPAXWriterAgent.encode_and_write_headers(
      state.connection_id,
      state.stream_id,
      status,
      headers
    )
  end

  # Write DATA frames (may split into multiple frames based on max_frame_size)
  defp write_data_frames(state, chunk) do
    chunk_size = byte_size(chunk)

    if chunk_size <= state.max_frame_size do
      # Single frame
      frame = build_data_frame(state.stream_id, chunk, false)
      socket_send(state.socket, state.socket_type, frame)
    else
      # Multiple frames
      write_chunked_data(state, chunk, 0)
    end
  end

  defp write_chunked_data(state, data, offset) do
    remaining = byte_size(data) - offset

    if remaining <= state.max_frame_size do
      # Last chunk
      chunk = binary_part(data, offset, remaining)
      frame = build_data_frame(state.stream_id, chunk, false)
      socket_send(state.socket, state.socket_type, frame)
    else
      # Send one chunk and continue
      chunk = binary_part(data, offset, state.max_frame_size)
      frame = build_data_frame(state.stream_id, chunk, false)

      case socket_send(state.socket, state.socket_type, frame) do
        :ok -> write_chunked_data(state, data, offset + state.max_frame_size)
        error -> error
      end
    end
  end

  # Write END_STREAM frame
  defp write_end_stream(state) do
    frame = build_data_frame(state.stream_id, <<>>, true)
    socket_send(state.socket, state.socket_type, frame)
  end

  # Build HTTP/2 DATA frame
  defp build_data_frame(stream_id, payload, end_stream) do
    flags = if end_stream, do: 0x01, else: 0x00
    length = byte_size(payload)
    <<length::24, @frame_type_data::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  # Send to socket
  defp socket_send(socket, :ssl, data), do: :ssl.send(socket, data)
  defp socket_send(socket, :gen_tcp, data), do: :gen_tcp.send(socket, data)

  # Get header value from headers list
  defp get_header(headers, key) do
    lower_key = String.downcase(key)

    Enum.find_value(headers, fn
      {k, v} when is_binary(k) and is_binary(v) ->
        if String.downcase(k) == lower_key, do: v

      {k, [v | _]} when is_binary(k) and is_binary(v) ->
        if String.downcase(k) == lower_key, do: v

      _ ->
        nil
    end)
  end
end
