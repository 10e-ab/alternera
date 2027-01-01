defmodule Alternera.Proxy.ConnectionBuffer do
  @moduledoc """
  Buffer for the rows of `inbound_connections` and `outbound_connections`,
  drained by the same flusher as `ExchangeBuffer` (`RecordingFlusher`).

  `ConnectionRecorder` queues a connection's row when it opens, and every later
  change to it (the auth stamp, a client's HTTP/2 settings, its refused
  streams, the close) as a change beside it. A connection that closes before
  its row is written becomes one complete row, and no update.

  ## Two tables

  Rows wait in `:connection_buffer`, changes in `:connection_buffer_changes`. A
  change is never written into a waiting row: one that came between the
  flusher's read of the row and its delete would be lost with it, and the
  connection would read as open for good. Kept apart, it is still there when
  the row has left, and is an update in the next pass. A pass deletes exactly
  the changes it has written.

  Both tables are keyed by the connection's id, which is what the flusher hands
  out: one task at a time has an id, and it writes the row with its changes, or
  the changes alone when the row is in the database already. So the changes of a
  connection are applied in the order they were queued.

  ## To disk

  A row that goes to the recording spool takes its changes with it. Changes that
  come after it follow it there for as long as the row is on disk
  (`:connection_buffer_on_disk`): in the database they would find no row, and
  be dropped. `RecordingSpool.Store` applies them in that order with
  `store_changes/2`.

  ## What a change may do

  A close is always written. Any other change is for an open connection only,
  and a count of refused streams never goes down. Changes to rows in the
  database go as one `UPDATE … FROM unnest(…)` per table, where a field that a
  connection does not change is null and keeps what the row has.

  The live event of a close goes out when the close is durable, since the
  Connections tab answers it by reading the row, or when the database has
  refused it for good.

  ## The watermark

  `hold_producer/1` holds the process of a new client connection as
  `ExchangeBuffer.hold_producer/1` holds one with an exchange, by the same
  rules (`RecordingWatermark`). A connection to an upstream counts towards the
  marks but is not held: one process serves many requests there. Changes are
  never held or shed, since their connection is recorded already.

  ## Configuration (`config :alternera, :connection_buffer`)
  - `flush_interval_ms`: ms between drain passes when idle (default: 100)
  - `flush_batch_size`: most connections per statement (default: 500)
  - `copy_min_rows`: rows from which a batch goes with `COPY` (default: 20)
  - `flush_concurrency`: concurrent statements (default: 4)
  - `max_rows_per_tick`: connections picked at a time (default: 5000)
  - `high_water_rows`: depth above which producers are held (default: 200000)
  - `low_water_rows`: depth above which a tenant over its share is held
    (default: 100000)
  """

  @behaviour Alternera.Proxy.RecordingFlusher

  require Logger

  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.Proxy.RecordingBufferTables
  alias Alternera.Proxy.RecordingFlusher
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.RecordingSpool
  alias Alternera.Proxy.RecordingWatermark
  alias Alternera.Settings.Defaults
  alias Alternera.TrafficRepo

  @typedoc "The connection table a row or change is for."
  @type table :: :inbound | :outbound

  @typedoc """
  A change to a connection's row, its fields as the columns take them:

    * `{:close, fields, tenant_id, event}`, with the tenant as a dumped UUID or
      nil when the caller does not know it, and the live event to send;
    * `{:open_only, fields, label}`, dropped when the connection is closed.
  """
  @type change ::
          {:close, map(), binary() | nil, tuple()} | {:open_only, map(), String.t()}

  @rows :connection_buffer
  @changes :connection_buffer_changes
  @tenant_rows :connection_buffer_tenant_rows
  # `{id, tenant_id}` of each connection whose row is on disk and not yet in the
  # database: its later changes go to disk after it.
  @on_disk :connection_buffer_on_disk

  # The columns a change can set, with their types. `disconnected_at`,
  # `streams_refused_count` and its reasons have rules of their own in the
  # statement (`update_sql/1`).
  @columns %{
    inbound: [
      disconnected_at: "timestamp",
      updated_at: "timestamp",
      close_reason: "text",
      total_request_count: "bigint",
      bytes_sent: "bigint",
      bytes_received: "bigint",
      streams_refused_count: "bigint",
      streams_refused_reasons: "jsonb",
      time_to_first_request_ms: "bigint",
      idle_ms_at_close: "bigint",
      client_max_concurrent_streams: "bigint",
      client_initial_window_size: "bigint",
      close_initiator: "text",
      goaway_error_code: "text",
      target_host: "text",
      target_port: "bigint",
      auth_method: "text",
      client_id: "uuid"
    ],
    outbound: [
      disconnected_at: "timestamp",
      updated_at: "timestamp",
      close_reason: "text",
      total_request_count: "bigint",
      bytes_sent: "bigint",
      bytes_received: "bigint",
      connection_reuse_count: "bigint",
      goaway_error_code: "text"
    ]
  }

  defp config(key, default), do: Defaults.connection_buffer(key, default)

  defp high_water_rows, do: config(:high_water_rows, 200_000)
  defp low_water_rows, do: min(config(:low_water_rows, 100_000), high_water_rows())

  @impl RecordingFlusher
  def watermark do
    %{
      flusher: __MODULE__,
      table: @rows,
      tenant_rows: @tenant_rows,
      high_water: &high_water_rows/0,
      low_water: &low_water_rows/0,
      policy: &RecordingSpool.outage_policy/1,
      kind: :connections,
      event: [:alternera, :connection_buffer, :backpressure],
      label: "[ConnectionBuffer]"
    }
  end

  @impl RecordingFlusher
  def event_prefix, do: [:alternera, :connection_buffer]

  def start_link(opts \\ []) do
    get = fn key, default -> Keyword.get(opts, key, config(key, default)) end

    config = %{
      flush_interval: get.(:flush_interval_ms, 100),
      flush_batch_size: get.(:flush_batch_size, 500),
      flush_concurrency: get.(:flush_concurrency, 4),
      max_rows_per_tick: get.(:max_rows_per_tick, 5_000)
    }

    RecordingFlusher.start_link(__MODULE__, config)
  end

  @doc false
  def child_spec(opts), do: RecordingBufferTables.draining_child_spec(__MODULE__, opts)

  @doc false
  def ets_table_specs do
    options = [:named_table, :public, {:write_concurrency, true}, {:read_concurrency, true}]

    [
      # {id, table, db_record, tenant_id, queued_mono_ms}
      {@rows, [:set | options]},
      # {id, table, change, queued_mono_ms}: an id's changes in the order they came
      {@changes, [:duplicate_bag | options]},
      {@tenant_rows, [:set | options]},
      {@on_disk, [:set | options]}
    ]
  end

  # ── the recorder's side ─────────────────────────────────────────────────

  @doc """
  Whether a queued row can become durable: the table exists and a flusher is
  there to drain it. The recorder writes directly when it is false.
  """
  @spec available?() :: boolean()
  def available? do
    :ets.whereis(@rows) != :undefined and Process.whereis(__MODULE__) != nil
  end

  @doc "Whether the row of `id` still waits here, so that its changes belong here too."
  @spec waiting?(binary()) :: boolean()
  def waiting?(id) do
    :ets.member(@rows, id)
  rescue
    ArgumentError -> false
  end

  @doc """
  Holds the calling process, a new client connection's, while the buffer is
  past its watermark. `:shed` when the database is away and the tenant's
  `database_outage_policy` does not hold: the connection is then not recorded.
  """
  @spec hold_producer(String.t()) :: :ok | :shed
  def hold_producer(tenant_id), do: RecordingWatermark.hold(watermark(), tenant_id)

  @doc "Queues the row of a connection that opened. `:error` when the table is gone."
  @spec open(table(), map(), String.t()) :: :ok | :error
  def open(table, db_record, tenant_id) do
    :ets.insert(@rows, {db_record.id, table, db_record, tenant_id, now_ms()})
    RecordingWatermark.count_tenant_row(watermark(), tenant_id, 1)
    :ok
  rescue
    ArgumentError -> table_missing()
  end

  @doc "Queues a change to a connection's row. `:error` when the table is gone."
  @spec change(table(), binary(), change()) :: :ok | :error
  def change(table, id, change) do
    :ets.insert(@changes, {id, table, change, now_ms()})
    :ok
  rescue
    ArgumentError -> table_missing()
  end

  defp table_missing do
    Logger.error("[ConnectionBuffer] buffer table missing on insert; written directly instead")
    :error
  end

  @doc "Current buffer statistics."
  def stats, do: RecordingFlusher.stats(__MODULE__)

  @doc "Drains the buffer to the database now. Returns `{:ok, flushed_count}`."
  def flush, do: RecordingFlusher.flush(__MODULE__)

  # ── the flusher's side ──────────────────────────────────────────────────

  @impl RecordingFlusher
  def buffered_count, do: size(@rows) + size(@changes)

  defp size(table) do
    case :ets.info(table, :size) do
      n when is_integer(n) -> n
      _missing -> 0
    end
  end

  # Waiting rows first; a connection with a row and changes is one id.
  @impl RecordingFlusher
  def select_ids(max) do
    Enum.uniq(
      select(@rows, {{:"$1", :_, :_, :_, :_}, [], [:"$1"]}, max) ++
        select(@changes, {{:"$1", :_, :_, :_}, [], [:"$1"]}, max)
    )
  rescue
    ArgumentError ->
      Logger.error("[ConnectionBuffer] buffer table missing on select_ids; returning no ids")
      []
  end

  defp select(table, spec, max) do
    case :ets.select(table, [spec], max) do
      {ids, _continuation} -> ids
      :"$end_of_table" -> []
    end
  end

  # Every id of the chunk is this task's alone until it answers.
  @impl RecordingFlusher
  def flush_chunk(ids) do
    {on_disk, ids} = Enum.split_with(ids, &follows_row?/1)

    {rows, updates} =
      ids
      |> Enum.map(fn id -> {:ets.lookup(@rows, id), :ets.lookup(@changes, id)} end)
      |> Enum.split_with(fn {row, _changes} -> row != [] end)

    inserted =
      rows
      |> Enum.map(fn {[row], changes} -> with_changes(row, changes) end)
      |> Enum.group_by(& &1.table)
      |> Enum.sum_by(fn {table, entries} -> insert(table, entries) end)

    updated =
      updates
      |> Enum.reject(fn {[], changes} -> changes == [] end)
      |> Enum.map(fn {[], changes} -> update_entry(changes) end)
      |> Enum.group_by(& &1.table)
      |> Enum.sum_by(fn {table, entries} -> update(table, entries) end)

    # An id with neither is done: nothing of it is left to write.
    empty = Enum.count(updates, fn {[], changes} -> changes == [] end)
    {:flushed, inserted + updated + empty + follow_rows(on_disk)}
  end

  # ── to disk ─────────────────────────────────────────────────────────────

  @impl RecordingFlusher
  def spoolable(max, accept?) do
    rows = RecordingFlusher.pick(@rows, {:"$1", :_, :_, :"$2", :_}, max, accept?)
    rows ++ spoolable_changes(max - length(rows), accept?)
  end

  # Those of connections without a row here. Only a close may know its tenant;
  # a change that knows none is taken when the node stops (`accept?.(nil)`).
  defp spoolable_changes(max, accept?) do
    closes =
      RecordingFlusher.pick(
        @changes,
        {:"$1", :_, {:close, :_, :"$2", :_}, :_},
        max,
        &accept?.(tenant_string(&1))
      )

    others =
      if accept?.(nil),
        do:
          RecordingFlusher.pick(@changes, {:"$1", :_, {:open_only, :_, :"$2"}, :_}, max, fn _ ->
            true
          end),
        else: []

    (Enum.map(closes, fn {tenant, id} -> {tenant_string(tenant), id} end) ++
       Enum.map(others, fn {_label, id} -> {nil, id} end))
    |> Enum.uniq_by(fn {_tenant, id} -> id end)
    |> Enum.reject(fn {_tenant, id} -> waiting?(id) end)
  end

  @impl RecordingFlusher
  def spool_chunk(tenant_id, ids, opts) do
    rows = Enum.flat_map(ids, &:ets.lookup(@rows, &1))
    # A row goes as it opened and its changes after it: when an insert whose
    # answer was lost has put the row in the table already, the one from disk is
    # skipped, and changes folded into it would be skipped with it.
    changes = change_entries(ids)

    by_table =
      Enum.group_by(rows, &pg_table(elem(&1, 1)), fn {_id, _table, record, _, _} -> record end)

    spooled =
      for({table, records} <- by_table, do: {:rows, table, records}) ++
        on_disk(changes, tenant_id)

    written = Enum.map(rows, &elem(&1, 0)) ++ Enum.map(changes, & &1.id)

    case append_marked(tenant_id, written, spooled, opts) do
      :ok ->
        Enum.each(rows, fn {id, _table, _record, tenant_id, _at} ->
          forget_row(%{id: id, tenant_id: tenant_id})
        end)

        Enum.each(changes, &settled(&1.changes, tenant_id))
        {:flushed, length(ids)}

      {:error, _reason} ->
        {:flushed, 0}
    end
  end

  # Marked before they are written: the replay may have read them back, and
  # taken the marks off, before `append/4` answers.
  defp append_marked(tenant_id, ids, entries, opts) do
    Enum.each(ids, &:ets.update_counter(@on_disk, &1, {3, 1}, {&1, tenant_id, 0}))

    with {:error, _reason} = error <-
           RecordingSpool.append(tenant_id, length(ids), entries, opts) do
      stored(ids)
      error
    end
  end

  defp change_entries(ids),
    do:
      for(id <- ids, [_ | _] = changes <- [:ets.lookup(@changes, id)], do: update_entry(changes))

  # The changes as `store_changes/2` takes them.
  defp on_disk(entries, tenant_id) do
    frame_tenant = tenant_id && Ecto.UUID.dump!(tenant_id)

    entries
    |> Enum.group_by(& &1.table, &{&1.id, &1.fields, &1.tenant_id || frame_tenant})
    |> Enum.map(fn {table, changes} -> {:connection_changes, table, changes} end)
  end

  defp follows_row?(id), do: not waiting?(id) and :ets.member(@on_disk, id)

  # The changes of connections whose rows are on disk. Whatever the spool's
  # room: without them the rows there would read as open. Those it does not
  # take wait here until the rows are in the database.
  defp follow_rows(ids) do
    ids
    |> Enum.flat_map(&:ets.lookup(@on_disk, &1))
    |> Enum.group_by(fn {_id, tenant_id, _n} -> tenant_id end, fn {id, _, _} -> id end)
    |> Enum.sum_by(fn {tenant_id, ids} ->
      entries = change_entries(ids)
      spooled = on_disk(entries, tenant_id)

      case append_marked(tenant_id, Enum.map(entries, & &1.id), spooled, force: true) do
        :ok ->
          Enum.each(entries, &settled(&1.changes, tenant_id))
          length(ids)

        {:error, _reason} ->
          0
      end
    end)
  end

  @doc """
  These have come from disk into the database: an id for each row and each
  entry of changes. An id of which nothing is left on disk has its next changes
  written to the database again, and not before: they would be overtaken by
  the older ones.
  """
  @spec stored([binary()]) :: :ok
  def stored(ids) do
    Enum.each(ids, fn id ->
      if :ets.member(@on_disk, id) and :ets.update_counter(@on_disk, id, {3, -1}) <= 0,
        do: :ets.select_delete(@on_disk, [{{id, :_, :"$1"}, [{:"=<", :"$1", 0}], [true]}])
    end)
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Applies changes that were on disk, `{id, fields, tenant_id}` with both ids
  dumped and the tenant nil when it is not known, to rows in the database. One
  whose row is gone is left out. An error is the server's, and the changes are
  to be applied again; on the last try one that is not known to be is the
  changes' own, which are then left out (logged).
  """
  @spec store_changes(table(), [{binary(), map(), binary() | nil}], boolean()) ::
          :ok | {:error, Exception.t()}
  def store_changes(table, changes, last_try? \\ false) do
    entries =
      Enum.map(changes, fn {id, fields, tenant_id} ->
        %{id: id, fields: fields, tenant_id: tenant_id}
      end)

    case RecordingRetry.attempt(fn -> update_rows(table, entries) end) do
      {:ok, _outcomes} ->
        :ok

      {:error, :retriable, error} ->
        if last_try? and not RecordingRetry.known_transient?(error),
          do: store_one_by_one(table, entries, error, last_try?),
          else: {:error, error}

      {:error, :poison, error} ->
        store_one_by_one(table, entries, error, last_try?)
    end
  end

  defp store_one_by_one(table, [%{id: id}], error, _last_try?) do
    Logger.error(
      "[ConnectionBuffer] the changes of #{pg_table(table)} row #{Ecto.UUID.cast!(id)} were " <>
        "refused and are not recorded: #{Exception.message(error)}"
    )

    :ok
  end

  defp store_one_by_one(table, entries, _error, last_try?) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case store_changes(table, [{entry.id, entry.fields, entry.tenant_id}], last_try?) do
        :ok -> {:cont, :ok}
        {:error, _error} = error -> {:halt, error}
      end
    end)
  end

  # ── rows that are not in the database yet ───────────────────────────────

  defp with_changes({id, table, db_record, tenant_id, at}, changes) do
    row = Enum.reduce(changes, db_record, &apply_change/2)

    %{
      id: id,
      table: table,
      row: row,
      plain: db_record,
      tenant_id: tenant_id,
      changes: changes,
      at: at
    }
  end

  defp apply_change({_id, _table, {:close, fields, _tenant, _event}, _at}, row),
    do: Map.merge(row, keep_highest_refusals(fields, row))

  defp apply_change({id, _table, {:open_only, fields, label}, _at}, row) do
    if is_map_key(row, :disconnected_at) do
      log_closed(label, id)
      row
    else
      Map.merge(row, keep_highest_refusals(fields, row))
    end
  end

  defp keep_highest_refusals(%{streams_refused_count: count} = fields, row) do
    if count < Map.get(row, :streams_refused_count, 0),
      do: Map.drop(fields, [:streams_refused_count, :streams_refused_reasons]),
      else: fields
  end

  defp keep_highest_refusals(fields, _row), do: fields

  defp insert(table, entries) do
    started = System.monotonic_time(:microsecond)

    case insert_rows(table, Enum.map(entries, & &1.row)) do
      {:ok, count} ->
        # A row that is in the table already was skipped, changes and all: an
        # earlier insert landed and its answer was lost. Which rows it was is
        # not told, so the changes of the batch stay and are updates.
        all_new? = count == length(entries)

        Enum.each(entries, fn entry ->
          forget_row(entry)
          if all_new?, do: settled(entry.changes, entry.tenant_id)
        end)

        emit(:insert, length(entries), started)
        length(entries)

      {:error, class, error} ->
        by_id = Map.new(entries, &{&1.id, &1})
        rows = Enum.map(entries, &{&1.id, &1.row, &1.at})

        RecordingRetry.handle_failed_batch(class, error, rows, %{
          table: pg_table(table),
          log_prefix: "[ConnectionBuffer]",
          insert: fn _pg_table, [row] -> insert_one(table, Map.fetch!(by_id, row.id)) end,
          durable: fn id -> forget_row(by_id[id]) end,
          discard: fn id ->
            forget_row(by_id[id])
            settled(by_id[id].changes, by_id[id].tenant_id)
          end,
          telemetry: &emit_error/1
        })
    end
  end

  defp insert_rows(table, rows) do
    RecordingRetry.insert_classified(pg_table(table), rows,
      copy_min_rows: config(:copy_min_rows, 20)
    )
  end

  # One row of a refused batch. Refused with its changes, it is tried as it
  # opened: what a close carried must not cost the record of the connection. The
  # changes then stay, and are an update of their own in the next pass.
  defp insert_one(table, entry) do
    case insert_rows(table, [entry.row]) do
      {:ok, count} = ok ->
        if count == 1, do: settled(entry.changes, entry.tenant_id)
        ok

      {:error, :poison, _error} = refused when entry.changes != [] ->
        with {:error, _class, _error} <- insert_rows(table, [entry.plain]), do: refused

      {:error, _class, _error} = error ->
        error
    end
  end

  # The row has left the buffer.
  defp forget_row(entry) do
    :ets.delete(@rows, entry.id)
    RecordingWatermark.count_tenant_row(watermark(), entry.tenant_id, -1)
  end

  # ── rows that are in the database ───────────────────────────────────────

  # An id's changes folded into one: the fields to set and the tenant, when a
  # close names it.
  defp update_entry([{id, table, _change, at} | _] = changes) do
    fields = Enum.reduce(changes, %{}, &apply_change/2)

    tenant_id =
      Enum.find_value(changes, fn
        {_id, _table, {:close, _fields, tenant_id, _event}, _at} -> tenant_id
        _open_only -> nil
      end)

    %{id: id, table: table, fields: fields, tenant_id: tenant_id, changes: changes, at: at}
  end

  defp update(table, entries) do
    started = System.monotonic_time(:microsecond)

    case RecordingRetry.attempt(fn -> update_rows(table, entries) end) do
      {:ok, outcomes} ->
        Enum.each(entries, &updated(&1, outcomes))
        emit(:update, length(entries), started)
        length(entries)

      {:error, class, error} ->
        by_id = Map.new(entries, &{&1.id, &1})
        rows = Enum.map(entries, &{&1.id, &1, &1.at})

        RecordingRetry.handle_failed_batch(class, error, rows, %{
          table: pg_table(table),
          log_prefix: "[ConnectionBuffer]",
          insert: fn _pg_table, [entry] ->
            RecordingRetry.attempt(fn -> update_rows(table, [entry]) end)
          end,
          durable: fn id -> settled(by_id[id].changes, tenant_string(by_id[id].tenant_id)) end,
          discard: fn id -> settled(by_id[id].changes, tenant_string(by_id[id].tenant_id)) end,
          telemetry: &emit_error/1
        })
    end
  end

  # Updates the rows by tenant and id, which goes to one partition each. Those
  # whose tenant is not known, or under which no row was found, have theirs
  # read by id alone and are tried once more. Answers `%{id => tenant_id}` for
  # the rows found, `{:closed, tenant_id}` for one a change came too late for.
  defp update_rows(table, entries) do
    {known, unknown} = Enum.split_with(entries, & &1.tenant_id)
    matched = update_known(table, known)
    missing = Enum.reject(known, &is_map_key(matched, &1.id)) ++ unknown

    if missing == [] do
      matched
    else
      tenants = read_tenants(table, missing)

      found =
        for entry <- missing, tenant_id = tenants[entry.id], do: %{entry | tenant_id: tenant_id}

      late = Map.new(found, &{&1.id, {:closed, &1.tenant_id}})
      matched |> Map.merge(late) |> Map.merge(update_known(table, found))
    end
  end

  defp update_known(_table, []), do: %{}

  defp update_known(table, entries) do
    params =
      [Enum.map(entries, & &1.tenant_id), Enum.map(entries, & &1.id)] ++
        for {column, _type} <- @columns[table], do: Enum.map(entries, & &1.fields[column])

    %{rows: rows} = TrafficRepo.query!(update_sql(table), params)
    Map.new(rows, fn [id, tenant_id] -> {id, tenant_id} end)
  end

  defp read_tenants(table, entries) do
    %{rows: rows} =
      TrafficRepo.query!(
        "SELECT id, tenant_id FROM #{pg_table(table)} WHERE id = ANY($1::uuid[])",
        [Enum.map(entries, & &1.id)]
      )

    Map.new(rows, fn [id, tenant_id] -> {id, tenant_id} end)
  end

  for {table, columns} <- @columns do
    names = Keyword.keys(columns)

    set =
      Enum.map_join(names, ", ", fn
        :streams_refused_count ->
          "streams_refused_count = GREATEST(c.streams_refused_count, v.streams_refused_count)"

        :streams_refused_reasons ->
          "streams_refused_reasons = CASE WHEN v.streams_refused_count >= " <>
            "c.streams_refused_count THEN COALESCE(v.streams_refused_reasons, " <>
            "c.streams_refused_reasons) ELSE c.streams_refused_reasons END"

        name ->
          "#{name} = COALESCE(v.#{name}, c.#{name})"
      end)

    arrays =
      columns
      |> Enum.with_index(3)
      |> Enum.map_join(", ", fn {{_name, type}, n} -> "$#{n}::#{type}[]" end)

    @sql """
    UPDATE #{table}_connections AS c SET #{set}
    FROM unnest($1::uuid[], $2::uuid[], #{arrays}) AS v(tenant_id, id, #{Enum.join(names, ", ")})
    WHERE c.tenant_id = v.tenant_id AND c.id = v.id
      AND (v.disconnected_at IS NOT NULL OR c.disconnected_at IS NULL)
    RETURNING c.id, c.tenant_id
    """
    defp update_sql(unquote(table)), do: @sql
  end

  defp updated(%{id: id} = entry, outcomes) do
    case outcomes do
      %{^id => {:closed, tenant_id}} ->
        for {_id, _table, {:open_only, _fields, label}, _at} <- entry.changes,
            do: log_closed(label, id)

        settled(entry.changes, tenant_string(tenant_id))

      %{^id => tenant_id} ->
        settled(entry.changes, tenant_string(tenant_id))

      # No row to come: its insert was refused (logged then), or its partition
      # was dropped under a connection that outlived its retention.
      _none ->
        Logger.info(
          "[ConnectionBuffer] #{pg_table(entry.table)} row #{Ecto.UUID.cast!(id)} no " <>
            "longer exists; its changes are not recorded (insert refused, or the partition was " <>
            "dropped under a long-lived connection)"
        )

        settled(entry.changes, tenant_string(entry.tenant_id))
    end
  end

  # ── both ────────────────────────────────────────────────────────────────

  # Nothing more will be written of these changes: exactly they leave the
  # table, and a close is told to who watches. Also one the database refused,
  # since the connection is closed whether or not its row says so.
  defp settled(changes, tenant_id) do
    Enum.each(changes, &:ets.delete_object(@changes, &1))

    for {_id, table, {:close, _fields, close_tenant, event}, _at} <- changes,
        do: ConnectionRecorder.broadcast(table, tenant_id || tenant_string(close_tenant), event)
  end

  defp tenant_string(nil), do: nil
  defp tenant_string(tenant_id), do: Ecto.UUID.cast!(tenant_id)

  # A late count or setting says nothing the close did not; a lost auth stamp
  # leaves the connection without its client, and is never silent.
  defp log_closed("inbound auth stamp" = label, id) do
    Logger.warning(
      "[ConnectionBuffer] #{label} matched no open row for #{Ecto.UUID.cast!(id)}; " <>
        "the connection will be recorded without its client"
    )
  end

  defp log_closed(_label, _id), do: :ok

  defp pg_table(:inbound), do: "inbound_connections"
  defp pg_table(:outbound), do: "outbound_connections"

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp emit(event, count, started) do
    :telemetry.execute(
      [:alternera, :connection_buffer, event],
      %{count: count, duration_us: System.monotonic_time(:microsecond) - started},
      %{}
    )
  end

  defp emit_error(error_type) do
    :telemetry.execute([:alternera, :connection_buffer, :error], %{count: 1}, %{
      error_type: error_type
    })
  end
end
