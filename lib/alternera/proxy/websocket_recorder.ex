defmodule Alternera.Proxy.WebSocketRecorder do
  @moduledoc """
  Records WebSocket sessions and messages to the database.
  Manages active session tracking and statistics.

  ## Payload Storage

  Similar to HTTP exchange recording, WebSocket payloads are stored based on size
  and tenant configuration:

  - Small payloads (< inline threshold): Stored inline in the database
  - Large payloads (>= inline threshold) from domains in `save_large_payload_to_file_domains`: Stored to file
  - Large payloads (>= inline threshold) from other domains: Truncated to inline threshold and stored inline

  Thresholds are configured via proxy_defaults config (see `Alternera.Settings.Defaults`).
  """
  require Logger

  alias Alternera.BinarySlice
  alias Alternera.BodyStorage
  alias Alternera.DataRedactor
  alias Alternera.DataRedactor.Scope
  alias Alternera.Proxy.RecordingBufferTables
  alias Alternera.Proxy.WebSocketMessageBuffer
  alias Alternera.Proxy.WebSocketSession
  alias Alternera.Proxy.WebSocketSessionBuffer
  alias Alternera.RateLimiting.RateLimitChecker
  alias Alternera.Settings
  alias Alternera.Settings.Defaults
  alias Alternera.StorageUsage
  alias Alternera.TextCheck
  alias Alternera.TrafficRepo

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
    do: Alternera.Settings.get_storage_setting(tenant_id, :websocket_max_body_size_bytes)

  defp max_in_memory_sessions,
    do:
      :persistent_term.get(
        {__MODULE__, :max_in_memory_sessions},
        Defaults.websocket_max_in_memory_sessions()
      )

  # L3 (docs/design/WS_RECORDER_DROP_RETHINK.md): per-session recording counters
  # (sequence number, byte/message tallies) live in a public ETS table so
  # `record_message/4` runs ENTIRELY in the caller — the relay process — and
  # this singleton is off the per-message hot path. That deletes the W5.2
  # mailbox-cap drop: there is no recorder mailbox to protect, per-message
  # CPU (masking, previews, storage decisions) parallelizes across relay
  # processes, and what reaches the WebSocketMessageBuffer is the already
  # size-bounded db_record. Owned by RecordingBufferTables in the
  # application tree so counters survive recorder restarts.
  #
  # Row shape: {session_id, seq, bytes_sent, bytes_received,
  #             messages_sent, messages_received, tenant_id_bin, row_id_bin}
  #
  # Slots 7/8 carry the DUMPED (binary) `websocket_sessions` primary key —
  # (tenant_id, id) — so `WebSocketSessionStatsSweeper` can write the live
  # tallies straight from this table in one bulk UPDATE without a session
  # lookup. They are never touched by `:ets.update_counter` (it only writes
  # integer slots), so they keep whatever the inserting default put there;
  # `update_stats/3` can create a row before any message is recorded, in
  # which case they stay nil and the sweeper skips the row (the close path
  # still writes its final tallies).
  @counters_table :websocket_recorder_counters

  # Closes that arrived before their session row landed in the DB (the
  # register cast was dropped during a recorder restart AND the buffered
  # insert hadn't flushed yet). Parked here and re-applied by the periodic
  # retry tick once the row exists — a close must never be lost just because
  # it raced the session-buffer flush. Row shape:
  #   {session_id, code, reason, stats, enqueued_at_ms}
  @pending_closes_table :websocket_recorder_pending_closes
  @pending_close_retry_ms 5_000
  # Give up (loudly) after this long — a row that never lands can't be closed.
  @pending_close_max_age_ms :timer.hours(1)

  @doc false
  # Consumed by RecordingBufferTables (see L1.4), which creates (and owns)
  # these tables before this GenServer starts; init/1 asserts they exist.
  def ets_table_specs do
    [
      {@counters_table,
       [:named_table, :public, :set, {:write_concurrency, true}, {:read_concurrency, true}]},
      {@pending_closes_table, [:named_table, :public, :set]}
    ]
  end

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
    GenServer.call(__MODULE__, {:record_session, redact_session_attrs(attrs)})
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
    session_attrs = attrs |> redact_session_attrs() |> Map.merge(%{id: id, connected_at: now})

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
  @doc """
  What a freshly created session looks like, as plain values.

  One description of a new session, used twice: `build_db_record/2` dumps the
  uuids and adds the row timestamps on top of it for the raw insert, and
  `WebSocketSessionBuffer` broadcasts it as-is for the monitor's live stream.

  Those two used to be written out separately, and drifted — the broadcast
  omitted `inbound_connection_id`, so a live session could never match the
  monitor's Inbound Conn ID filter and only appeared on the next reload.
  Keep this a superset of `websocket_session_display_fields/0` in
  `AlterneraWeb.ProxyMonitor.WebSocketTab`, which is what that tab reads
  off a row.
  """
  def new_session_payload(attrs) do
    %{
      id: attrs.id,
      session_id: attrs.session_id,
      tenant_id: attrs.tenant_id,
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
      connected_at: attrs.connected_at,
      disconnected_at: nil,
      bytes_sent: 0,
      bytes_received: 0,
      messages_sent: 0,
      messages_received: 0,
      close_code: nil,
      close_reason: nil,
      inbound_connection_id: attrs[:inbound_connection_id],
      instance_id: Alternera.InstanceIdentity.id()
    }
  end

  @doc """
  The raw `websocket_sessions` row for a freshly created session.

  The insert counterpart of `new_session_payload/1`: the same values with the
  uuids dumped to binaries and the row timestamps added. It bypasses Ash, so
  its keys must match the table's columns exactly — an extra key fails the
  insert at run time, and a missing one silently stores a default.
  """
  def build_db_record(attrs, now) do
    attrs
    |> Map.put(:connected_at, now)
    |> new_session_payload()
    |> Map.merge(%{
      id: Ecto.UUID.dump!(attrs.id),
      tenant_id: Ecto.UUID.dump!(attrs.tenant_id),
      inbound_connection_id: dump_uuid(attrs[:inbound_connection_id]),
      inserted_at: now,
      updated_at: now
    })
  end

  @doc """
  Update session status to connected.
  """
  def record_connection(session_id, headers \\ %{}) do
    GenServer.cast(__MODULE__, {:update_connection, session_id, headers})
  end

  @doc """
  Record a WebSocket message.

  `session_ref` must be a session-context map (`session_id`, `db_id`,
  `tenant_id`, `upstream_url` — built by `Streaming.WebSocketUpgrade` at
  session creation). A bare `session_id` binary cannot be attributed and is
  counted as an unattributable loss (loudly — warning + telemetry).

  L3 (docs/design/WS_RECORDER_DROP_RETHINK.md): runs ENTIRELY in the caller's
  process — rate-limit check, per-session counters (ETS), masking, preview,
  storage-tier decision — then hands the size-bounded db_record to
  `WebSocketMessageBuffer`. There is no recorder-GenServer hop and NO drop
  path: per-message work parallelizes across relay processes, and the W5.2
  mailbox-cap shed is gone.

  `meta` comes from the streaming capture (`WebSocketFrameRecorder`):

    * `:total_size` — the TRUE on-wire (decoded) message size; `payload`
      is only the captured prefix (≤ the inline storage threshold).
    * `:truncated?` — the capture kept a prefix; recorded as
      `is_truncated` with the honest `payload_size`.
    * `:keep` — `payload` goes on past what is to be kept, which is its
      first `:keep` bytes: the rest is there for the redaction patterns
      only (`DataRedactor.redact_prefix/4`).

  `session_ref`'s `:redaction`, when present, holds the handshake's
  Configuration directives: their body patterns apply beside the tenant's,
  the request ones to `:client_to_server` messages and the response ones to
  `:server_to_client` messages.
  """
  def record_message(session_ref, direction, message_type, payload, meta \\ %{}) do
    case session_from_ref(session_ref) do
      nil ->
        session_id = session_id_from_ref(session_ref)

        Logger.warning(
          "[WebSocketRecorder] message on session #{session_id} NOT recorded: " <>
            "the caller provided no session context"
        )

        :telemetry.execute(
          [:alternera, :websocket_recorder, :message_unattributable],
          %{count: 1},
          %{session_id: session_id}
        )

        :ok

      session ->
        do_record_message(session, direction, message_type, payload, meta)
    end
  end

  @doc """
  Whether messages of `direction` on the session of `session_ref` have
  redaction patterns to apply, by the tenant's settings as they are now.
  """
  @spec redacts?(map() | String.t() | nil, :client_to_server | :server_to_client) :: boolean()
  def redacts?(session_ref, direction) do
    case session_from_ref(session_ref) do
      nil -> false
      session -> session |> redaction_scope() |> Scope.active?(redaction_side(direction))
    end
  end

  defp do_record_message(session, direction, message_type, payload, meta) do
    if RateLimitChecker.manually_paused?(session.tenant_id, :websocket) do
      # An admin's manual WS-recording pause must skip messages even when the
      # tenant has rate_limit_enabled: false — check_websocket_limit/1
      # short-circuits to {:ok, :record} for such tenants without consulting the
      # mode table. Mirrors the HTTP path (Streaming.Recording.rate_limit_admits?).
      # Bytes still count toward session totals, matching the rate-limited branch.
      Logger.debug(
        "[WebSocketRecorder] skipping message on session #{session.session_id}: " <>
          "manual recording pause active for tenant #{session.tenant_id}"
      )

      total_size = Map.get(meta, :total_size) || byte_size(payload)
      _ = bump_counters(session, direction, total_size, false)
      :ok
    else
      do_record_message_admitted(session, direction, message_type, payload, meta)
    end
  end

  defp do_record_message_admitted(session, direction, message_type, payload, meta) do
    case RateLimitChecker.check_websocket_limit(session.tenant_id) do
      {:ok, :record} ->
        total_size = Map.get(meta, :total_size) || byte_size(payload)
        truncated? = Map.get(meta, :truncated?, false)
        seq = bump_counters(session, direction, total_size, true)

        # Redact once, before the preview and the stored form are cut from
        # the payload, so neither carries a value the patterns remove.
        # Redaction is the only write-time substitution: masking is a display
        # filter, applied when the payload is shown (the messages tab, the
        # MCP search tool), never here.
        payload = redact_payload(payload, session, direction, meta)

        record_message_async(
          session,
          direction,
          message_type,
          payload,
          total_size,
          truncated?,
          seq
        )

        :ok

      {:error, :rate_limited, reason} ->
        Logger.warning(
          "[WebSocketRecorder] Rate limited for tenant #{session.tenant_id}: #{reason}"
        )

        # Bytes still count toward session totals; the message row is a
        # tenant-configured skip (visible via rate-limit events, L2).
        total_size = Map.get(meta, :total_size) || byte_size(payload)
        _ = bump_counters(session, direction, total_size, false)
        :ok
    end
  end

  # Atomically bump the per-session counters. Returns the new sequence
  # number for recorded messages (0 for byte-only bumps). Runs in the relay
  # process — ETS update_counter keeps c2s/s2c (separate processes) atomic.
  defp bump_counters(session, direction, payload_size, count_message?) do
    ops =
      case {direction, count_message?} do
        {:client_to_server, true} -> [{2, 1}, {4, payload_size}, {6, 1}]
        {:client_to_server, false} -> [{4, payload_size}]
        {:server_to_client, true} -> [{2, 1}, {3, payload_size}, {5, 1}]
        {:server_to_client, false} -> [{3, payload_size}]
        _ -> []
      end

    case ops do
      [] ->
        0

      _ ->
        results = bump_existing_or_create(session, ops)
        if count_message?, do: hd(results), else: 0
    end
  end

  # The 3-arg form first: it needs no default tuple, and building one costs two
  # `Ecto.UUID.dump!/1` parses that only the FIRST message of a session can
  # use. On a path targeted at 1000+ msg/s and dominated by long-lived
  # sessions, paying that on every message is pure waste. `update_counter/3`
  # raises when the row is absent, which is exactly the create case.
  # The rescue covers the ETS call and NOTHING else: a `rescue` does not catch
  # what its own clause raises, so `new_counters_row/1` — which parses UUIDs
  # and can raise on its own — stays outside it rather than sitting under a
  # structure that reads as if it were handled.
  #
  # `update_counter/3` raises ArgumentError for an absent row — the create
  # case — but ALSO for a row whose counter slots are not integers, and the
  # two must not be conflated: treating corruption as "create" would paper
  # over it forever. They are told apart by CONSTRUCTION, never by looking the
  # key up again. This table is public and written by both relay directions,
  # by `update_stats/3`, and deleted by the recorder on close, so a key that
  # was absent during the bump can exist a microsecond later — a `:ets.member`
  # check therefore reports the FIRST message of a session as a corrupted row
  # (and, by re-raising, loses the frame) whenever the two directions open
  # together.
  defp bump_existing_or_create(session, ops) do
    :ets.update_counter(@counters_table, session.session_id, ops)
  rescue
    ArgumentError ->
      # Absent, or corrupt: the 4-arg form settles it without a second look.
      # It ignores the default when the row exists, so it absorbs the create
      # race; if it raises too, the row is really there and really unbumpable.
      create_and_bump(session, ops)
  end

  defp create_and_bump(session, ops) do
    bump_with_default(session.session_id, ops, new_counters_row(session))
  end

  defp bump_with_default(session_id, ops, default) do
    :ets.update_counter(@counters_table, session_id, ops, default)
  rescue
    error in ArgumentError ->
      Logger.error(
        "[WebSocketRecorder] counters row for session #{session_id} exists but could not be " <>
          "bumped — corrupted row shape? #{Exception.message(error)}"
      )

      reraise error, __STACKTRACE__
  end

  # Slots 7/8 are set once, by whichever bump creates the row: the sweeper
  # needs the partition key (tenant_id) AND the row id to target the right
  # partition without a lookup.
  defp new_counters_row(session) do
    {session.session_id, 0, 0, 0, 0, 0, dump_uuid(session.tenant_id),
     dump_uuid(Map.get(session, :id))}
  end

  @doc false
  # THE decoder for a @counters_table row. Both readers of this table — the
  # snapshot below and WebSocketSessionStatsSweeper — go through here, so the
  # row shape is a single compile-checked contract rather than two positional
  # matches kept in step by comment. A shape change breaks this one clause
  # loudly instead of silently diverging (the sweeper would otherwise drop
  # every row and report success forever).
  def decode_counters_row(
        {session_id, seq, bytes_sent, bytes_received, messages_sent, messages_received, tenant_id,
         row_id}
      ) do
    %{
      session_id: session_id,
      seq: seq,
      bytes_sent: bytes_sent,
      bytes_received: bytes_received,
      messages_sent: messages_sent,
      messages_received: messages_received,
      tenant_id: tenant_id,
      row_id: row_id
    }
  end

  @doc false
  # Folds every counters row through `decode_counters_row/1`. Lives here
  # because this module owns the table.
  def fold_counters_rows(acc, fun) when is_function(fun, 2) do
    :ets.foldl(fn row, inner -> fun.(decode_counters_row(row), inner) end, acc, @counters_table)
  end

  defp counters_snapshot(session_id) do
    case :ets.lookup(@counters_table, session_id) do
      [row] ->
        row
        |> decode_counters_row()
        |> Map.take([:bytes_sent, :bytes_received, :messages_sent, :messages_received])

      [] ->
        %{}
    end
  end

  @doc """
  Record session closure.
  """
  def record_close(session_id, code, reason) do
    GenServer.cast(__MODULE__, {:record_close, session_id, code, reason})
  end

  @doc """
  Stamp `recording_stopped_reason` on the session row when the frame
  recorder stops for the rest of the session (malformed stream, PMD inflate
  failure/bomb). Gap visibility — L1.2, docs/design/WS_RECORDER_DROP_RETHINK.md.
  """
  def record_recording_stopped(session_ref, reason) when is_binary(reason) do
    GenServer.cast(__MODULE__, {:recording_gap, session_ref, :stopped, reason})
  end

  @doc """
  Get session statistics (live, from the counters table).
  """
  def get_session_stats(session_id) do
    counters_snapshot(session_id)
  end

  @doc """
  Add relay-level byte totals to a session's counters. Inline ETS bump (L3)
  — no GenServer hop.
  """
  def update_stats(session_id, bytes_sent, bytes_received) do
    # No session struct here (the relay finalizer knows only the session_id),
    # so identity slots stay nil — see @counters_table. A row created here is
    # invisible to the sweeper; the close that follows writes the final row.
    default = {session_id, 0, 0, 0, 0, 0, nil, nil}

    :ets.update_counter(
      @counters_table,
      session_id,
      [{3, bytes_sent}, {4, bytes_received}],
      default
    )

    :ok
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

    RecordingBufferTables.ensure_tables!(__MODULE__)

    # Re-apply closes that a previous incarnation parked (the table is owned
    # by RecordingBufferTables, so they survive recorder restarts).
    schedule_pending_close_retry()

    # L3: per-session counters/stats moved to the @counters_table ETS —
    # this state holds session lifecycle tracking only.
    {:ok, %{sessions: %{}}}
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
          {:reply, {:ok, session}, put_in(state, [:sessions, session.session_id], session)}

        {:error, reason} = error ->
          Logger.error("Failed to record WebSocket session: #{inspect(reason)}")
          {:reply, error, state}
      end
    end
  end

  @impl true
  def handle_call({:cleanup_stale_memory, session_ids}, _from, state) do
    initial_count = map_size(state.sessions)

    new_state =
      Enum.reduce(session_ids, state, fn session_id, acc ->
        :ets.delete(@counters_table, session_id)
        update_in(acc, [:sessions], &Map.delete(&1, session_id))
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

      # The full new-session payload, not a subset: every connect and close
      # update merges into this map and broadcasts the result, and the
      # monitor's Sessions tab renders it as the row. A five-key map made
      # the first live update crash the monitor on `session.upstream_host`.
      # The two recording-gap fields are not columns the raw insert sets, so
      # they are added here at their resource defaults.
      session =
        session_attrs
        |> new_session_payload()
        |> Map.merge(%{messages_recording_skipped: 0, recording_stopped_reason: nil})

      {:noreply, put_in(state, [:sessions, session_id], session)}
    end
  end

  @impl true
  def handle_cast({:update_connection, session_id, headers}, state) do
    if session = get_in(state, [:sessions, session_id]) do
      headers = DataRedactor.redact_headers(headers || %{}, session.tenant_id)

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

  @impl true
  def handle_cast({:record_close, session_id, code, reason}, state) do
    # Try to get session from memory first
    session = get_in(state, [:sessions, session_id])

    # L3: live counters ride the ETS table, not GenServer state.
    stats = counters_snapshot(session_id)

    # If not in memory, try to load from database
    session = session || lookup_session_db(session_id)

    # Both memory and DB missed: the row may be sitting unflushed in the
    # session buffer (register cast dropped during a recorder restart).
    # Flush the buffer and retry the lookup once before parking the close.
    session =
      session ||
        case flush_session_buffer_safely() do
          :ok -> lookup_session_db(session_id)
          _ -> nil
        end

    if session do
      case close_session(session, code, reason, stats) do
        {:ok, _updated_session} ->
          # Remove from active sessions (if it was in memory) + counters
          :ets.delete(@counters_table, session_id)
          {:noreply, update_in(state, [:sessions], &Map.delete(&1, session_id))}

        {:error, reason} ->
          Logger.error("Failed to close session #{session_id}: #{inspect(reason)}")
          {:noreply, state}
      end
    else
      # Park the close for the retry tick: the buffered insert will land on
      # its own cadence, and the close must not be lost to that race.
      # Snapshot the counters now and drop the counters row, mirroring the
      # success path.
      Logger.warning(
        "Session #{session_id} not in memory or database at close time — " <>
          "parking close for retry (buffered insert may not have landed yet)"
      )

      :ets.insert(
        @pending_closes_table,
        {session_id, code, reason, stats, System.monotonic_time(:millisecond)}
      )

      :ets.delete(@counters_table, session_id)
      {:noreply, update_in(state, [:sessions], &Map.delete(&1, session_id))}
    end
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
      upstream_url: ctx[:upstream_url],
      redaction: ctx[:redaction] || %{}
    }
  end

  defp session_from_ref(_), do: nil

  # L3: builds the db_record IN THE CALLER (relay) process — masking,
  # preview generation, and the storage-tier decision all happen here, then
  # only the size-bounded record crosses to the buffer.
  #
  # `payload` is the streaming capture's PREFIX (≤ inline threshold), redacted;
  # `total_size` is the true decoded message size and `capture_truncated?`
  # whether bytes beyond the prefix were counted-but-not-kept.
  defp record_message_async(
         session,
         direction,
         message_type,
         payload,
         total_size,
         capture_truncated?,
         sequence
       ) do
    # Generate a unique message ID for file storage (before we create the DB record)
    message_id = Uniq.UUID.uuid7()

    msg_type_string = to_string(message_type)
    text? = msg_type_string == "text"

    # The capture keeps a prefix by bytes, which can end inside a character.
    payload =
      if text? and capture_truncated? and is_binary(payload),
        do: BinarySlice.whole_characters(payload),
        else: payload

    {payload_attrs, storage_truncated?} =
      store_payload(payload, text?, session.tenant_id, session.upstream_url, message_id)

    now = DateTime.utc_now()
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
          payload_size: total_size,
          payload_preview: generate_preview(payload, text?),
          sequence_number: sequence,
          is_truncated: capture_truncated? or storage_truncated?,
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

  # Private functions

  defp create_session(attrs) do
    # Extract tenant_id for multi-tenant context
    tenant_id = Map.get(attrs, :tenant_id)

    Logger.debug(
      "Creating WebSocket session #{inspect(attrs[:session_id])} for tenant #{inspect(tenant_id)}"
    )

    # Ensure tenant_id is in the attributes for the changeset
    attrs_with_tenant = Map.put(attrs, :tenant_id, tenant_id)

    changeset = Ash.Changeset.for_create(WebSocketSession, :create, attrs_with_tenant)

    case Ash.create(changeset, tenant: tenant_id, actor: Alternera.SystemActor.new()) do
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
             actor: Alternera.SystemActor.new()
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

        with :ok <- flush_session_buffer_safely() do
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

  # Gap visibility (L1.2): stamp the stop reason on the session row. Raw SQL — works for both Ash-tracked and buffered
  # sessions; retries once through a buffer flush when the session INSERT
  # hasn't landed yet (same pattern as update_session_connected_raw/2).
  defp update_recording_gap_raw(session, kind, reason) do
    case do_recording_gap_update(session, kind, reason) do
      {:ok, %{num_rows: 0}} ->
        with :ok <- flush_session_buffer_safely() do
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
        end

      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error("[WebSocketRecorder] failed to stamp recording gap: #{inspect(error)}")
    end
  end

  # The session-buffer flush is a synchronous call into a process that is
  # itself doing bulk DB work; under a saturated TrafficRepo it can exceed the
  # 30s call timeout. That timeout MUST NOT crash the recorder: under the
  # proxy supervisor's :rest_for_one, a WebSocketRecorder crash restarts every
  # later child — including HttpProxyServer, which closes the listen socket.
  # Observed 2026-07-08: a post-load-test DB storm crashed the recorder this
  # way and turned into a ~5s econnrefused window on port 8888 that zeroed a
  # whole load-test scenario. Recording may degrade; the data plane must not.
  # The buffer still lands its inserts on its own cadence, so skipping the
  # flush only delays (not loses) the row this caller wanted to update.
  @impl true
  def handle_info(:retry_pending_closes, state) do
    if :ets.info(@pending_closes_table, :size) > 0 do
      drain_pending_closes()
    end

    schedule_pending_close_retry()
    {:noreply, state}
  end

  defp lookup_session_db(session_id) do
    case WebSocketSession.get_by_session_id(session_id, actor: Alternera.SystemActor.new()) do
      {:ok, db_session} -> db_session
      _ -> nil
    end
  end

  defp schedule_pending_close_retry do
    Process.send_after(self(), :retry_pending_closes, @pending_close_retry_ms)
  end

  # Applies parked closes whose session row has since landed in the DB.
  # Rows that never land are dropped LOUDLY after @pending_close_max_age_ms
  # — at that point the insert itself failed, which the session buffer
  # already reported.
  defp drain_pending_closes do
    now = System.monotonic_time(:millisecond)

    for {session_id, code, reason, stats, enqueued_at} = row <-
          :ets.tab2list(@pending_closes_table) do
      cond do
        session = lookup_session_db(session_id) ->
          case close_session(session, code, reason, stats) do
            {:ok, _} ->
              Logger.info("[WebSocketRecorder] applied parked close for session #{session_id}")
              :ets.delete_object(@pending_closes_table, row)

            {:error, close_error} ->
              Logger.error(
                "[WebSocketRecorder] parked close for #{session_id} failed, keeping: " <>
                  inspect(close_error)
              )
          end

        now - enqueued_at > @pending_close_max_age_ms ->
          Logger.error(
            "[WebSocketRecorder] giving up on parked close for session #{session_id}: " <>
              "session row never appeared in the database"
          )

          :ets.delete_object(@pending_closes_table, row)

        true ->
          # Row not in DB yet — keep waiting for the buffer to land it.
          :ok
      end
    end

    :ok
  end

  defp flush_session_buffer_safely do
    WebSocketSessionBuffer.flush()
    :ok
  catch
    :exit, reason ->
      Logger.warning(
        "[WebSocketRecorder] session-buffer flush failed (#{inspect(reason)}) — " <>
          "skipping the dependent row update; the buffered insert lands on its own cadence"
      )

      {:error, :buffer_flush_timeout}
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
             actor: Alternera.SystemActor.new()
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
           RETURNING bytes_sent, bytes_received, messages_sent, messages_received,
                     messages_recording_skipped, recording_stopped_reason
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
      {:ok, %{rows: rows}} ->
        updated_session =
          session
          |> Map.merge(%{
            status: "closed",
            disconnected_at: now,
            close_code: attrs[:close_code],
            close_reason: attrs[:close_reason]
          })
          |> Map.merge(closed_row_fields(rows, attrs))

        broadcast_session_updated(updated_session)
        {:ok, updated_session}

      {:error, error} ->
        Logger.error("Failed to close session (raw): #{inspect(error)}")
        {:error, error}
    end
  end

  # The closed row's totals and recording-gap stamps, as the UPDATE left
  # them. The tracked session holds neither: its counters start at zero and
  # the gap stamps are written to the row only, by the gap writer, so a
  # broadcast built from it showed a closed session with 0 messages and no
  # "not recorded" count. With no row updated, the counters mirror the
  # UPDATE's COALESCE instead: a nil keeps what the session already holds.
  defp closed_row_fields([[bytes_sent, bytes_received, sent, received, skipped, stopped]], _) do
    %{
      bytes_sent: bytes_sent,
      bytes_received: bytes_received,
      messages_sent: sent,
      messages_received: received,
      messages_recording_skipped: skipped,
      recording_stopped_reason: stopped
    }
  end

  defp closed_row_fields([], attrs) do
    attrs
    |> Map.take([:bytes_sent, :bytes_received, :messages_sent, :messages_received])
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp opcode_for_message_type("text"), do: 1
  defp opcode_for_message_type("binary"), do: 2
  defp opcode_for_message_type("close"), do: 8
  defp opcode_for_message_type("ping"), do: 9
  defp opcode_for_message_type("pong"), do: 10
  defp opcode_for_message_type(_), do: nil

  defp dump_uuid(nil), do: nil
  defp dump_uuid(uuid) when is_binary(uuid), do: Ecto.UUID.dump!(uuid)

  defp generate_preview(payload, text?) when is_binary(payload) do
    if storable_text?(payload, text?) do
      # `String.slice/3` counts graphemes, not bytes, so it stays — but its
      # result is a sub-binary of `payload`, and this preview is parked in the
      # `:websocket_message_buffer` ETS row and broadcast into the messages
      # tab. Detaching keeps the captured payload (up to the inline threshold)
      # from being held alive by 500 bytes of preview.
      payload |> String.slice(0, 500) |> BinarySlice.detach()
    else
      "[Binary data: #{byte_size(payload)} bytes]"
    end
  end

  defp generate_preview(_, _text?), do: nil

  # Whether a payload is kept in the text columns, which is where the
  # tenant's masking and the search look. A text frame is, whatever control
  # characters it holds (SignalR ends every message with 0x1E), unless
  # PostgreSQL's text cannot hold it: a NUL, or bytes that are not UTF-8.
  # A binary frame is only when it reads as text.
  defp storable_text?(payload, true),
    do: TextCheck.utf8?(payload) and not String.contains?(payload, <<0>>)

  defp storable_text?(payload, false), do: TextCheck.printable?(payload)

  # The handshake as the session row stores it: the request headers, the
  # query parameters and the URL's query redacted by the tenant's lists,
  # as an HTTP exchange's are (`Streaming.Recording`).
  defp redact_session_attrs(%{tenant_id: tenant_id} = attrs) do
    attrs
    |> update_present(:headers, &DataRedactor.redact_headers(&1, tenant_id))
    |> update_present(:query_params, &DataRedactor.redact_query_params(&1, tenant_id))
    |> update_present(:upstream_url, &DataRedactor.redact_url_query(&1, tenant_id))
  end

  defp redact_session_attrs(attrs), do: attrs

  defp update_present(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} when not is_nil(value) -> Map.put(map, key, fun.(value))
      _ -> map
    end
  end

  # Every message gets the body patterns of its side applied (the tenant's
  # and the handshake's Configuration steps'), as the HTTP recorder redacts a
  # decompressed body, whatever its bytes:
  # the patterns are byte-mode regexes. Skipping a payload that is not
  # printable stored secrets in clear whenever a message carried one control
  # character (SignalR ends every message with 0x1E) or its capture prefix
  # was cut inside a multi-byte character.
  defp redact_payload(payload, session, direction, meta) when is_binary(payload) do
    keep = Map.get(meta, :keep) || byte_size(payload)
    DataRedactor.redact_prefix(payload, keep, redaction_scope(session), redaction_side(direction))
  end

  defp redact_payload(payload, _session, _direction, _meta), do: payload

  # Built per message: a session may last for days, and its messages follow
  # the tenant's settings as they are when each one is recorded.
  defp redaction_scope(session), do: DataRedactor.scope(session.tenant_id, session.redaction)

  defp redaction_side(:client_to_server), do: :request
  defp redaction_side(:server_to_client), do: :response
  defp redaction_side(_unknown), do: :both

  # Store payload based on size and settings.
  # For large payloads from domains in save_large_payload_to_file_domains, stores to file.
  # Otherwise, stores inline (truncating if necessary).
  defp store_payload(payload, text?, tenant_id, upstream_url, message_id)
       when is_binary(payload) do
    payload_size = byte_size(payload)

    cond do
      # Payload too large - truncate and store inline (0 = no limit).
      # An HTTP body over its limit keeps its first `limit` bytes
      # (BodyStorage.store_body/10, BodyTee's :max_size); a message keeps
      # only the inline threshold's worth.
      (limit = max_body_size(tenant_id)) > 0 and payload_size > limit ->
        # Clamp to min(payload_size, inline_threshold) to avoid ArgumentError
        # when max_body_size < inline_threshold (e.g. tenant sets 32KB limit, threshold is 64KB)
        truncate_size = min(payload_size, inline_threshold())

        Logger.warning(
          "[WebSocketRecorder] Payload #{payload_size} bytes exceeds limit #{limit}; storing truncated to #{truncate_size} bytes"
        )

        truncated = binary_part(payload, 0, truncate_size)
        store_inline(truncated, text?, true)

      # Small payloads: store inline
      payload_size < inline_threshold() ->
        store_inline(payload, text?, false)

      # Large payloads: check if domain should use file storage
      # and that the tenant and the disk have room for it
      should_store_to_file?(upstream_url, tenant_id) and
          StorageUsage.claim(tenant_id, payload_size) == :ok ->
        store_to_file(payload, text?, tenant_id, upstream_url, message_id, payload_size)

      # Large payload from non-listed domain - truncate to inline threshold
      true ->
        truncated = binary_part(payload, 0, inline_threshold())
        store_inline(truncated, text?, true)
    end
  end

  defp store_payload(_, _, _, _, _), do: {%{payload_storage_type: "inline_text"}, false}

  # Store payload inline in database
  defp store_inline(payload, text?, is_truncated) do
    payload = if text? and is_truncated, do: BinarySlice.whole_characters(payload), else: payload

    if storable_text?(payload, text?) do
      {%{payload_text: payload, payload_storage_type: "inline_text"}, is_truncated}
    else
      {%{payload_binary: payload, payload_storage_type: "inline_binary"}, is_truncated}
    end
  end

  # Store payload to file on disk
  defp store_to_file(payload, text?, tenant_id, upstream_url, message_id, payload_size) do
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

                StorageUsage.release(tenant_id, payload_size)

                # Fall back to truncated inline storage
                truncated =
                  binary_part(payload, 0, min(byte_size(payload), inline_threshold()))

                store_inline(truncated, text?, true)
            end

          {:error, reason} ->
            Logger.error(
              "[WebSocketRecorder] Failed to create directory #{dir}: #{inspect(reason)}"
            )

            StorageUsage.release(tenant_id, payload_size)

            # Fall back to truncated inline storage
            truncated =
              binary_part(payload, 0, min(byte_size(payload), inline_threshold()))

            store_inline(truncated, text?, true)
        end

      {:error, reason} ->
        Logger.error("[WebSocketRecorder] Failed to ensure storage directory: #{inspect(reason)}")
        StorageUsage.release(tenant_id, payload_size)

        # Fall back to truncated inline storage
        truncated = binary_part(payload, 0, min(byte_size(payload), inline_threshold()))
        store_inline(truncated, text?, true)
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
  # Path: tenants/<tenant_id>/ws/<year>/<month>/<day>/<message_id>_<endpoint>.dat
  #
  # The directory comes from `BodyStorage.date_dir/3` so that
  # `Partition.FileCleanup` sweeps these payloads when a websocket_messages
  # partition is dropped or truncated.
  defp generate_file_path(tenant_id, upstream_url, message_id) do
    dir = BodyStorage.date_dir(tenant_id, Date.utc_today(), "ws")

    # Extract endpoint from URL for meaningful filename
    endpoint = BodyStorage.extract_endpoint_from_url(upstream_url)
    filename = "#{message_id}_#{endpoint}.dat"

    Path.join(dir, filename)
  end

  # Broadcast helper functions for real-time updates

  # Live-tail freshness gate (StreamBuffer.fresh?/1): session creates
  # processed late (this GenServer's cast mailbox under a connection burst)
  # must not stream as new. Session UPDATES stay ungated on purpose — a
  # live close of an hour-old session is genuinely fresh news, and updates
  # are keyed in-place in the UI rather than prepended.
  defp broadcast_session_created(session) do
    if Alternera.StreamBuffer.fresh?(Map.get(session, :connected_at)) do
      tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(session.tenant_id)
      stream_type = Alternera.StreamTypes.websocket_sessions(tenant_id_str)

      Alternera.StreamBuffer.add_message(
        stream_type,
        {:websocket_session_created, session},
        %{tenant_id: tenant_id_str}
      )
    else
      :ok
    end
  end

  defp broadcast_session_updated(session) do
    tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(session.tenant_id)
    stream_type = Alternera.StreamTypes.websocket_sessions(tenant_id_str)

    Alternera.StreamBuffer.add_message(
      stream_type,
      {:websocket_session_updated, session},
      %{tenant_id: tenant_id_str}
    )
  end
end
