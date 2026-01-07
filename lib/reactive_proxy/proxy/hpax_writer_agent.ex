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

  The lock hold time is minimal (~1-5ms for encode + socket write), so even
  with 4000 concurrent streams, the serialization overhead is much lower than
  the GenServer queue delay.

  ## Concurrency Safety

  - HPACK encoding MUST be serialized per connection (dynamic table state)
  - Agent provides automatic serialization via get_and_update
  - Socket writes are atomic per frame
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

  This function blocks until the lock is acquired, headers are encoded,
  and the frame is written. Typical duration: 1-5ms.

  Returns:
  - {:ok, :written} - Headers frame was written successfully
  - {:error, reason} - Socket write failed
  - {:error, :not_found} - Agent not found for connection
  """
  def encode_and_write_headers(connection_id, stream_id, status, headers) do
    case lookup(connection_id) do
      {:ok, pid} ->
        do_encode_and_write(pid, stream_id, status, headers)

      :error ->
        {:error, :agent_not_found}
    end
  end

  defp do_encode_and_write(pid, stream_id, status, headers) do
    encode_start = System.monotonic_time(:microsecond)

    result =
      Agent.get_and_update(pid, fn state ->
        # Build response headers with :status pseudo-header first
        response_headers =
          [{:store, ":status", to_string(status)} | filter_and_format_headers(headers)]

        # Encode headers using HPACK
        {encoded_headers, new_hpack_state} =
          HPAX.encode(response_headers, state.hpack_state)

        # Build HEADERS frame with END_HEADERS flag (0x04)
        # No END_STREAM - data will follow
        frame = build_headers_frame(stream_id, encoded_headers)

        # Write directly to socket
        write_result = socket_send(state.socket, state.socket_type, frame)

        new_state = %{
          state
          | hpack_state: new_hpack_state,
            streams_written: state.streams_written + 1
        }

        {{write_result, state.max_frame_size}, new_state}
      end)

    encode_duration = System.monotonic_time(:microsecond) - encode_start

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :hpax_direct_headers],
      %{duration: encode_duration},
      %{stream_id: stream_id, status: status}
    )

    case result do
      {:ok, max_frame_size} ->
        {:ok, :written, max_frame_size}

      {{:error, reason}, _max_frame_size} ->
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
      {:store, String.downcase(to_string(key)), to_string(value)}
    end)
  end

  # Build HEADERS frame
  # Flags: 0x04 = END_HEADERS (no END_STREAM, data follows)
  defp build_headers_frame(stream_id, encoded_headers) do
    payload = IO.iodata_to_binary(encoded_headers)
    length = byte_size(payload)
    <<length::24, @frame_type_headers::8, 0x04::8, 0::1, stream_id::31, payload::binary>>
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
