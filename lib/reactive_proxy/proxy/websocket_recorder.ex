defmodule ReactiveProxy.Proxy.WebSocketRecorder do
  @moduledoc """
  Records WebSocket sessions and messages to the database.
  Manages active session tracking and statistics.

  ## Payload Storage

  Similar to HTTP exchange recording, WebSocket payloads are stored based on size
  and tenant configuration:

  - Small payloads (< inline threshold): Stored inline in the database
  - Large payloads (>= inline threshold) from domains in `save_large_payload_to_file_domains`: Stored to file
  - Large payloads (>= inline threshold) from other domains: Truncated to inline threshold and stored inline

  Thresholds are configured via proxy_defaults config (see `ReactiveProxy.Settings.Defaults`).
  """
  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Proxy.WebSocketMessageBuffer
  alias ReactiveProxy.Proxy.WebSocketSession
  alias ReactiveProxy.Proxy.WebSocketSessionBuffer
  alias ReactiveProxy.RateLimiting.RateLimitChecker
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.TrafficRepo

  use GenServer

  # Cached in persistent_term at init for zero-cost reads from helper functions
  # that don't have access to GenServer state.
  defp inline_threshold,
    do:
      :persistent_term.get(
        {__MODULE__, :inline_threshold},
        Defaults.body_inline_threshold_bytes()
      )

  defp max_body_size(tenant_id),
    do: ReactiveProxy.Settings.get_storage_setting(tenant_id, :websocket_max_body_size_bytes)

  defp max_in_memory_sessions,
    do:
      :persistent_term.get(
        {__MODULE__, :max_in_memory_sessions},
        Defaults.websocket_max_in_memory_sessions()
      )

  # W5.2: cap on this singleton's mailbox before record_message casts are
  # dropped. Frame recorders on every WS session cast here with the full
  # decoded payload; without a bound, one bulky/fast session grows the
  # mailbox (and the payload binaries it pins) without limit. Dropping a
  # message loses one recording row — StreamBuffer-style degradation, far
  # better than an OOM.
  @max_record_mailbox 1_000
  # Log the 1st drop and every Nth after — a per-drop warning would flood
  # exactly when the system is already overloaded.
  @drop_log_every 1_000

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
  Record a new WebSocket session via the buffer (non-blocking).
  This is the preferred method for high-volume scenarios like load testing.
  The buffer handles batching under high load to reduce DB pressure.
  """
  def record_session_buffered(attrs) do
    # Generate ID and build db_record for raw insert
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    # Build session attrs with generated ID
    session_attrs = Map.merge(attrs, %{id: id, connected_at: now})

    # Build raw DB record
    db_record = build_db_record(session_attrs, now)

    # Send to buffer (async, non-blocking)
    WebSocketSessionBuffer.record_session_async(db_record, session_attrs)

    # Also register in GenServer for in-memory tracking (cast, non-blocking)
    GenServer.cast(__MODULE__, {:register_session, session_attrs})

    # Return immediately with the session ID
    {:ok, %{id: id, session_id: attrs.session_id}}
  end

  # Build raw database record for direct insert
  defp build_db_record(attrs, now) do
    %{
      id: Ecto.UUID.dump!(attrs.id),
      session_id: attrs.session_id,
      tenant_id: Ecto.UUID.dump!(attrs.tenant_id),
      client_ip: attrs.client_ip,
      client_port: attrs.client_port,
      upstream_url: attrs.upstream_url,
      query_params: attrs[:query_params] || %{},
      upstream_host: attrs.upstream_host,
      upstream_port: attrs.upstream_port,
      protocol: attrs[:protocol] || "ws",
      status: "connecting",
      headers: attrs[:headers] || %{},
      metadata: attrs[:metadata] || %{},
      connected_at: now,
      disconnected_at: nil,
      bytes_sent: 0,
      bytes_received: 0,
      messages_sent: 0,
      messages_received: 0,
      close_code: nil,
      close_reason: nil,
      inbound_connection_id: dump_uuid(attrs[:inbound_connection_id]),
      inserted_at: now,
      updated_at: now
    }
  end

  @doc """
  Update session status to connected.
  """
  def record_connection(session_id, headers \\ %{}) do
    GenServer.cast(__MODULE__, {:update_connection, session_id, headers})
  end

  @doc """
  Record a WebSocket message.

  `session_ref` is preferably a session-context map (`session_id`, `db_id`,
  `tenant_id`, `upstream_url` — built by `Streaming.WebSocketUpgrade` at
  session creation) so the message can be recorded even when the session is
  not tracked in this recorder's in-memory map (over
  `websocket_max_in_memory_sessions`). A bare `session_id` binary is
  accepted for callers that predate the context; those messages are lost
  (loudly) if the session is untracked.

  Degrades under load (W5.2): when the recorder's mailbox is over
  `#{@max_record_mailbox}` pending messages the cast is dropped (counted,
  throttled warning) instead of queued — recording is best-effort and must
  never OOM the node.
  """
  def record_message(session_ref, direction, message_type, payload) do
    if over_record_mailbox_cap?(Process.whereis(__MODULE__)) do
      count_dropped_message()
      :ok
    else
      GenServer.cast(__MODULE__, {:record_message, session_ref, direction, message_type, payload})
    end
  end

  @doc false
  # Public for the unit test — the drop path can't be exercised against the
  # real singleton without saturating it.
  def over_record_mailbox_cap?(nil), do: false

  def over_record_mailbox_cap?(pid) when is_pid(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} -> len >= @max_record_mailbox
      nil -> false
    end
  end

  defp count_dropped_message do
    case :persistent_term.get({__MODULE__, :dropped_messages}, nil) do
      nil ->
        Logger.warning(
          "[WebSocketRecorder] mailbox over #{@max_record_mailbox} — dropping message recording"
        )

      counter ->
        dropped = :atomics.add_get(counter, 1, 1)

        if dropped == 1 or rem(dropped, @drop_log_every) == 0 do
          Logger.warning(
            "[WebSocketRecorder] mailbox over #{@max_record_mailbox} — " <>
              "dropped #{dropped} message recordings so far (relay/forwarding unaffected)"
          )
        end
    end

    :ok
  end

  @doc """
  Record session closure.
  """
  def record_close(session_id, code, reason) do
    GenServer.cast(__MODULE__, {:record_close, session_id, code, reason})
  end

  @doc """
  Count one message the frame recorder skipped (oversized) on the session
  row (`messages_recording_skipped`). Gap visibility — L1.2,
  docs/WS_RECORDER_DROP_RETHINK.md: a skipped message must never look like
  "no traffic".
  """
  def record_recording_skip(session_ref) do
    GenServer.cast(__MODULE__, {:recording_gap, session_ref, :skip, nil})
  end

  @doc """
  Stamp `recording_stopped_reason` on the session row when the frame
  recorder stops for the rest of the session (malformed stream, PMD inflate
  failure/bomb). Gap visibility — L1.2, docs/WS_RECORDER_DROP_RETHINK.md.
  """
  def record_recording_stopped(session_ref, reason) when is_binary(reason) do
    GenServer.cast(__MODULE__, {:recording_gap, session_ref, :stopped, reason})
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
    # Cache config values in persistent_term for zero-cost reads.
    # Helper functions (store_payload, store_to_file) don't receive state,
    # so persistent_term is used instead of GenServer state caching.
    :persistent_term.put({__MODULE__, :inline_threshold}, Defaults.body_inline_threshold_bytes())

    :persistent_term.put(
      {__MODULE__, :max_in_memory_sessions},
      Defaults.websocket_max_in_memory_sessions()
    )

    # Dropped-recording counter for the mailbox-cap degrade path (W5.2).
    # Created once; survives recorder restarts so the drop tally is
    # monotonic for the node's lifetime.
    if :persistent_term.get({__MODULE__, :dropped_messages}, nil) == nil do
      :persistent_term.put({__MODULE__, :dropped_messages}, :atomics.new(1, []))
    end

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

    limit = max_in_memory_sessions()

    if current_count >= limit do
      # Log warning but still create in database - just don't track in memory
      Logger.warning(
        "[WebSocketRecorder] In-memory session limit reached (#{limit}), " <>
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
  def handle_cast({:register_session, session_attrs}, state) do
    # Register session in memory for tracking (used by record_session_buffered)
    # Check if we're at the memory limit
    current_count = map_size(state.sessions)

    limit = max_in_memory_sessions()

    if current_count >= limit do
      Logger.warning(
        "[WebSocketRecorder] In-memory session limit reached (#{limit}), " <>
          "session will not be tracked in memory"
      )

      {:noreply, state}
    else
      session_id = session_attrs.session_id

      # Build a minimal session struct for in-memory tracking
      session = %{
        id: session_attrs.id,
        session_id: session_id,
        tenant_id: session_attrs.tenant_id,
        upstream_url: session_attrs.upstream_url,
        connected_at: session_attrs.connected_at
      }

      new_state = put_in(state, [:sessions, session_id], session)
      new_state = put_in(new_state, [:message_counters, session_id], 0)

      new_state =
        put_in(new_state, [:stats, session_id], %{
          bytes_sent: 0,
          bytes_received: 0,
          messages_sent: 0,
          messages_received: 0
        })

      {:noreply, new_state}
    end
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
  def handle_cast({:record_message, session_ref, direction, message_type, payload}, state) do
    session_id = session_id_from_ref(session_ref)

    # Recording must not depend on the in-memory session map (L1.1,
    # docs/WS_RECORDER_DROP_RETHINK.md): a session that was never tracked
    # (over websocket_max_in_memory_sessions) still records every message
    # via the context carried on the cast. The map is a stats cache, not a
    # gate.
    case get_in(state, [:sessions, session_id]) || session_from_ref(session_ref) do
      nil ->
        # Bare-session_id caller and the session is untracked — the message
        # cannot be attributed. Loud, never silent.
        Logger.warning(
          "[WebSocketRecorder] message on session #{session_id} NOT recorded: session is " <>
            "untracked and the caller provided no session context"
        )

        :telemetry.execute(
          [:reactive_proxy, :websocket_recorder, :message_unattributable],
          %{count: 1},
          %{session_id: session_id}
        )

        {:noreply, state}

      session ->
        handle_record_message(state, session_id, session, direction, message_type, payload)
    end
  end

  @impl true
  def handle_cast({:recording_gap, session_ref, kind, reason}, state) do
    session_id = session_id_from_ref(session_ref)
    session = get_in(state, [:sessions, session_id]) || session_from_ref(session_ref)

    if session do
      # Off the recorder's hot path AND crash-isolated: the UPDATE runs in a
      # spawned writer (carrying `$callers` for sandbox visibility in tests)
      # so a DB hiccup can neither block message recording nor kill this
      # singleton.
      spawn_gap_writer(fn -> update_recording_gap_raw(session, kind, reason) end)
    else
      Logger.warning(
        "[WebSocketRecorder] recording gap (#{kind}) on session #{session_id} could not be " <>
          "stamped: session is untracked and the caller provided no session context"
      )
    end

    {:noreply, state}
  end

  defp spawn_gap_writer(fun) when is_function(fun, 0) do
    callers = [self() | Process.get(:"$callers", [])]

    spawn(fn ->
      Process.put(:"$callers", callers)

      try do
        fun.()
      rescue
        e ->
          Logger.error("[WebSocketRecorder] recording-gap update failed: #{inspect(e)}")
      catch
        kind, reason ->
          Logger.error("[WebSocketRecorder] recording-gap update #{kind}: #{inspect(reason)}")
      end
    end)

    :ok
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

  defp session_id_from_ref(%{session_id: session_id}), do: session_id
  defp session_id_from_ref(session_id) when is_binary(session_id), do: session_id

  # Build a minimal session view from the context carried on the cast —
  # exactly the fields the recording pipeline reads (`id`, `tenant_id`,
  # `upstream_url`). Only usable when the creator supplied the db id and
  # tenant; a bare session_id can't be attributed.
  defp session_from_ref(%{db_id: db_id, tenant_id: tenant_id} = ctx)
       when is_binary(db_id) and is_binary(tenant_id) do
    %{
      id: db_id,
      session_id: ctx.session_id,
      tenant_id: tenant_id,
      upstream_url: ctx[:upstream_url]
    }
  end

  defp session_from_ref(_), do: nil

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
    # Generate a unique message ID for file storage (before we create the DB record)
    message_id = Uniq.UUID.uuid7()

    {payload_attrs, is_truncated} =
      store_payload(payload, session.tenant_id, session.upstream_url, message_id)

    now = DateTime.utc_now()
    msg_type_string = to_string(message_type)
    opcode = opcode_for_message_type(msg_type_string)

    # Build message attributes for buffer
    message_attrs =
      Map.merge(
        %{
          id: message_id,
          session_id: session.id,
          tenant_id: session.tenant_id,
          direction: to_string(direction),
          message_type: msg_type_string,
          payload_size: payload_size,
          payload_preview: generate_preview(payload),
          sequence_number: sequence,
          is_truncated: is_truncated,
          timestamp: now,
          opcode: opcode,
          upstream_url: session.upstream_url
        },
        payload_attrs
      )

    # Build database record
    db_record = build_message_db_record(message_attrs, now)

    # Use the buffer for batched inserts (async, non-blocking)
    WebSocketMessageBuffer.record_message_async(db_record, message_attrs)
  end

  # Build raw database record for message
  defp build_message_db_record(attrs, now) do
    %{
      id: Ecto.UUID.dump!(attrs.id),
      session_id: dump_uuid(attrs.session_id),
      tenant_id: Ecto.UUID.dump!(attrs.tenant_id),
      direction: attrs.direction,
      message_type: attrs.message_type,
      opcode: attrs.opcode,
      payload_size: attrs.payload_size,
      payload_preview: attrs.payload_preview,
      payload_text: Map.get(attrs, :payload_text),
      payload_binary: Map.get(attrs, :payload_binary),
      payload_file_path: Map.get(attrs, :payload_file_path),
      payload_storage_type: Map.get(attrs, :payload_storage_type, "inline_text"),
      sequence_number: attrs.sequence_number,
      timestamp: now,
      is_truncated: attrs.is_truncated,
      is_masked: Map.get(attrs, :is_masked, false),
      is_compressed: Map.get(attrs, :is_compressed, false),
      is_fragmented: Map.get(attrs, :is_fragmented, false),
      inserted_at: now,
      updated_at: now
    }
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
    # Check if this is an Ash struct or a plain map (from buffered path)
    if ash_struct?(session) do
      # Traditional path: use Ash changeset
      changeset = Ash.Changeset.for_update(session, :connect, %{headers: headers})

      case Ash.update(changeset,
             tenant: session.tenant_id,
             actor: ReactiveProxy.SystemActor.new()
           ) do
        {:ok, session} ->
          # Broadcast session update to LiveView subscribers
          broadcast_session_updated(session)
          {:ok, session}

        {:error, error} ->
          Logger.error("Failed to update session connection: #{inspect(error)}")
          {:error, error}
      end
    else
      # Buffered path: use raw SQL update
      update_session_connected_raw(session, headers)
    end
  end

  # Check if the value is an Ash struct (has __meta__ field)
  defp ash_struct?(%{__meta__: _}), do: true
  defp ash_struct?(_), do: false

  # Raw SQL update for sessions created via buffer
  defp update_session_connected_raw(session, headers) do
    now = DateTime.utc_now()
    session_id_bin = Ecto.UUID.dump!(session.id)

    case do_connected_update(session_id_bin, now, headers) do
      {:ok, %{num_rows: 0}} ->
        # The session row is not in the DB yet — it was created via the async
        # buffer and the INSERT hasn't landed yet. Flush the buffer to guarantee
        # the row exists, then retry the UPDATE once.
        Logger.debug(
          "[WebSocketRecorder] Session #{session.id} not yet in DB, flushing buffer and retrying"
        )

        WebSocketSessionBuffer.flush()

        case do_connected_update(session_id_bin, now, headers) do
          {:ok, %{num_rows: 0}} ->
            Logger.error(
              "[WebSocketRecorder] Session #{session.id} not in DB even after buffer flush"
            )

            {:error, :session_not_found}

          {:ok, _} ->
            updated_session =
              Map.merge(session, %{status: "connected", connected_at: now, headers: headers})

            broadcast_session_updated(updated_session)
            {:ok, updated_session}

          {:error, error} ->
            Logger.error("Failed to update session connection (raw, retry): #{inspect(error)}")
            {:error, error}
        end

      {:ok, _} ->
        # Build updated session map for broadcast
        updated_session =
          Map.merge(session, %{
            status: "connected",
            connected_at: now,
            headers: headers
          })

        broadcast_session_updated(updated_session)
        {:ok, updated_session}

      {:error, error} ->
        Logger.error("Failed to update session connection (raw): #{inspect(error)}")
        {:error, error}
    end
  end

  defp do_connected_update(session_id_bin, now, headers) do
    TrafficRepo.query(
      """
      UPDATE websocket_sessions
      SET status = 'connected',
          connected_at = $1,
          headers = $2,
          updated_at = $1
      WHERE id = $3
      """,
      [now, headers, session_id_bin]
    )
  end

  defp update_session_stats(session, stats) do
    if ash_struct?(session) do
      changeset = Ash.Changeset.for_update(session, :update_stats, stats)

      case Ash.update(changeset,
             tenant: session.tenant_id,
             actor: ReactiveProxy.SystemActor.new()
           ) do
        {:ok, session} ->
          {:ok, session}

        {:error, error} ->
          Logger.error("Failed to update session stats: #{inspect(error)}")
          {:error, error}
      end
    else
      # Buffered path: use raw SQL update
      update_session_stats_raw(session, stats)
    end
  end

  defp update_session_stats_raw(session, stats) do
    now = DateTime.utc_now()

    case TrafficRepo.query(
           """
           UPDATE websocket_sessions
           SET bytes_sent = COALESCE($1, bytes_sent),
               bytes_received = COALESCE($2, bytes_received),
               messages_sent = COALESCE($3, messages_sent),
               messages_received = COALESCE($4, messages_received),
               updated_at = $5
           WHERE id = $6
           """,
           [
             stats[:bytes_sent],
             stats[:bytes_received],
             stats[:messages_sent],
             stats[:messages_received],
             now,
             Ecto.UUID.dump!(session.id)
           ]
         ) do
      {:ok, _} ->
        {:ok, session}

      {:error, error} ->
        Logger.error("Failed to update session stats (raw): #{inspect(error)}")
        {:error, error}
    end
  end

  # Gap visibility (L1.2): bump the skip counter / stamp the stop reason on
  # the session row. Raw SQL — works for both Ash-tracked and buffered
  # sessions; retries once through a buffer flush when the session INSERT
  # hasn't landed yet (same pattern as update_session_connected_raw/2).
  defp update_recording_gap_raw(session, kind, reason) do
    case do_recording_gap_update(session, kind, reason) do
      {:ok, %{num_rows: 0}} ->
        WebSocketSessionBuffer.flush()

        case do_recording_gap_update(session, kind, reason) do
          {:ok, %{num_rows: 0}} ->
            Logger.error(
              "[WebSocketRecorder] recording gap (#{kind}) not stamped: session " <>
                "#{session.id} not in DB even after buffer flush"
            )

          {:ok, _} ->
            :ok

          {:error, error} ->
            Logger.error(
              "[WebSocketRecorder] failed to stamp recording gap (retry): #{inspect(error)}"
            )
        end

      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error("[WebSocketRecorder] failed to stamp recording gap: #{inspect(error)}")
    end
  end

  defp do_recording_gap_update(session, :skip, _reason) do
    TrafficRepo.query(
      """
      UPDATE websocket_sessions
      SET messages_recording_skipped = COALESCE(messages_recording_skipped, 0) + 1,
          updated_at = $1
      WHERE id = $2
      """,
      [DateTime.utc_now(), Ecto.UUID.dump!(session.id)]
    )
  end

  defp do_recording_gap_update(session, :stopped, reason) do
    # COALESCE keeps the FIRST stop reason when both directions stop.
    TrafficRepo.query(
      """
      UPDATE websocket_sessions
      SET recording_stopped_reason = COALESCE(recording_stopped_reason, $1),
          updated_at = $2
      WHERE id = $3
      """,
      [reason, DateTime.utc_now(), Ecto.UUID.dump!(session.id)]
    )
  end

  defp close_session(session, code, reason, stats) do
    attrs =
      Map.merge(stats, %{
        close_code: code,
        close_reason: to_string(reason)
      })

    if ash_struct?(session) do
      changeset = Ash.Changeset.for_update(session, :close_session, attrs)

      case Ash.update(changeset,
             tenant: session.tenant_id,
             actor: ReactiveProxy.SystemActor.new()
           ) do
        {:ok, session} ->
          # Broadcast session update to LiveView subscribers
          broadcast_session_updated(session)
          {:ok, session}

        {:error, error} ->
          Logger.error("Failed to close session: #{inspect(error)}")
          {:error, error}
      end
    else
      # Buffered path: use raw SQL update
      close_session_raw(session, attrs)
    end
  end

  defp close_session_raw(session, attrs) do
    now = DateTime.utc_now()

    case TrafficRepo.query(
           """
           UPDATE websocket_sessions
           SET status = 'closed',
               disconnected_at = $1,
               close_code = $2,
               close_reason = $3,
               bytes_sent = COALESCE($4, bytes_sent),
               bytes_received = COALESCE($5, bytes_received),
               messages_sent = COALESCE($6, messages_sent),
               messages_received = COALESCE($7, messages_received),
               updated_at = $1
           WHERE id = $8
           """,
           [
             now,
             attrs[:close_code],
             attrs[:close_reason],
             attrs[:bytes_sent],
             attrs[:bytes_received],
             attrs[:messages_sent],
             attrs[:messages_received],
             Ecto.UUID.dump!(session.id)
           ]
         ) do
      {:ok, _} ->
        # Build updated session map for broadcast
        updated_session =
          Map.merge(session, %{
            status: "closed",
            disconnected_at: now,
            close_code: attrs[:close_code],
            close_reason: attrs[:close_reason]
          })

        broadcast_session_updated(updated_session)
        {:ok, updated_session}

      {:error, error} ->
        Logger.error("Failed to close session (raw): #{inspect(error)}")
        {:error, error}
    end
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
      # Payload too large - truncate and store inline (0 = no limit).
      # Note: Unlike BodyStorage which rejects with {:error, :body_too_large},
      # WebSocket messages are truncated because WS frames can't be rebuffered.
      (limit = max_body_size(tenant_id)) > 0 and payload_size > limit ->
        # Clamp to min(payload_size, inline_threshold) to avoid ArgumentError
        # when max_body_size < inline_threshold (e.g. tenant sets 32KB limit, threshold is 64KB)
        truncate_size = min(byte_size(masked_payload), inline_threshold())

        Logger.warning(
          "[WebSocketRecorder] Payload #{payload_size} bytes exceeds limit #{limit}; storing truncated to #{truncate_size} bytes"
        )

        truncated = binary_part(masked_payload, 0, truncate_size)
        store_inline(truncated, true)

      # Small payloads: store inline
      payload_size < inline_threshold() ->
        store_inline(masked_payload, false)

      # Large payloads: check if domain should use file storage
      should_store_to_file?(upstream_url, tenant_id) ->
        store_to_file(masked_payload, tenant_id, upstream_url, message_id, payload_size)

      # Large payload from non-listed domain - truncate to inline threshold
      true ->
        truncated = binary_part(masked_payload, 0, inline_threshold())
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
                truncated =
                  binary_part(payload, 0, min(byte_size(payload), inline_threshold()))

                store_inline(truncated, true)
            end

          {:error, reason} ->
            Logger.error(
              "[WebSocketRecorder] Failed to create directory #{dir}: #{inspect(reason)}"
            )

            # Fall back to truncated inline storage
            truncated =
              binary_part(payload, 0, min(byte_size(payload), inline_threshold()))

            store_inline(truncated, true)
        end

      {:error, reason} ->
        Logger.error("[WebSocketRecorder] Failed to ensure storage directory: #{inspect(reason)}")

        # Fall back to truncated inline storage
        truncated = binary_part(payload, 0, min(byte_size(payload), inline_threshold()))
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
end
