defmodule AlterneraProxy.Proxy.WebSocketSessionStatsSweeper do
  @moduledoc """
  Writes the live per-session WebSocket tallies to `websocket_sessions` in ONE
  bulk UPDATE per tick, instead of one UPDATE per session per N messages.

  `WebSocketRecorder` keeps the authoritative counters in the public ETS table
  `:websocket_recorder_counters` (bumped inline from the relay processes). Those
  counters used to be pushed to the row from the recorder itself — a
  `Task.start` doing a single-row UPDATE on every 10th recorded message, per
  session. Under WebSocket load that is hundreds of individual TrafficRepo
  checkouts per second for a display-only write, competing with the never-drop
  recording flushers for a pool they can already saturate on their own
  (observed: `DBConnection.ConnectionError{reason: :queue_timeout}` on the
  session-stats UPDATE during a load test).

  This process replaces all of that with a fixed cost: one snapshot of the
  counters table per tick, one statement per chunk of CHANGED sessions, at most
  one connection held at a time — the same whether five sessions are live or
  five thousand.

  ## Why this write may be dropped

  The counters are ABSOLUTE and MONOTONIC (`:ets.update_counter` accumulates;
  every write here sends whole values, never deltas). So:

    * A failed or skipped sweep loses nothing — the next sweep writes newer
      absolute values. There is no retry, no buffer, no parked rows. This is
      deliberately NOT the never-drop path (`docs/WS_RECORDER_DROP_RETHINK.md`):
      message and session ROWS must never be dropped, but a mid-session refresh
      of a counter column is pure display freshness.
    * `GREATEST` makes ordering irrelevant: a sweep that read before a close and
      lands after it cannot move a counter backwards.
    * The authoritative final tallies are written by the recorder's close path
      (`close_session/4`), which snapshots the same counters and then deletes
      the ETS row. This process never participates in closing a session.

  A session whose INSERT is still parked in `WebSocketSessionBuffer` simply
  matches zero rows and is picked up by a later tick.

  ## Configuration

      config :alternera_proxy, AlterneraProxy.Proxy.WebSocketSessionStatsSweeper,
        sweep_interval_ms: 1_000

  `sweep_interval_ms: :disabled` (anything non-integer) starts the process
  without a timer — it does no DB work at all until `sweep_now/0` is called.
  That is the test-env setting: a periodic sweep would query from this
  process, outside every test's ExUnit sandbox connection.
  """

  use GenServer
  require Logger

  alias AlterneraProxy.Proxy.RecordingBufferTables
  alias AlterneraProxy.Proxy.WebSocketRecorder
  alias AlterneraProxy.TrafficRepo

  @default_sweep_interval_ms 1_000

  # Sessions per UPDATE statement. The parameter count is fixed (seven) no
  # matter how many rows a statement carries, so this only bounds the array
  # size / the time a single connection is held.
  @chunk_size 1_000

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Run a sweep immediately and return `{:ok, sessions_written}`.

  Synchronous — used by tests (where the periodic timer is disabled) and
  available for manual operator pokes.
  """
  @spec sweep_now(timeout()) :: {:ok, non_neg_integer()}
  def sweep_now(timeout \\ 15_000) do
    GenServer.call(__MODULE__, :sweep_now, timeout)
  end

  # Server

  @impl true
  def init(_opts) do
    # The counters table is created and owned by RecordingBufferTables (on
    # WebSocketRecorder's behalf); assert rather than create, or a crash here
    # would delete the table under the relay processes writing it.
    RecordingBufferTables.ensure_tables!(WebSocketRecorder)

    {:ok, %{timer: schedule_sweep(), last: %{}}}
  end

  @impl true
  def handle_call(:sweep_now, _from, state) do
    {written, state} = sweep(state)
    {:reply, {:ok, written}, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    {_written, state} = sweep(state)
    {:noreply, %{state | timer: schedule_sweep()}}
  end

  # Internal

  defp schedule_sweep do
    interval = sweep_interval_ms()

    if is_integer(interval) do
      Process.send_after(self(), :sweep, interval)
    end
  end

  defp sweep_interval_ms do
    :alternera_proxy
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:sweep_interval_ms, @default_sweep_interval_ms)
  end

  # Reads the counters table, writes only what changed since the last sweep,
  # and returns the number of sessions sent to the DB together with the new
  # baseline. The baseline is rebuilt from the rows we actually saw, so ids
  # that left the table (closed sessions) drop out of state on their own.
  defp sweep(state) do
    rows = current_rows()
    changed = Enum.reject(rows, fn {session_id, stats} -> state.last[session_id] == stats end)

    written =
      changed
      |> Enum.chunk_every(@chunk_size)
      |> Enum.flat_map(&write_chunk/1)

    # The baseline tracks what the ROW is believed to hold, so ONLY sessions
    # the UPDATE actually matched go into it. Sessions still in ETS keep their
    # previous entry; a chunk that failed, or a session whose INSERT is still
    # parked in WebSocketSessionBuffer (matched nothing), keeps its stale entry
    # and is seen as changed again next tick — that is what makes it retried.
    # Sessions gone from ETS (closed) drop out because only ids seen this tick
    # are carried over.
    live_ids = Enum.map(rows, &elem(&1, 0))
    baseline = state.last |> Map.take(live_ids) |> Map.merge(Map.new(written))

    {length(written), %{state | last: baseline}}
  end

  # {session_id, {tenant_id_bin, row_id_bin, bytes_sent, bytes_received,
  #               messages_sent, messages_received}}
  #
  # Rows whose identity slots are nil are skipped: they were created by
  # `WebSocketRecorder.update_stats/3` (relay finalizer, session_id only) with
  # no message ever recorded, and the close that follows writes their tallies.
  defp current_rows do
    WebSocketRecorder.fold_counters_rows([], fn
      %{tenant_id: tenant_id, row_id: row_id} = row, acc
      when is_binary(tenant_id) and is_binary(row_id) ->
        [
          {row.session_id,
           {tenant_id, row_id, row.bytes_sent, row.bytes_received, row.messages_sent,
            row.messages_received}}
          | acc
        ]

      _row, acc ->
        acc
    end)
  rescue
    # The table is gone (recording island restarting) — nothing to sweep.
    ArgumentError -> []
  end

  # One statement per chunk, seven parameters regardless of row count: the arrays
  # keep the query text stable so Postgres reuses a single prepared plan.
  # Matching on (tenant_id, id) hits the partition key first — the table is LIST
  # partitioned by tenant_id — so each row is a primary-key hit in one partition.
  #
  # Returns the `{session_id, stats}` entries the UPDATE actually matched.
  # `RETURNING` is load-bearing, not decoration: a row count alone cannot say
  # WHICH sessions landed, and a session whose INSERT is still parked in the
  # session buffer matches nothing while the statement still succeeds. Marking
  # such a session as written would retire it from the diff, and if it then went
  # quiet its stats would never be written at all.
  defp write_chunk(chunk) do
    {tenant_ids, row_ids, sent, received, msg_sent, msg_received} = unzip_chunk(chunk)

    result =
      TrafficRepo.query(
        """
        UPDATE websocket_sessions AS s
        SET bytes_sent = GREATEST(s.bytes_sent, v.bytes_sent),
            bytes_received = GREATEST(s.bytes_received, v.bytes_received),
            messages_sent = GREATEST(s.messages_sent, v.messages_sent),
            messages_received = GREATEST(s.messages_received, v.messages_received),
            updated_at = $7
        FROM unnest($1::uuid[], $2::uuid[], $3::bigint[], $4::bigint[], $5::bigint[], $6::bigint[])
             AS v(tenant_id, id, bytes_sent, bytes_received, messages_sent, messages_received)
        WHERE s.tenant_id = v.tenant_id AND s.id = v.id
        RETURNING s.id
        """,
        [
          tenant_ids,
          row_ids,
          sent,
          received,
          msg_sent,
          msg_received,
          DateTime.utc_now()
        ]
      )

    case result do
      # Steady state is "every row matched", so compare counts before paying
      # for a MapSet and a full filter of the chunk. The set-based diff is only
      # needed when some sessions are still waiting on their INSERT.
      {:ok, %{rows: returned}} when length(returned) == length(chunk) ->
        chunk

      {:ok, %{rows: returned}} ->
        matched = MapSet.new(returned, fn [row_id] -> row_id end)
        Enum.filter(chunk, fn {_id, {_tid, row_id, _, _, _, _}} -> row_id in matched end)

      {:error, error} ->
        # Best-effort by design: the counters are absolute, so the next tick
        # writes newer values. Logged (never swallowed), not retried.
        Logger.warning(
          "[WebSocketSessionStatsSweeper] bulk stats update failed for #{length(chunk)} " <>
            "session(s), retrying on the next sweep: #{inspect(error)}"
        )

        []
    end
  end

  defp unzip_chunk(chunk) do
    Enum.reduce(chunk, {[], [], [], [], [], []}, fn {_session_id,
                                                     {tenant_id, row_id, bytes_sent,
                                                      bytes_received, messages_sent,
                                                      messages_received}},
                                                    {tids, rids, bs, br, ms, mr} ->
      {[tenant_id | tids], [row_id | rids], [bytes_sent | bs], [bytes_received | br],
       [messages_sent | ms], [messages_received | mr]}
    end)
  end
end
