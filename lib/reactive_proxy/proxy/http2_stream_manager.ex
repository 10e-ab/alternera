defmodule ReactiveProxy.Proxy.Http2StreamManager do
  @moduledoc """
  Manages HTTP/2 streams and multiplexing logic.
  Handles stream lifecycle, flow control, and priority.
  """

  use GenServer
  require Logger

  @max_concurrent_streams 100
  @initial_window_size 65535

  defmodule StreamState do
    defstruct [
      :id,
      :method,
      :path,
      :headers,
      :body,
      :status,
      :response_headers,
      :response_body,
      :window_size,
      :priority,
      :state,
      :created_at,
      :from
    ]
  end

  defmodule ConnectionState do
    defstruct [
      :conn,
      :host,
      :port,
      :protocol,
      :streams,
      :next_stream_id,
      :remote_settings,
      :local_settings,
      :connection_window,
      :queued_requests,
      :stats
    ]
  end

  # Client API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)
  end

  def create_stream(manager, conn, method, path, headers, body, opts \\ []) do
    GenServer.call(manager, {:create_stream, conn, method, path, headers, body, opts})
  end

  def receive_frame(manager, conn, frame) do
    GenServer.cast(manager, {:receive_frame, conn, frame})
  end

  def get_stream_count(manager, conn) do
    GenServer.call(manager, {:get_stream_count, conn})
  end

  def get_connection_stats(manager, conn) do
    GenServer.call(manager, {:get_stats, conn})
  end

  def update_window(manager, conn, stream_id, increment) do
    GenServer.cast(manager, {:update_window, conn, stream_id, increment})
  end

  # GenServer callbacks

  def init(_opts) do
    state = %{
      connections: %{},
      stream_registry: %{}
    }

    {:ok, state}
  end

  def handle_call({:create_stream, conn, method, path, headers, body, opts}, from, state) do
    conn_key = connection_key(conn)
    conn_state = ensure_connection_state(state, conn_key, conn)

    cond do
      can_create_stream?(conn_state) ->
        {stream_id, updated_conn_state} = allocate_stream_id(conn_state)

        stream = %StreamState{
          id: stream_id,
          method: method,
          path: path,
          headers: headers,
          body: body,
          window_size: @initial_window_size,
          priority: Keyword.get(opts, :stream_priority, %{weight: 16, exclusive: false}),
          state: :idle,
          created_at: DateTime.utc_now(),
          from: from
        }

        updated_conn_state = add_stream(updated_conn_state, stream)
        state = put_in(state, [:connections, conn_key], updated_conn_state)

        # Start the stream
        send_request(conn, stream)

        {:reply, {:ok, stream_id}, state}

      should_queue_request?(conn_state) ->
        # Queue the request
        request = {from, method, path, headers, body, opts}
        updated_conn_state = queue_request(conn_state, request)
        state = put_in(state, [:connections, conn_key], updated_conn_state)

        {:noreply, state}

      true ->
        {:reply, {:error, :too_many_streams}, state}
    end
  end

  def handle_call({:get_stream_count, conn}, _from, state) do
    conn_key = connection_key(conn)

    count =
      case Map.get(state.connections, conn_key) do
        nil -> 0
        conn_state -> map_size(conn_state.streams || %{})
      end

    {:reply, count, state}
  end

  def handle_call({:get_stats, conn}, _from, state) do
    conn_key = connection_key(conn)

    stats =
      case Map.get(state.connections, conn_key) do
        nil -> default_stats()
        conn_state -> conn_state.stats || default_stats()
      end

    {:reply, stats, state}
  end

  def handle_cast({:receive_frame, conn, frame}, state) do
    conn_key = connection_key(conn)
    conn_state = Map.get(state.connections, conn_key)

    if conn_state do
      state = handle_frame(state, conn_key, conn_state, frame)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:update_window, conn, stream_id, increment}, state) do
    conn_key = connection_key(conn)

    state =
      case get_in(state, [:connections, conn_key, :streams, stream_id]) do
        nil ->
          state

        stream ->
          updated_stream = update_in(stream.window_size, &(&1 + increment))
          put_in(state, [:connections, conn_key, :streams, stream_id], updated_stream)
      end

    # Send WINDOW_UPDATE frame
    send_window_update(conn, stream_id, increment)

    # Update stats
    state =
      update_in(state, [:connections, conn_key, :stats, :window_updates_sent], &((&1 || 0) + 1))

    {:noreply, state}
  end

  # Private functions

  defp connection_key(conn) do
    # Generate a unique key for the connection
    :erlang.phash2(conn)
  end

  defp ensure_connection_state(state, conn_key, conn) do
    Map.get(state.connections, conn_key) ||
      %ConnectionState{
        conn: conn,
        streams: %{},
        next_stream_id: 1,
        remote_settings: default_remote_settings(),
        local_settings: default_local_settings(),
        connection_window: @initial_window_size,
        queued_requests: :queue.new(),
        stats: default_stats()
      }
  end

  defp can_create_stream?(conn_state) do
    active_streams = count_active_streams(conn_state)
    max_streams = conn_state.remote_settings.max_concurrent_streams

    active_streams < max_streams
  end

  defp should_queue_request?(conn_state) do
    queue_size = :queue.len(conn_state.queued_requests)
    # Max queue size
    queue_size < 100
  end

  defp count_active_streams(conn_state) do
    conn_state.streams
    |> Map.values()
    |> Enum.count(fn stream ->
      stream.state in [:open, :half_closed_local, :half_closed_remote]
    end)
  end

  defp allocate_stream_id(conn_state) do
    # Client-initiated streams use odd IDs
    stream_id = conn_state.next_stream_id
    updated_conn_state = %{conn_state | next_stream_id: stream_id + 2}

    {stream_id, updated_conn_state}
  end

  defp add_stream(conn_state, stream) do
    updated_streams = Map.put(conn_state.streams, stream.id, stream)
    updated_stats = update_in(conn_state.stats.stream_count, &(&1 + 1))

    %{conn_state | streams: updated_streams, stats: updated_stats}
  end

  defp queue_request(conn_state, request) do
    updated_queue = :queue.in(request, conn_state.queued_requests)
    %{conn_state | queued_requests: updated_queue}
  end

  defp send_request(conn, stream) do
    # Send HEADERS frame
    headers_frame = build_headers_frame(stream)
    send_frame(conn, headers_frame)

    # Send DATA frames if body exists
    if stream.body && byte_size(stream.body) > 0 do
      send_data_frames(conn, stream.id, stream.body)
    end
  end

  defp handle_frame(state, conn_key, conn_state, frame) do
    case frame do
      {:headers, stream_id, headers} ->
        handle_headers_frame(state, conn_key, conn_state, stream_id, headers)

      {:data, stream_id, data} ->
        handle_data_frame(state, conn_key, conn_state, stream_id, data)

      {:settings, settings} ->
        handle_settings_frame(state, conn_key, conn_state, settings)

      {:window_update, stream_id, increment} ->
        handle_window_update_frame(state, conn_key, conn_state, stream_id, increment)

      {:rst_stream, stream_id, error_code} ->
        handle_rst_stream(state, conn_key, conn_state, stream_id, error_code)

      {:push_promise, stream_id, promised_stream_id, headers} ->
        handle_push_promise(state, conn_key, conn_state, stream_id, promised_stream_id, headers)

      _ ->
        state
    end
  end

  defp handle_headers_frame(state, conn_key, conn_state, stream_id, headers) do
    case Map.get(conn_state.streams, stream_id) do
      nil ->
        # Server-initiated stream (push)
        if rem(stream_id, 2) == 0 do
          handle_server_push(state, conn_key, conn_state, stream_id, headers)
        else
          state
        end

      stream ->
        # Update stream with response headers
        status = extract_status(headers)
        updated_stream = %{stream | status: status, response_headers: headers, state: :open}

        put_in(state, [:connections, conn_key, :streams, stream_id], updated_stream)
    end
  end

  defp handle_data_frame(state, conn_key, conn_state, stream_id, data) do
    case get_in(state, [:connections, conn_key, :streams, stream_id]) do
      nil ->
        state

      stream ->
        # Append data to response body
        body = (stream.response_body || "") <> data
        updated_stream = %{stream | response_body: body}

        put_in(state, [:connections, conn_key, :streams, stream_id], updated_stream)
    end
  end

  defp handle_settings_frame(state, conn_key, conn_state, settings) do
    updated_conn_state = %{conn_state | remote_settings: settings}

    # Send settings ACK
    send_settings_ack(conn_state.conn)

    # Process queued requests if we can now create more streams
    state = put_in(state, [:connections, conn_key], updated_conn_state)
    process_queued_requests(state, conn_key)
  end

  defp handle_window_update_frame(state, conn_key, conn_state, stream_id, increment) do
    updated_stats = update_in(conn_state.stats.window_updates_received, &((&1 || 0) + 1))

    if stream_id == 0 do
      # Connection-level window update
      updated_conn_state = %{
        conn_state
        | connection_window: conn_state.connection_window + increment,
          stats: updated_stats
      }

      put_in(state, [:connections, conn_key], updated_conn_state)
    else
      # Stream-level window update
      case get_in(state, [:connections, conn_key, :streams, stream_id]) do
        nil ->
          state

        stream ->
          updated_stream = update_in(stream.window_size, &(&1 + increment))
          state = put_in(state, [:connections, conn_key, :streams, stream_id], updated_stream)
          put_in(state, [:connections, conn_key, :stats], updated_stats)
      end
    end
  end

  defp handle_rst_stream(state, conn_key, conn_state, stream_id, error_code) do
    Logger.warning("Stream #{stream_id} reset with error: #{error_code}")

    # Remove stream and notify waiter
    case Map.get(conn_state.streams, stream_id) do
      nil ->
        state

      stream ->
        if stream.from do
          GenServer.reply(stream.from, {:error, {:stream_reset, error_code}})
        end

        updated_streams = Map.delete(conn_state.streams, stream_id)
        state = put_in(state, [:connections, conn_key, :streams], updated_streams)

        # Process queued requests
        process_queued_requests(state, conn_key)
    end
  end

  defp handle_push_promise(state, conn_key, conn_state, stream_id, promised_stream_id, headers) do
    # Store push promise
    push_stream = %{
      id: promised_stream_id,
      parent_stream_id: stream_id,
      promised_path: extract_path(headers),
      headers: headers
    }

    push_streams = Map.get(conn_state.streams, :push_streams, [])
    updated_push_streams = [push_stream | push_streams]

    put_in(state, [:connections, conn_key, :streams, :push_streams], updated_push_streams)
  end

  defp handle_server_push(state, conn_key, conn_state, stream_id, headers) do
    # Handle server-initiated stream
    push_stream = %StreamState{
      id: stream_id,
      response_headers: headers,
      state: :reserved_remote,
      created_at: DateTime.utc_now()
    }

    put_in(state, [:connections, conn_key, :streams, stream_id], push_stream)
  end

  defp process_queued_requests(state, conn_key) do
    conn_state = Map.get(state.connections, conn_key)

    if conn_state && can_create_stream?(conn_state) &&
         not :queue.is_empty(conn_state.queued_requests) do
      {{:value, {from, method, path, headers, body, opts}}, remaining_queue} =
        :queue.out(conn_state.queued_requests)

      # Create stream for queued request
      {stream_id, updated_conn_state} = allocate_stream_id(conn_state)

      stream = %StreamState{
        id: stream_id,
        method: method,
        path: path,
        headers: headers,
        body: body,
        window_size: @initial_window_size,
        priority: Keyword.get(opts, :stream_priority, %{weight: 16, exclusive: false}),
        state: :idle,
        created_at: DateTime.utc_now(),
        from: from
      }

      updated_conn_state = %{updated_conn_state | queued_requests: remaining_queue}
      updated_conn_state = add_stream(updated_conn_state, stream)

      state = put_in(state, [:connections, conn_key], updated_conn_state)

      # Send the request
      send_request(conn_state.conn, stream)

      # Reply to waiting client
      GenServer.reply(from, {:ok, stream_id})

      # Continue processing queue
      process_queued_requests(state, conn_key)
    else
      state
    end
  end

  # Frame building and sending

  defp build_headers_frame(stream) do
    # Simplified - actual implementation would use HPACK encoding
    {:headers, stream.id, stream.headers}
  end

  defp send_data_frames(conn, stream_id, body) do
    # Split body into frames respecting max frame size
    max_frame_size = 16384
    send_data_chunks(conn, stream_id, body, max_frame_size)
  end

  defp send_data_chunks(_conn, _stream_id, <<>>, _max_size), do: :ok

  defp send_data_chunks(conn, stream_id, body, max_size) do
    {chunk, rest} =
      if byte_size(body) > max_size do
        <<chunk::binary-size(max_size), rest::binary>> = body
        {chunk, rest}
      else
        {body, <<>>}
      end

    send_frame(conn, {:data, stream_id, chunk})
    send_data_chunks(conn, stream_id, rest, max_size)
  end

  defp send_frame(conn, frame) do
    # Send frame via Mint connection
    # This is simplified - actual implementation would use Mint.HTTP2
    :ok
  end

  defp send_window_update(conn, stream_id, increment) do
    send_frame(conn, {:window_update, stream_id, increment})
  end

  defp send_settings_ack(conn) do
    send_frame(conn, {:settings_ack})
  end

  # Helper functions

  defp extract_status(headers) do
    Enum.find_value(headers, fn
      {":status", status} -> String.to_integer(status)
      _ -> nil
    end)
  end

  defp extract_path(headers) do
    Enum.find_value(headers, fn
      {":path", path} -> path
      _ -> nil
    end)
  end

  defp default_remote_settings do
    %{
      header_table_size: 4096,
      enable_push: 1,
      max_concurrent_streams: @max_concurrent_streams,
      initial_window_size: @initial_window_size,
      max_frame_size: 16384,
      max_header_list_size: 8192
    }
  end

  defp default_local_settings do
    %{
      header_table_size: 4096,
      enable_push: 0,
      max_concurrent_streams: @max_concurrent_streams,
      initial_window_size: @initial_window_size,
      max_frame_size: 16384,
      max_header_list_size: 8192
    }
  end

  defp default_stats do
    %{
      stream_count: 0,
      window_updates_sent: 0,
      window_updates_received: 0,
      frames_sent: 0,
      frames_received: 0,
      bytes_sent: 0,
      bytes_received: 0
    }
  end
end
