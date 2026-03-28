defmodule ReactiveProxy.Proxy.HPAXWriterAgent do
  @moduledoc """
  Per-connection agent that manages HPACK encoding state and provides
  lock-based access for direct HEADERS frame writes.

  ## Problem

  The HTTP/2 handler GenServer becomes a bottleneck under high load because
  all streams' messages queue in a single mailbox. With 4000 concurrent streams,
  queue delays can reach 12-131ms.

  ## Solution

  This agent provides lock-based HPACK encoding that allows per-stream tasks
  to encode and write HEADERS frames directly to the socket, bypassing the
  GenServer mailbox entirely.

  The Agent lock is held only for HPACK encoding (~microseconds), not for
  socket writes. Socket writes happen outside the lock, allowing concurrent
  writes across streams. This reduces lock contention by ~400x compared to
  holding the lock for both encode + socket write (~44ms).

  ## Concurrency Safety

  - HPACK encoding is serialized per connection via Agent get_and_update
  - All response headers use :no_store to avoid HPACK dynamic table updates
  - This ensures frames can be sent out of encoding order without HPACK desync
  - Socket writes happen outside the lock - serialized by :ssl/:gen_tcp process
  - HTTP/2 allows interleaving frames from different streams (RFC 7540 §5.1)
  - Socket/socket_type are immutable after Agent creation
  """

  use Agent
  require Logger

  @frame_type_headers 0x01

  # Registry for looking up agents by connection_id
  @registry ReactiveProxy.HPAXWriterRegistry

  @doc """
  Start the registry for HPAX writer agents.
  Called once at application startup.
  """
  def start_registry do
    case Registry.start_link(keys: :unique, name: @registry) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
    end
  end

  @doc """
  Start a new HPAX writer agent for a connection.
  """
  def start_link(connection_id, initial_hpack_state, socket, socket_type, max_frame_size) do
    initial_state = %{
      connection_id: connection_id,
      hpack_state: initial_hpack_state,
      socket: socket,
      socket_type: socket_type,
      max_frame_size: max_frame_size,
      streams_written: 0
    }

    Agent.start_link(fn -> initial_state end, name: via_tuple(connection_id))
  end

  @doc """
  Stop the HPAX writer agent for a connection.
  """
  def stop(connection_id) do
    case lookup(connection_id) do
      {:ok, pid} ->
        Agent.stop(pid)
        :ok

      :error ->
        :ok
    end
  end

  @doc """
  Check if an agent exists for the given connection.
  """
  def exists?(connection_id) do
    case Registry.lookup(@registry, connection_id) do
      [{_pid, _}] -> true
      [] -> false
    end
  end

  @doc """
  Encode headers using HPACK and write HEADERS frame directly to socket.

  The Agent lock is held only during HPACK encoding (~microseconds).
  The socket write happens outside the lock, allowing concurrent writes
  across streams on the same connection.

  Returns:
  - {:ok, :written, max_frame_size} - Headers frame was written successfully
  - {:error, reason} - Socket write failed
  - {:error, :agent_not_found} - Agent not found for connection
  """
  def encode_and_write_headers(connection_id, stream_id, status, headers, opts \\ []) do
    case lookup(connection_id) do
      {:ok, pid} ->
        do_encode_and_write(pid, stream_id, status, headers, opts)

      :error ->
        {:error, :agent_not_found}
    end
  end

  defp do_encode_and_write(pid, stream_id, status, headers, opts) do
    encode_start = System.monotonic_time(:microsecond)

    # Agent lock held ONLY for HPACK encoding (~microseconds)
    # Socket write happens outside the lock for concurrent stream writes
    {frame, socket, socket_type, max_frame_size} =
      Agent.get_and_update(pid, fn state ->
        # Build response headers with :status pseudo-header first
        # Use :no_store to avoid HPACK dynamic table updates.
        # Since socket writes happen outside the Agent lock, frames may arrive
        # out of encoding order. With :no_store, no dynamic table entries are
        # created, so frame ordering doesn't affect HPACK decoding correctness.
        # Static table entries (e.g. :status 200) still use indexed encoding.
        response_headers =
          [{:no_store, ":status", to_string(status)} | filter_and_format_headers(headers)]

        # Encode headers using HPACK (must be serialized per RFC 7541)
        {encoded_headers, new_hpack_state} =
          HPAX.encode(response_headers, state.hpack_state)

        # Build HEADERS frame with END_HEADERS flag (0x04)
        # No END_STREAM - data will follow
        frame = build_headers_frame(stream_id, encoded_headers)

        new_state = %{
          state
          | hpack_state: new_hpack_state,
            streams_written: state.streams_written + 1
        }

        # Return frame + socket info; don't write inside the lock
        {{frame, state.socket, state.socket_type, state.max_frame_size}, new_state}
      end)

    encode_duration = System.monotonic_time(:microsecond) - encode_start

    # Write outside the lock - concurrent across streams
    write_result = socket_send(socket, socket_type, frame)

    total_duration = System.monotonic_time(:microsecond) - encode_start

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :hpax_direct_headers],
      %{duration: total_duration, encode_duration: encode_duration},
      %{stream_id: stream_id, status: status, tenant_id: Keyword.get(opts, :tenant_id)}
    )

    case write_result do
      :ok ->
        {:ok, :written, max_frame_size}

      {:error, reason} ->
        Logger.error(
          "[HPAXWriterAgent] Socket write failed for stream #{stream_id}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  @doc """
  Get current stats for the agent.
  """
  def get_stats(connection_id) do
    case lookup(connection_id) do
      {:ok, pid} ->
        Agent.get(pid, fn state ->
          %{
            connection_id: state.connection_id,
            streams_written: state.streams_written
          }
        end)

      :error ->
        nil
    end
  end

  # Filter out hop-by-hop headers and format for HPACK
  defp filter_and_format_headers(headers) do
    headers
    |> Enum.reject(fn {key, _value} ->
      String.downcase(to_string(key)) in [
        "transfer-encoding",
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "trailer",
        "upgrade",
        "proxy-connection"
      ]
    end)
    |> Enum.map(fn {key, value} ->
      {:no_store, String.downcase(to_string(key)), to_string(value)}
    end)
  end

  @doc """
  Encode and write a trailing HEADERS frame (trailers) for a stream.

  Trailers have no :status pseudo-header and the frame has both END_STREAM and END_HEADERS flags.
  """
  def encode_and_write_trailing_headers(connection_id, stream_id, trailers) do
    case lookup(connection_id) do
      {:ok, pid} -> do_encode_and_write_trailers(pid, stream_id, trailers)
      :error -> {:error, :agent_not_found}
    end
  end

  defp do_encode_and_write_trailers(pid, stream_id, trailers) do
    {frame, socket, socket_type} =
      Agent.get_and_update(pid, fn state ->
        trailer_headers =
          Enum.map(trailers, fn {k, v} ->
            {:no_store, String.downcase(to_string(k)), to_string(v)}
          end)

        {encoded, new_hpack_state} = HPAX.encode(trailer_headers, state.hpack_state)
        frame = build_trailing_headers_frame(stream_id, encoded)
        new_state = %{state | hpack_state: new_hpack_state}
        {{frame, state.socket, state.socket_type}, new_state}
      end)

    case socket_send(socket, socket_type, frame) do
      :ok ->
        {:ok, :written}

      {:error, reason} ->
        Logger.error(
          "[HPAXWriterAgent] Trailing headers write failed for stream #{stream_id}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  # Build HEADERS frame
  # Flags: 0x04 = END_HEADERS (no END_STREAM, data follows)
  defp build_headers_frame(stream_id, encoded_headers) do
    payload = IO.iodata_to_binary(encoded_headers)
    length = byte_size(payload)
    <<length::24, @frame_type_headers::8, 0x04::8, 0::1, stream_id::31, payload::binary>>
  end

  # Build trailing HEADERS frame
  # Flags: 0x05 = END_STREAM (0x01) | END_HEADERS (0x04)
  defp build_trailing_headers_frame(stream_id, encoded_headers) do
    payload = IO.iodata_to_binary(encoded_headers)
    length = byte_size(payload)
    <<length::24, @frame_type_headers::8, 0x05::8, 0::1, stream_id::31, payload::binary>>
  end

  defp socket_send(socket, :ssl, data) do
    :ssl.send(socket, data)
  end

  defp socket_send(socket, :gen_tcp, data) do
    :gen_tcp.send(socket, data)
  end

  defp via_tuple(connection_id) do
    {:via, Registry, {@registry, connection_id}}
  end

  defp lookup(connection_id) do
    case Registry.lookup(@registry, connection_id) do
      [{pid, _}] -> {:ok, pid}
      [] -> :error
    end
  end
end
