defmodule Alternera.Proxy.ClientUse.Flusher do
  @moduledoc """
  Owns `Proxy.ClientUse`'s tables and moves their counts into the database
  every `flush_ms` (60,000 by default), so the database gets one write a
  table a minute per node, and nothing per request.

    * Calls: the rows of minutes that are over are added to
      `client_use_minutes` (`INSERT … ON CONFLICT DO UPDATE SET calls =
      calls + EXCLUDED.calls`) and dropped from the table; the current
      minute's rows wait for the next tick. A call that read its row just
      before the drop and adds to it after is lost: only one that was
      descheduled across the end of its minute can.
    * Refusals and unknown keys: each row's count is added to
      `client_refusals` or `client_unknown_keys` with its example, then
      taken out of the row (`:ets.update_counter/3` by what was read, so a
      refusal counted meanwhile stays), and rows left at 0 are dropped. A
      tenant keeps at most `unknown_keys_per_day` (1,000) unknown-key rows
      a day. After the unknown keys are written, each tenant's count of
      new unknown-key rows (`ClientUse.unknown_tenants_table/0`) starts
      again.
    * Keys: each key's last minute sets `client_api_keys.last_used_at`
      when later than the stored one; the row is dropped unless a newer
      minute replaced it meanwhile.

  A row of a client or tenant deleted since it was counted, or with an id
  that is no UUID, is left out of the write and dropped with the rest, so
  it cannot fail its chunk on every tick. A failed write keeps the counts for the next tick and logs an
  error. Not idempotent: a write that timed out but committed is counted
  again.
  Once an hour, minutes older than `minutes_retention_days` (31) and
  refusals, unknown keys and removed keys' hashes
  (`Accounts.RemovedClientApiKey`) older than `refusals_retention_days`
  (90) are deleted.

  When the node stops, the flusher (which traps exits) writes everything
  it holds, the current minute's calls included, within its 15-second
  shutdown; a restart or a deploy loses only what that write could not
  finish.

  Telemetry: `[:alternera, :client_use, :flush]` with `rows` and
  `duration` (native units) after a tick that wrote anything.
  """

  use GenServer, shutdown: 15_000

  require Logger

  alias Alternera.Proxy.ClientUse
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Repo

  @sweep_every_ms 3_600_000
  @chunk 500

  @doc false
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Flushes now and waits for it (tests). `now` stands for the clock."
  @spec flush(DateTime.t() | nil) :: :ok
  def flush(now \\ nil), do: GenServer.call(__MODULE__, {:flush, now}, 30_000)

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    {calls, refusals, unknown, keys} = ClientUse.tables()

    for table <- [calls, refusals, unknown, keys] do
      :ets.new(table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    :ets.new(ClientUse.unknown_tenants_table(), [
      :named_table,
      :public,
      :set,
      write_concurrency: true
    ])

    state = %{
      flush_ms: Keyword.get(opts, :flush_ms, config(:flush_ms, 60_000)),
      minutes_days: config(:minutes_retention_days, 31),
      refusals_days: config(:refusals_retention_days, 90),
      unknown_per_day: config(:unknown_keys_per_day, 1_000),
      last_sweep: nil,
      full: MapSet.new()
    }

    if Keyword.get(opts, :tick, config(:flusher_tick, true)), do: schedule(state)
    {:ok, state}
  end

  @impl GenServer
  def handle_call({:flush, now}, _from, state),
    do: {:reply, :ok, run(state, now || DateTime.utc_now())}

  @impl GenServer
  def handle_info(:tick, state) do
    state = run(state, DateTime.utc_now())
    schedule(state)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Stopping: everything is written, the current minute's calls too.
  @impl GenServer
  def terminate(_reason, state) do
    run(state, DateTime.utc_now(), :all)
    :ok
  rescue
    error ->
      Logger.error(
        "[ClientUse.Flusher] could not write the counts when stopping: #{Exception.message(error)}"
      )

      :ok
  end

  defp schedule(state), do: Process.send_after(self(), :tick, state.flush_ms)

  # Kept while the database is away, as `ClientLimits.Flusher` does.
  defp run(state, now, calls_up_to \\ :finished),
    do: if(DatabaseHealth.readable?(), do: write_out(state, now, calls_up_to), else: state)

  defp write_out(state, now, calls_up_to) do
    started = System.monotonic_time()
    state = note_full(state)
    {calls, refusals, unknown, keys} = ClientUse.tables()

    written =
      flush_calls(calls, now, calls_up_to) +
        flush_counts(refusals, &upsert_refusals/1) +
        flush_unknown(unknown, state.unknown_per_day) +
        flush_keys(keys)

    if written > 0 do
      :telemetry.execute(
        [:alternera, :client_use, :flush],
        %{rows: written, duration: System.monotonic_time() - started},
        %{}
      )
    end

    if calls_up_to == :all, do: state, else: maybe_sweep(state, now)
  end

  # A table at its cap refused new rows since the last tick: said once
  # while it stays full.
  defp note_full(state) do
    {calls, refusals, unknown, keys} = ClientUse.tables()

    full =
      for table <- [calls, refusals, unknown, keys],
          :ets.info(table, :size) >= ClientUse.max_rows(table),
          into: MapSet.new(),
          do: table

    for table <- MapSet.difference(full, state.full) do
      Logger.warning(
        "[ClientUse] #{table} is full (#{ClientUse.max_rows(table)} rows): " <>
          "new clients, reasons or addresses are not counted until a flush makes room"
      )
    end

    %{state | full: full}
  end

  # ── calls ─────────────────────────────────────────────────────────

  # The minutes that are over, or with `:all` every minute (stopping).
  defp flush_calls(table, now, up_to) do
    now_s = DateTime.to_unix(now)
    minute = if up_to == :all, do: now_s + 60, else: now_s - rem(now_s, 60)

    rows =
      :ets.select(table, [
        {{{:"$1", :"$2", :"$3", :"$4"}, :"$5"}, [{:<, :"$4", minute}],
         [{{{{:"$1", :"$2", :"$3", :"$4"}}, :"$5"}}]}
      ])

    rows
    |> Enum.map(fn {key, counter} -> {key, :atomics.get(counter, 1)} end)
    |> Enum.chunk_every(@chunk)
    |> Enum.reduce(0, fn chunk, written ->
      case upsert_calls(chunk) do
        :ok ->
          Enum.each(chunk, fn {key, _n} -> :ets.delete(table, key) end)
          written + length(chunk)

        {:error, error} ->
          Logger.error(
            "[ClientUse.Flusher] could not write #{length(chunk)} minutes of calls, " <>
              "kept for the next flush: #{inspect(error)}"
          )

          written
      end
    end)
  end

  defp upsert_calls(chunk) do
    rows =
      for {{tenant_id, client_id, site, minute}, n} <- chunk,
          n > 0,
          {:ok, tenant} <- [uuid(tenant_id)],
          {:ok, client} <- [uuid(client_id)] do
        [tenant, client, ClientUse.bucket(site), from_unix(minute), n]
      end

    insert(
      "client_use_minutes (tenant_id, client_id, bucket, minute, calls)",
      rows,
      ["uuid", "uuid", "text", "timestamp", "bigint"],
      """
      ON CONFLICT (tenant_id, client_id, bucket, minute)
      DO UPDATE SET calls = client_use_minutes.calls + EXCLUDED.calls
      """,
      &client_exists/1
    )
  end

  # ── refusals and unknown keys ─────────────────────────────────────

  defp flush_counts(table, upsert) do
    rows = for {_key, n, _at, _address} = row <- :ets.tab2list(table), n > 0, do: row

    written =
      rows
      |> Enum.chunk_every(@chunk)
      |> Enum.reduce(0, fn chunk, written ->
        case upsert.(chunk) do
          :ok ->
            Enum.each(chunk, fn {key, n, _at, _address} ->
              :ets.update_counter(table, key, {2, -n})
            end)

            written + length(chunk)

          {:error, error} ->
            Logger.error(
              "[ClientUse.Flusher] could not write #{length(chunk)} rows of #{table}, " <>
                "kept for the next flush: #{inspect(error)}"
            )

            written
        end
      end)

    :ets.select_delete(table, [{{:_, 0, :_, :_}, [], [true]}])
    written
  end

  # Unknown keys, then each tenant may make new rows again.
  defp flush_unknown(table, per_day) do
    written = flush_counts(table, &upsert_unknown(&1, per_day))
    :ets.delete_all_objects(ClientUse.unknown_tenants_table())
    written
  end

  defp upsert_refusals(chunk) do
    rows =
      for {{tenant_id, client_id, site, reason, day}, n, at, address} <- chunk,
          {:ok, tenant} <- [uuid(tenant_id)],
          {:ok, client} <- [uuid(client_id)] do
        [
          tenant,
          client,
          ClientUse.bucket(site),
          Atom.to_string(reason),
          day_of(day),
          n,
          from_unix(at),
          address
        ]
      end

    insert(
      "client_refusals (tenant_id, client_id, bucket, reason, day, refused, example_at, example_address)",
      rows,
      ["uuid", "uuid", "text", "text", "date", "bigint", "timestamp", "text"],
      """
      ON CONFLICT (tenant_id, client_id, bucket, reason, day)
      DO UPDATE SET refused = client_refusals.refused + EXCLUDED.refused,
        example_at = GREATEST(client_refusals.example_at, EXCLUDED.example_at),
        example_address = CASE WHEN EXCLUDED.example_at >= client_refusals.example_at
          THEN EXCLUDED.example_address ELSE client_refusals.example_address END
      """,
      &client_exists/1
    )
  end

  # A new key or address is stored only while the tenant has fewer than
  # `per_day` rows that day; one already stored keeps counting.
  defp upsert_unknown(chunk, per_day) do
    rows =
      for {{tenant_id, key_hash, address, day}, n, at, _example} <- chunk,
          {:ok, tenant} <- [uuid(tenant_id)] do
        [tenant, day_of(day), key_hash, address, n, from_unix(at)]
      end

    insert(
      "client_unknown_keys (tenant_id, day, key_hash, address, refused, last_at)",
      rows,
      ["uuid", "date", "text", "text", "bigint", "timestamp"],
      """
      ON CONFLICT (tenant_id, day, key_hash, address)
      DO UPDATE SET refused = client_unknown_keys.refused + EXCLUDED.refused,
        last_at = GREATEST(client_unknown_keys.last_at, EXCLUDED.last_at)
      """,
      fn alias ->
        """
        WHERE EXISTS (SELECT 1 FROM tenants t WHERE t.id = #{alias}.tenant_id)
        AND (EXISTS (SELECT 1 FROM client_unknown_keys u
          WHERE u.tenant_id = #{alias}.tenant_id AND u.day = #{alias}.day
            AND u.key_hash = #{alias}.key_hash AND u.address = #{alias}.address)
        OR (SELECT count(*) FROM client_unknown_keys u
          WHERE u.tenant_id = #{alias}.tenant_id AND u.day = #{alias}.day) < #{per_day})
        """
      end
    )
  end

  defp client_exists(alias),
    do: """
    WHERE EXISTS (SELECT 1 FROM clients c
      WHERE c.id = #{alias}.client_id AND c.tenant_id = #{alias}.tenant_id)
    """

  # ── keys ──────────────────────────────────────────────────────────

  defp flush_keys(table) do
    rows = :ets.tab2list(table)

    rows
    |> Enum.chunk_every(@chunk)
    |> Enum.reduce(0, fn chunk, written ->
      case update_keys(chunk) do
        :ok ->
          Enum.each(chunk, &:ets.delete_object(table, &1))
          written + length(chunk)

        {:error, error} ->
          Logger.error(
            "[ClientUse.Flusher] could not write the last use of #{length(chunk)} keys, " <>
              "kept for the next flush: #{inspect(error)}"
          )

          written
      end
    end)
  end

  defp update_keys(chunk) do
    update_key_rows(
      for {id, minute} <- chunk, {:ok, key} <- [uuid(id)], do: [key, from_unix(minute)]
    )
  end

  defp update_key_rows([]), do: :ok

  defp update_key_rows(rows) do
    {values, params} =
      values(rows, [
        "uuid",
        "timestamp"
      ])

    sql = """
    UPDATE client_api_keys k SET last_used_at = v.c2
    FROM (VALUES #{values}) AS v(c1, c2)
    WHERE k.id = v.c1 AND (k.last_used_at IS NULL OR k.last_used_at < v.c2)
    """

    run_sql(sql, params)
  end

  # ── SQL ───────────────────────────────────────────────────────────

  # `INSERT … SELECT` from the rows, those `where` keeps.
  defp insert(_target, [], _types, _on_conflict, _where), do: :ok

  defp insert(target, rows, types, on_conflict, where) do
    {values, params} = values(rows, types)
    columns = target |> String.split(["(", ")"]) |> Enum.at(1)

    run_sql(
      """
      INSERT INTO #{target}
      SELECT * FROM (VALUES #{values}) AS v(#{columns})
      #{where.("v")}
      #{on_conflict}
      """,
      params
    )
  end

  # `($1::uuid, $2::text, …), (…)` for `rows`, and the flat parameters.
  defp values(rows, types) do
    width = length(types)

    tuples =
      rows
      |> Enum.with_index()
      |> Enum.map_join(", ", fn {_row, i} ->
        cells =
          types
          |> Enum.with_index(1)
          |> Enum.map_join(", ", fn {type, j} -> "$#{i * width + j}::#{type}" end)

        "(" <> cells <> ")"
      end)

    {tuples, Enum.concat(rows)}
  end

  defp run_sql(sql, params) do
    case Repo.query(sql, params) do
      {:ok, _result} -> :ok
      {:error, error} -> {:error, error}
    end
  rescue
    error -> {:error, error}
  end

  # `{:ok, binary}`, or `:error` for an id that is no UUID: the row is
  # left out (a bad id would fail its whole chunk, or crash the flusher).
  defp uuid(id) do
    case Ecto.UUID.dump(id) do
      {:ok, binary} ->
        {:ok, binary}

      :error ->
        Logger.warning(
          "[ClientUse.Flusher] dropped a count for an id that is no UUID: #{inspect(id)}"
        )

        :error
    end
  end

  defp from_unix(s), do: s |> DateTime.from_unix!() |> DateTime.to_naive()
  defp day_of(s), do: s |> DateTime.from_unix!() |> DateTime.to_date()

  # ── retention ─────────────────────────────────────────────────────

  defp maybe_sweep(%{last_sweep: last} = state, now) do
    if is_nil(last) or DateTime.diff(now, last, :millisecond) >= @sweep_every_ms do
      sweep(now, state.minutes_days, state.refusals_days)
      %{state | last_sweep: now}
    else
      state
    end
  end

  @doc """
  Deletes minutes older than `minutes_days`, and refusals, unknown keys
  and removed keys' hashes of days older than `refusals_days`, counted
  back from `now`.
  """
  @spec sweep(DateTime.t(), pos_integer(), pos_integer()) :: non_neg_integer()
  def sweep(now, minutes_days, refusals_days) do
    minutes_cutoff = now |> DateTime.add(-minutes_days * 86_400, :second) |> DateTime.to_naive()
    day_cutoff = now |> DateTime.to_date() |> Date.add(-refusals_days)

    [
      {"DELETE FROM client_use_minutes WHERE minute < $1", minutes_cutoff},
      {"DELETE FROM client_refusals WHERE day < $1", day_cutoff},
      {"DELETE FROM client_unknown_keys WHERE day < $1", day_cutoff},
      {"DELETE FROM client_api_keys_removed WHERE removed_at < $1 AND NOT existing_pair",
       DateTime.new!(day_cutoff, ~T[00:00:00], "Etc/UTC")}
    ]
    |> Enum.reduce(0, fn {sql, cutoff}, deleted ->
      case Repo.query(sql, [cutoff]) do
        {:ok, %{num_rows: n}} ->
          deleted + n

        {:error, error} ->
          Logger.error("[ClientUse.Flusher] could not delete old rows: #{inspect(error)}")
          deleted
      end
    end)
  end

  defp config(key, default) do
    Application.get_env(:alternera, :client_use, [])
    |> Keyword.get(key, default)
  end
end
