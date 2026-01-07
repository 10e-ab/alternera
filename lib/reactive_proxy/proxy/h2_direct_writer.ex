defmodule ReactiveProxy.Proxy.H2DirectWriter do
  @moduledoc """
  Handles direct frame writes from upstream callbacks to client socket,
  bypassing the HTTP/2 handler GenServer mailbox to reduce queue delays.

  ## Architecture

  Under high load, the HTTP/2 handler GenServer becomes a bottleneck because
  all streams' messages (status, headers, data, complete) queue in a single
  mailbox. With 4000 concurrent requests × 5+ messages each = 20,000+ messages
  competing for one GenServer, causing 12-131ms queue delays.

  This module enables direct frame writes for the entire response:

  1. HEADERS: Written directly via HPAXWriterAgent (lock-based HPACK encoding)
  2. DATA: Written directly to socket after HEADERS sent
  3. END_STREAM: Written directly as empty DATA frame with END_STREAM flag
  4. Only cleanup/recording goes through GenServer

  This reduces GenServer messages from 5+ per stream to 1 per stream (80%+ reduction).

  ## Concurrency Safety

  - HPACK encoding is serialized per connection via HPAXWriterAgent
  - `:ssl.send/2` and `:gen_tcp.send/2` are atomic for individual calls
  - HTTP/2 allows frames from different streams to interleave
  - Each frame is written in a single send call, ensuring frame integrity
  """

  require Logger

  alias ReactiveProxy.Proxy.HPAXWriterAgent

  @ets_table :h2_direct_stream_sockets
  @task_state_table :h2_direct_task_state
  @frame_type_data 0x00

  @doc """
  Initialize the ETS tables for socket and task state coordination.
  Called once at application startup.
  """
  def init do
    # Socket info table (existing)
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [
          :named_table,
          :public,
          :set,
          {:read_concurrency, true},
          {:write_concurrency, true}
        ])

      _tid ->
        :ok
    end

    # Task state table (new - for sharing state between Task and callback)
    case :ets.whereis(@task_state_table) do
      :undefined ->
        :ets.new(@task_state_table, [
          :named_table,
          :public,
          :set,
          {:read_concurrency, true},
          {:write_concurrency, true}
        ])

      _tid ->
        :ok
    end

    :ok
  end

  @doc """
  Initialize task state for a stream.
  Called by the Task before starting request processing.
  """
  def init_task_state(connection_id, stream_id, initial_state) do
    key = {connection_id, stream_id}
    :ets.insert(@task_state_table, {key, initial_state})
    :ok
  end

  @doc """
  Get task state for a stream.
  Returns nil if not found.
  """
  def get_task_state(connection_id, stream_id) do
    key = {connection_id, stream_id}

    case :ets.lookup(@task_state_table, key) do
      [{^key, state}] -> state
      [] -> nil
    end
  end

  @doc """
  Update task state for a stream.
  """
  def update_task_state(connection_id, stream_id, updates) when is_map(updates) do
    key = {connection_id, stream_id}

    case :ets.lookup(@task_state_table, key) do
      [{^key, current_state}] ->
        new_state = Map.merge(current_state, updates)
        :ets.insert(@task_state_table, {key, new_state})
        {:ok, new_state}

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Delete task state for a stream (cleanup).
  """
  def delete_task_state(connection_id, stream_id) do
    key = {connection_id, stream_id}
    :ets.delete(@task_state_table, key)
    :ok
  end

  @doc """
  Register a stream for direct DATA writes after HEADERS have been sent.

  Called by the HTTP/2 handler GenServer after sending the HEADERS frame.
  """
  def enable_direct_streaming(connection_id, stream_id, socket, socket_type, max_frame_size) do
    key = {connection_id, stream_id}

    :ets.insert(
      @ets_table,
      {key,
       %{
         socket: socket,
         socket_type: socket_type,
         max_frame_size: max_frame_size,
         enabled_at: System.monotonic_time(:microsecond)
       }}
    )

    Logger.debug("[H2DirectWriter] Enabled direct streaming for #{connection_id}:#{stream_id}")
    :ok
  end

  @doc """
  Disable direct streaming for a stream (called on stream completion).
  """
  def disable_direct_streaming(connection_id, stream_id) do
    key = {connection_id, stream_id}
    :ets.delete(@ets_table, key)
    :ok
  end

  @doc """
  Try to write DATA directly to socket if direct streaming is enabled.

  Returns:
  - {:ok, :direct} - Data was written directly to socket
  - {:ok, :queued} - Direct streaming not enabled, caller should send to GenServer
  - {:error, reason} - Socket write failed
  """
  def try_direct_write(connection_id, stream_id, chunk) do
    key = {connection_id, stream_id}

    case :ets.lookup(@ets_table, key) do
      [{^key, %{socket: socket, socket_type: socket_type, max_frame_size: max_frame_size}}] ->
        write_start = System.monotonic_time(:microsecond)
        result = write_data_frames(socket, socket_type, stream_id, chunk, max_frame_size)
        write_duration = System.monotonic_time(:microsecond) - write_start

        :telemetry.execute(
          [:reactive_proxy, :hot_path, :h2_direct_write],
          %{duration: write_duration, chunk_size: byte_size(chunk)},
          %{stream_id: stream_id, protocol: :http2}
        )

        case result do
          :ok -> {:ok, :direct}
          {:error, reason} -> {:error, reason}
        end

      [] ->
        # Direct streaming not enabled yet, fall back to GenServer
        {:ok, :queued}
    end
  end

  @doc """
  Check if direct streaming is enabled for a stream.
  """
  def direct_streaming_enabled?(connection_id, stream_id) do
    key = {connection_id, stream_id}
    :ets.member(@ets_table, key)
  end

  # Write DATA frames directly to socket, respecting max_frame_size
  defp write_data_frames(socket, socket_type, stream_id, chunk, max_frame_size) do
    chunk_size = byte_size(chunk)

    if chunk_size <= max_frame_size do
      # Fits in a single frame
      frame = build_data_frame(stream_id, chunk, false)
      socket_send(socket, socket_type, frame)
    else
      # Split into multiple frames
      write_chunked_data(socket, socket_type, stream_id, chunk, max_frame_size, 0)
    end
  end

  defp write_chunked_data(socket, socket_type, stream_id, data, max_frame_size, offset) do
    remaining = byte_size(data) - offset

    if remaining <= max_frame_size do
      # Last chunk (no END_STREAM - that's sent by GenServer in stream_complete)
      chunk = binary_part(data, offset, remaining)
      frame = build_data_frame(stream_id, chunk, false)
      socket_send(socket, socket_type, frame)
    else
      # Send one chunk and continue
      chunk = binary_part(data, offset, max_frame_size)
      frame = build_data_frame(stream_id, chunk, false)

      case socket_send(socket, socket_type, frame) do
        :ok ->
          write_chunked_data(
            socket,
            socket_type,
            stream_id,
            data,
            max_frame_size,
            offset + max_frame_size
          )

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # Build a DATA frame (flags: 0x00 = no END_STREAM, 0x01 = END_STREAM)
  defp build_data_frame(stream_id, payload, end_stream) do
    flags = if end_stream, do: 0x01, else: 0x00
    length = byte_size(payload)
    <<length::24, @frame_type_data::8, flags::8, stream_id::32, payload::binary>>
  end

  @doc """
  Write HEADERS frame directly using HPAXWriterAgent and enable direct DATA streaming.

  This is the entry point for per-stream direct writes. It:
  1. Encodes headers via HPAXWriterAgent (blocks for lock, ~1-5ms)
  2. Writes HEADERS frame to socket
  3. Enables direct DATA streaming for subsequent chunks

  Returns:
  - {:ok, :written} - Headers written, direct streaming enabled
  - {:error, reason} - HPACK encoding or socket write failed
  """
  def write_headers_direct(connection_id, stream_id, status, headers, socket, socket_type) do
    case HPAXWriterAgent.encode_and_write_headers(connection_id, stream_id, status, headers) do
      {:ok, :written, max_frame_size} ->
        # Enable direct DATA streaming now that HEADERS are sent
        enable_direct_streaming(connection_id, stream_id, socket, socket_type, max_frame_size)
        {:ok, :written}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Write END_STREAM flag to complete the response.

  Writes an empty DATA frame with the END_STREAM flag set.
  Called by the per-stream task after all DATA has been sent.

  Returns:
  - :ok - END_STREAM written successfully
  - {:error, reason} - Socket write failed
  - {:error, :not_enabled} - Direct streaming not enabled for this stream
  """
  def write_end_stream(connection_id, stream_id) do
    key = {connection_id, stream_id}

    case :ets.lookup(@ets_table, key) do
      [{^key, %{socket: socket, socket_type: socket_type}}] ->
        write_start = System.monotonic_time(:microsecond)

        # Empty DATA frame with END_STREAM flag
        frame = build_data_frame(stream_id, <<>>, true)
        result = socket_send(socket, socket_type, frame)

        write_duration = System.monotonic_time(:microsecond) - write_start

        :telemetry.execute(
          [:reactive_proxy, :hot_path, :h2_direct_end_stream],
          %{duration: write_duration},
          %{stream_id: stream_id, protocol: :http2}
        )

        # Clean up ETS entry
        disable_direct_streaming(connection_id, stream_id)

        result

      [] ->
        {:error, :not_enabled}
    end
  end

  @doc """
  Write final DATA chunk with END_STREAM flag.

  Use this when you have a final chunk of data to send along with END_STREAM.
  More efficient than sending data + empty END_STREAM separately.

  Returns:
  - :ok - Final chunk and END_STREAM written successfully
  - {:error, reason} - Socket write failed
  - {:error, :not_enabled} - Direct streaming not enabled for this stream
  """
  def write_final_chunk_with_end_stream(connection_id, stream_id, chunk) do
    key = {connection_id, stream_id}

    case :ets.lookup(@ets_table, key) do
      [{^key, %{socket: socket, socket_type: socket_type, max_frame_size: max_frame_size}}] ->
        write_start = System.monotonic_time(:microsecond)

        result =
          if byte_size(chunk) <= max_frame_size do
            # Fits in single frame with END_STREAM
            frame = build_data_frame(stream_id, chunk, true)
            socket_send(socket, socket_type, frame)
          else
            # Need to split: send all but last chunk normally, last chunk with END_STREAM
            write_chunked_data_with_end_stream(
              socket,
              socket_type,
              stream_id,
              chunk,
              max_frame_size
            )
          end

        write_duration = System.monotonic_time(:microsecond) - write_start

        :telemetry.execute(
          [:reactive_proxy, :hot_path, :h2_direct_final_chunk],
          %{duration: write_duration, chunk_size: byte_size(chunk)},
          %{stream_id: stream_id, protocol: :http2}
        )

        # Clean up ETS entry
        disable_direct_streaming(connection_id, stream_id)

        result

      [] ->
        {:error, :not_enabled}
    end
  end

  # Write chunked data where the last frame has END_STREAM set
  defp write_chunked_data_with_end_stream(socket, socket_type, stream_id, data, max_frame_size) do
    total_size = byte_size(data)

    write_chunks_with_end_stream(
      socket,
      socket_type,
      stream_id,
      data,
      max_frame_size,
      0,
      total_size
    )
  end

  defp write_chunks_with_end_stream(
         socket,
         socket_type,
         stream_id,
         data,
         max_frame_size,
         offset,
         total_size
       ) do
    remaining = total_size - offset

    if remaining <= max_frame_size do
      # Last chunk - set END_STREAM
      chunk = binary_part(data, offset, remaining)
      frame = build_data_frame(stream_id, chunk, true)
      socket_send(socket, socket_type, frame)
    else
      # Not last chunk - no END_STREAM
      chunk = binary_part(data, offset, max_frame_size)
      frame = build_data_frame(stream_id, chunk, false)

      case socket_send(socket, socket_type, frame) do
        :ok ->
          write_chunks_with_end_stream(
            socket,
            socket_type,
            stream_id,
            data,
            max_frame_size,
            offset + max_frame_size,
            total_size
          )

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp socket_send(socket, :ssl, data) do
    :ssl.send(socket, data)
  end

  defp socket_send(socket, :gen_tcp, data) do
    :gen_tcp.send(socket, data)
  end
end
