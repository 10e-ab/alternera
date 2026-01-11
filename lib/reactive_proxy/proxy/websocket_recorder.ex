defmodule ReactiveProxy.Proxy.WebSocketRecorder do
  @moduledoc """
  Records WebSocket sessions and messages to the database.
  Manages active session tracking and statistics.

  ## Payload Storage

  Similar to HTTP exchange recording, WebSocket payloads are stored based on size
  and tenant configuration:

  - Small payloads (<64KB): Stored inline in the database
  - Large payloads (>=64KB) from domains in `save_large_payload_to_file_domains`: Stored to file
  - Large payloads (>=64KB) from other domains: Truncated to 64KB and stored inline
  """
  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Proxy.WebSocketSession
  alias ReactiveProxy.RateLimiting.RateLimitChecker
  alias ReactiveProxy.Settings
  alias ReactiveProxy.TrafficRepo

  use GenServer

  # 64KB inline threshold - same as HTTP exchanges
  @inline_threshold 64 * 1024
  # 100MB max body size
  @max_body_size 100 * 1024 * 1024
  # Maximum in-memory sessions (safety limit to prevent unbounded growth)
  @max_in_memory_sessions 10_000

  # Client API

  @doc """
  Start the WebSocket recorder GenServer.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Record a new WebSocket session.
  """
  def record_session(attrs) do
    GenServer.call(__MODULE__, {:record_session, attrs})
  end

  @doc """
  Update session status to connected.
  """
  def record_connection(session_id, headers \\ %{}) do
    GenServer.cast(__MODULE__, {:update_connection, session_id, headers})
  end

  @doc """
  Record a WebSocket message.
  """
  def record_message(session_id, direction, message_type, payload) do
    GenServer.cast(__MODULE__, {:record_message, session_id, direction, message_type, payload})
  end

  @doc """
  Record session closure.
  """
  def record_close(session_id, code, reason) do
    GenServer.cast(__MODULE__, {:record_close, session_id, code, reason})
  end

  @doc """
  Get session statistics.
  """
  def get_session_stats(session_id) do
    GenServer.call(__MODULE__, {:get_stats, session_id})
  end

  @doc """
  Update traffic statistics for a session.
  """
  def update_stats(session_id, bytes_sent, bytes_received) do
    GenServer.cast(__MODULE__, {:update_stats, session_id, bytes_sent, bytes_received})
  end

  @doc """
  Clean up stale sessions from in-memory storage.
  Called by the cleanup worker after cleaning up database entries.
  Returns the number of sessions removed from memory.
  """
  def cleanup_stale_memory(session_ids) when is_list(session_ids) do
    GenServer.call(__MODULE__, {:cleanup_stale_memory, session_ids})
  end

  @doc """
  Get the current count of in-memory sessions.
  Useful for monitoring memory usage.
  """
  def in_memory_session_count do
    GenServer.call(__MODULE__, :in_memory_session_count)
  end

  # GenServer callbacks

  @impl true
  def init(_opts) do
    # Store active sessions in memory for quick access
    state = %{
      sessions: %{},
      message_counters: %{},
      stats: %{}
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:record_session, attrs}, _from, state) do
    # Check if we're at the memory limit
    current_count = map_size(state.sessions)

    if current_count >= @max_in_memory_sessions do
      # Log warning but still create in database - just don't track in memory
      Logger.warning(
        "[WebSocketRecorder] In-memory session limit reached (#{@max_in_memory_sessions}), " <>
          "session will be created in database but not tracked in memory"
      )

      case create_session(attrs) do
        {:ok, session} ->
          {:reply, {:ok, session}, state}

        {:error, reason} = error ->
          Logger.error("Failed to record WebSocket session: #{inspect(reason)}")
          {:reply, error, state}
      end
    else
      case create_session(attrs) do
        {:ok, session} ->
          new_state = put_in(state, [:sessions, session.session_id], session)
          new_state = put_in(new_state, [:message_counters, session.session_id], 0)

          new_state =
            put_in(new_state, [:stats, session.session_id], %{
              bytes_sent: 0,
              bytes_received: 0,
              messages_sent: 0,
              messages_received: 0
            })

          {:reply, {:ok, session}, new_state}

        {:error, reason} = error ->
          Logger.error("Failed to record WebSocket session: #{inspect(reason)}")
          {:reply, error, state}
      end
    end
  end

  @impl true
  def handle_call({:get_stats, session_id}, _from, state) do
    stats = get_in(state, [:stats, session_id]) || %{}
    {:reply, stats, state}
  end

  @impl true
  def handle_call({:cleanup_stale_memory, session_ids}, _from, state) do
    initial_count = map_size(state.sessions)

    new_state =
      Enum.reduce(session_ids, state, fn session_id, acc ->
        acc
        |> update_in([:sessions], &Map.delete(&1, session_id))
        |> update_in([:message_counters], &Map.delete(&1, session_id))
        |> update_in([:stats], &Map.delete(&1, session_id))
      end)

    removed_count = initial_count - map_size(new_state.sessions)

    if removed_count > 0 do
      Logger.info(
        "[WebSocketRecorder] Cleaned up #{removed_count} stale sessions from memory (#{map_size(new_state.sessions)} remaining)"
      )
    end

    {:reply, removed_count, new_state}
  end

  @impl true
  def handle_call(:in_memory_session_count, _from, state) do
    {:reply, map_size(state.sessions), state}
  end

  @impl true
  def handle_cast({:update_connection, session_id, headers}, state) do
    if session = get_in(state, [:sessions, session_id]) do
      case update_session_connected(session, headers) do
        {:ok, updated_session} ->
          new_state = put_in(state, [:sessions, session_id], updated_session)
          {:noreply, new_state}

        {:error, reason} ->
          Logger.error("Failed to update session connection: #{inspect(reason)}")
          {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:record_message, session_id, direction, message_type, payload}, state) do
    case get_in(state, [:sessions, session_id]) do
      nil ->
        {:noreply, state}

      session ->
        handle_record_message(state, session_id, session, direction, message_type, payload)
    end
  end

  @impl true
  def handle_cast({:record_close, session_id, code, reason}, state) do
    # Try to get session from memory first
    session = get_in(state, [:sessions, session_id])
    stats = get_in(state, [:stats, session_id]) || %{}

    # If not in memory, try to load from database
    session =
      session ||
        case WebSocketSession.get_by_session_id(session_id,
               actor: ReactiveProxy.SystemActor.new()
             ) do
          {:ok, db_session} -> db_session
          _ -> nil
        end

    if session do
      case close_session(session, code, reason, stats) do
        {:ok, _updated_session} ->
          # Remove from active sessions (if it was in memory)
          new_state =
            state
            |> update_in([:sessions], &Map.delete(&1, session_id))
            |> update_in([:message_counters], &Map.delete(&1, session_id))
            |> update_in([:stats], &Map.delete(&1, session_id))

          {:noreply, new_state}

        {:error, reason} ->
          Logger.error("Failed to close session #{session_id}: #{inspect(reason)}")
          {:noreply, state}
      end
    else
      Logger.warning(
        "Attempted to close session #{session_id} but it was not found in memory or database"
      )

      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:update_stats, session_id, bytes_sent, bytes_received}, state) do
    if get_in(state, [:sessions, session_id]) do
      stats = get_in(state, [:stats, session_id]) || %{}

      updated_stats = %{
        stats
        | bytes_sent: (stats[:bytes_sent] || 0) + bytes_sent,
          bytes_received: (stats[:bytes_received] || 0) + bytes_received
      }

      new_state = put_in(state, [:stats, session_id], updated_stats)
      {:noreply, new_state}
    else
      {:noreply, state}
    end
  end

  defp handle_record_message(state, session_id, session, direction, message_type, payload) do
    case RateLimitChecker.check_websocket_limit(session.tenant_id) do
      {:ok, :record} ->
        record_message_ok(state, session_id, session, direction, message_type, payload)

      {:error, :rate_limited, reason} ->
        record_message_rate_limited(state, session_id, session, direction, payload, reason)
    end
  end

  defp record_message_ok(state, session_id, session, direction, message_type, payload) do
    counter = get_in(state, [:message_counters, session_id]) || 0
    new_counter = counter + 1
    payload_size = byte_size(payload)
    stats = get_in(state, [:stats, session_id]) || %{}
    updated_stats = update_direction_stats(stats, direction, payload_size, true)

    state =
      state
      |> put_in([:message_counters, session_id], new_counter)
      |> put_in([:stats, session_id], updated_stats)

    record_message_async(session, direction, message_type, payload, payload_size, new_counter)
    maybe_update_session_stats(session, updated_stats, new_counter)

    {:noreply, state}
  end

  defp record_message_rate_limited(state, session_id, session, direction, payload, reason) do
    Logger.warning("[WebSocketRecorder] Rate limited for tenant #{session.tenant_id}: #{reason}")

    payload_size = byte_size(payload)
    stats = get_in(state, [:stats, session_id]) || %{}
    updated_stats = update_direction_stats(stats, direction, payload_size, false)

    {:noreply, put_in(state, [:stats, session_id], updated_stats)}
  end

  defp update_direction_stats(stats, :client_to_server, payload_size, count_messages?) do
    stats
    |> Map.put(:bytes_received, (stats[:bytes_received] || 0) + payload_size)
    |> then(fn s ->
      if count_messages?,
        do: Map.put(s, :messages_received, (s[:messages_received] || 0) + 1),
        else: s
    end)
  end

  defp update_direction_stats(stats, :server_to_client, payload_size, count_messages?) do
    stats
    |> Map.put(:bytes_sent, (stats[:bytes_sent] || 0) + payload_size)
    |> then(fn s ->
      if count_messages?, do: Map.put(s, :messages_sent, (s[:messages_sent] || 0) + 1), else: s
    end)
  end

  defp update_direction_stats(stats, _direction, _payload_size, _count_messages?), do: stats

  defp record_message_async(session, direction, message_type, payload, payload_size, sequence) do
    Task.start(fn ->
      # Generate a unique message ID for file storage (before we create the DB record)
      message_id = Ecto.UUID.generate()

      {payload_attrs, is_truncated} =
        store_payload(payload, session.tenant_id, session.upstream_url, message_id)

      create_message(
        Map.merge(
          %{
            session_id: session.id,
            direction: to_string(direction),
            _message_type: to_string(message_type),
            payload_size: payload_size,
            payload_preview: generate_preview(payload),
            sequence_number: sequence,
            is_truncated: is_truncated
          },
          payload_attrs
        ),
        session.tenant_id
      )
    end)
  end

  defp maybe_update_session_stats(session, updated_stats, counter) when rem(counter, 10) == 0 do
    Task.start(fn -> update_session_stats(session, updated_stats) end)
  end

  defp maybe_update_session_stats(_session, _stats, _counter), do: :ok

  # Private functions

  defp create_session(attrs) do
    # Extract tenant_id for multi-tenant context
    tenant_id = Map.get(attrs, :tenant_id)

    Logger.debug("Creating WebSocket session with attrs: #{inspect(attrs)}")
    Logger.debug("Tenant ID for WebSocket session: #{inspect(tenant_id)}")

    # Ensure tenant_id is in the attributes for the changeset
    attrs_with_tenant = Map.put(attrs, :tenant_id, tenant_id)

    changeset = Ash.Changeset.for_create(WebSocketSession, :create, attrs_with_tenant)

    case Ash.create(changeset, tenant: tenant_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, session} ->
        # Broadcast the new session to LiveView subscribers
        broadcast_session_created(session)
        {:ok, session}

      {:error, error} ->
        Logger.error("Failed to create WebSocket session: #{inspect(error)}")
        {:error, error}
    end
  end

  defp update_session_connected(session, headers) do
    changeset = Ash.Changeset.for_update(session, :connect, %{headers: headers})

    case Ash.update(changeset, tenant: session.tenant_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, session} ->
        # Broadcast session update to LiveView subscribers
        broadcast_session_updated(session)
        {:ok, session}

      {:error, error} ->
        Logger.error("Failed to update session connection: #{inspect(error)}")
        {:error, error}
    end
  end

  defp update_session_stats(session, stats) do
    changeset = Ash.Changeset.for_update(session, :update_stats, stats)

    case Ash.update(changeset, tenant: session.tenant_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, session} ->
        {:ok, session}

      {:error, error} ->
        Logger.error("Failed to update session stats: #{inspect(error)}")
        {:error, error}
    end
  end

  defp close_session(session, code, reason, stats) do
    attrs =
      Map.merge(stats, %{
        close_code: code,
        close_reason: to_string(reason)
      })

    changeset = Ash.Changeset.for_update(session, :close_session, attrs)

    case Ash.update(changeset, tenant: session.tenant_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, session} ->
        # Broadcast session update to LiveView subscribers
        broadcast_session_updated(session)
        {:ok, session}

      {:error, error} ->
        Logger.error("Failed to close session: #{inspect(error)}")
        {:error, error}
    end
  end

  defp create_message(attrs, tenant_id) do
    # Determine the message type from attrs
    message_type = Map.get(attrs, :_message_type, "text")
    opcode = opcode_for_message_type(message_type)

    # Remove _message_type from attrs as it's not a database field
    attrs = Map.delete(attrs, :_message_type)

    # Generate ID and timestamp
    message_id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    # Build database record with proper UUID encoding
    # Note: tenant_id is NOT included - websocket_messages table doesn't have this column
    # The message gets tenant context through the session relationship
    db_record =
      attrs
      |> Map.put(:id, Ecto.UUID.dump!(message_id))
      |> Map.put(:timestamp, now)
      |> Map.put(:inserted_at, now)
      |> Map.put(:updated_at, now)
      |> Map.put(:message_type, message_type)
      |> Map.put(:opcode, opcode)
      |> Map.update(:session_id, nil, &dump_uuid/1)

    case TrafficRepo.insert_all("websocket_messages", [db_record]) do
      {1, _} ->
        # Build message map for broadcast
        # Include all fields the LiveView component expects with defaults
        message =
          attrs
          |> Map.put(:id, message_id)
          |> Map.put(:tenant_id, tenant_id)
          |> Map.put(:timestamp, now)
          |> Map.put(:message_type, message_type)
          |> Map.put(:opcode, opcode)
          |> Map.put_new(:is_masked, false)
          |> Map.put_new(:is_compressed, false)
          |> Map.put_new(:is_fragmented, false)

        # Broadcast message creation to LiveView subscribers
        broadcast_message_created(message, tenant_id)
        message
    end
  rescue
    error ->
      Logger.error("Failed to record WebSocket message: #{inspect(error)}")
      nil
  end

  defp opcode_for_message_type("text"), do: 1
  defp opcode_for_message_type("binary"), do: 2
  defp opcode_for_message_type("close"), do: 8
  defp opcode_for_message_type("ping"), do: 9
  defp opcode_for_message_type("pong"), do: 10
  defp opcode_for_message_type(_), do: nil

  defp dump_uuid(nil), do: nil
  defp dump_uuid(uuid) when is_binary(uuid), do: Ecto.UUID.dump!(uuid)

  defp generate_preview(payload) when is_binary(payload) do
    if String.printable?(payload) do
      String.slice(payload, 0, 500)
    else
      "[Binary data: #{byte_size(payload)} bytes]"
    end
  end

  defp generate_preview(_), do: nil

  # Store payload based on size, settings, and masking requirements
  # For large payloads from domains in save_large_payload_to_file_domains, stores to file.
  # Otherwise, stores inline (truncating if necessary).
  defp store_payload(payload, tenant_id, upstream_url, message_id) when is_binary(payload) do
    payload_size = byte_size(payload)

    # Apply masking first if configured
    masked_payload =
      if String.printable?(payload) do
        ReactiveProxy.DataMasker.mask_body(payload, tenant_id)
      else
        payload
      end

    cond do
      # Payload too large - reject
      payload_size > @max_body_size ->
        Logger.warning(
          "[WebSocketRecorder] Payload too large (#{payload_size} bytes), truncating to inline threshold"
        )

        truncated = binary_part(masked_payload, 0, @inline_threshold)
        store_inline(truncated, true)

      # Small payloads: store inline
      payload_size < @inline_threshold ->
        store_inline(masked_payload, false)

      # Large payloads: check if domain should use file storage
      should_store_to_file?(upstream_url, tenant_id) ->
        store_to_file(masked_payload, tenant_id, upstream_url, message_id, payload_size)

      # Large payload from non-listed domain - truncate to inline threshold
      true ->
        truncated = binary_part(masked_payload, 0, @inline_threshold)
        store_inline(truncated, true)
    end
  end

  defp store_payload(_, _, _, _), do: {%{payload_storage_type: "inline_text"}, false}

  # Store payload inline in database
  defp store_inline(payload, is_truncated) do
    if String.printable?(payload) do
      {%{payload_text: payload, payload_storage_type: "inline_text"}, is_truncated}
    else
      {%{payload_binary: payload, payload_storage_type: "inline_binary"}, is_truncated}
    end
  end

  # Store payload to file on disk
  defp store_to_file(payload, tenant_id, upstream_url, message_id, payload_size) do
    # Ensure storage directory exists
    case BodyStorage.ensure_storage_dir() do
      :ok ->
        file_path = generate_file_path(tenant_id, upstream_url, message_id)

        # Create directory structure
        dir = Path.dirname(file_path)

        case File.mkdir_p(dir) do
          :ok ->
            case File.write(file_path, payload) do
              :ok ->
                Logger.debug(
                  "[WebSocketRecorder] Stored large payload (#{payload_size} bytes) to #{file_path}"
                )

                {%{
                   payload_file_path: file_path,
                   payload_storage_type: "file"
                 }, true}

              {:error, reason} ->
                Logger.error(
                  "[WebSocketRecorder] Failed to write payload to file #{file_path}: #{inspect(reason)}"
                )

                # Fall back to truncated inline storage
                truncated = binary_part(payload, 0, min(byte_size(payload), @inline_threshold))
                store_inline(truncated, true)
            end

          {:error, reason} ->
            Logger.error(
              "[WebSocketRecorder] Failed to create directory #{dir}: #{inspect(reason)}"
            )

            # Fall back to truncated inline storage
            truncated = binary_part(payload, 0, min(byte_size(payload), @inline_threshold))
            store_inline(truncated, true)
        end

      {:error, reason} ->
        Logger.error("[WebSocketRecorder] Failed to ensure storage directory: #{inspect(reason)}")

        # Fall back to truncated inline storage
        truncated = binary_part(payload, 0, min(byte_size(payload), @inline_threshold))
        store_inline(truncated, true)
    end
  end

  # Check if the upstream URL's domain is in the tenant's save_large_payload_to_file_domains list
  defp should_store_to_file?(upstream_url, tenant_id) do
    domains = Settings.get_save_large_payload_to_file_domains(tenant_id)

    case domains do
      [] ->
        false

      nil ->
        false

      patterns when is_list(patterns) ->
        # Use BodyStorage's domain matching logic
        BodyStorage.should_store_to_file?(upstream_url, %{
          save_large_payload_to_file_domains: patterns
        })
    end
  end

  # Generate file path for WebSocket message payload
  # Uses similar structure to HTTP body storage: tenants/<tenant_id>/ws/<year>/<month>/<day>/<message_id>_<endpoint>.dat
  defp generate_file_path(tenant_id, upstream_url, message_id) do
    storage_dir =
      Application.get_env(:reactive_proxy, :storage_paths, [])[:body_storage_dir] ||
        "priv/body_storage"

    date = Date.utc_today()
    year = to_string(date.year)
    month = date.month |> to_string() |> String.pad_leading(2, "0")
    day = date.day |> to_string() |> String.pad_leading(2, "0")

    # Convert binary UUID to string if necessary
    tenant_id_str =
      case tenant_id do
        nil -> "system"
        <<_::128>> = uuid -> Ecto.UUID.cast!(uuid)
        id when is_binary(id) -> id
        _ -> "system"
      end

    # Extract endpoint from URL for meaningful filename
    endpoint = BodyStorage.extract_endpoint_from_url(upstream_url)

    # Build path: /tenants/<tenant_id>/ws/<year>/<month>/<day>/<message_id>_<endpoint>.dat
    dir = Path.join([storage_dir, "tenants", tenant_id_str, "ws", year, month, day])
    filename = "#{message_id}_#{endpoint}.dat"

    Path.join(dir, filename)
  end

  # Broadcast helper functions for real-time updates

  defp broadcast_session_created(session) do
    tenant_id_str = ReactiveProxy.StreamTypes.normalize_tenant_id(session.tenant_id)
    stream_type = ReactiveProxy.StreamTypes.websocket_sessions(tenant_id_str)

    ReactiveProxy.StreamBuffer.add_message(
      stream_type,
      {:websocket_session_created, session},
      %{tenant_id: tenant_id_str}
    )
  end

  defp broadcast_session_updated(session) do
    tenant_id_str = ReactiveProxy.StreamTypes.normalize_tenant_id(session.tenant_id)
    stream_type = ReactiveProxy.StreamTypes.websocket_sessions(tenant_id_str)

    ReactiveProxy.StreamBuffer.add_message(
      stream_type,
      {:websocket_session_updated, session},
      %{tenant_id: tenant_id_str}
    )
  end

  defp broadcast_message_created(message, tenant_id) do
    tenant_id_str = ReactiveProxy.StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = ReactiveProxy.StreamTypes.websocket_messages(tenant_id_str)

    ReactiveProxy.StreamBuffer.add_message(
      stream_type,
      {:websocket_message_created, message},
      %{tenant_id: tenant_id_str}
    )
  end
end
