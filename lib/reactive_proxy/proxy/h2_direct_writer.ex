defmodule ReactiveProxy.Proxy.H2DirectWriter do
  @moduledoc """
  Handles direct DATA frame writes from upstream callbacks to client socket,
  bypassing the HTTP/2 handler GenServer mailbox to reduce queue delays.

  ## Architecture

  Under high load, the HTTP/2 handler GenServer becomes a bottleneck because
  all streams' messages (status, headers, data, complete) queue in a single
  mailbox. With 3950 concurrent requests × 4+ messages each = 16,000+ messages
  competing for one GenServer.

  This module enables direct DATA frame writes:
  1. GenServer still handles HEADERS (requires HPACK encoding)
  2. After HEADERS, socket info is stored in ETS
  3. Upstream callbacks check ETS and write DATA directly to socket
  4. Only :stream_complete goes through GenServer for finalization

  ## Concurrency Safety

  - `:ssl.send/2` and `:gen_tcp.send/2` are atomic for individual calls
  - HTTP/2 allows DATA frames from different streams to interleave
  - Each DATA frame is written in a single send call, ensuring frame integrity
  """

  require Logger

  @ets_table :h2_direct_stream_sockets
  @frame_type_data 0x00

  @doc """
  Initialize the ETS table for socket coordination.
  Called once at application startup.
  """
  def init do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [
          :named_table,
          :public,
          :set,
          {:read_concurrency, true},
          {:write_concurrency, true}
        ])

        :ok

      _tid ->
        :ok
    end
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

  defp socket_send(socket, :ssl, data) do
    :ssl.send(socket, data)
  end

  defp socket_send(socket, :gen_tcp, data) do
    :gen_tcp.send(socket, data)
  end
end
