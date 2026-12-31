# Compares ways of saving recorded exchanges to Postgres:
#
#   conflict  insert_all with `on_conflict: :nothing` (what RecordingRetry does)
#   plain     insert_all without it
#   copy      binary COPY ... FROM STDIN in a transaction
#   unnest    INSERT ... SELECT FROM unnest(one array per column) ON CONFLICT DO NOTHING
#   unnest_plain  the same without ON CONFLICT
#
# It TRUNCATES http_exchanges, so it refuses every database not named "bench".
# Use a private, migrated Postgres started from a shell (pg_ctl), never brew's:
# launchd runs that one at a lower CPU priority (load_test/TUNING.md).
#
#   export DB_HOST=localhost DB_PORT=5571 DB_NAME=bench
#   export ELIXIR_ERL_OPTIONS="+sbwt none +sbwtdcpu none +sbwtdio none"
#   mix run --no-start scripts/bench_exchange_insert.exs check
#   mix run --no-start scripts/bench_exchange_insert.exs time <uniform|mixed|large> <seed> <out.jsonl>
#
# `time` runs each method, batch size and writer count once, in an order the
# seed decides: about a minute. Run it again with other seeds for the spread.
# BENCH_CELLS="copy:500:10,conflict:500:10" limits it to those cells.

defmodule Bench.Rows do
  @moduledoc false
  alias Alternera.Proxy.{ExchangeBuffer, HttpExchangeRecorder, Response}

  @tenant "0192f000-0000-7000-8000-000000000001"
  def tenant, do: @tenant

  # Rows as the recorder builds them: it is called as the proxy calls it, with
  # a stand-in for the buffer's flusher, and the rows are taken from the
  # buffer's table.
  def capture(variant) do
    :rand.seed(:exsss, {1, 2, 3})

    :ets.whereis(:exchange_buffer) == :undefined &&
      for {name, opts} <- ExchangeBuffer.ets_table_specs(), do: :ets.new(name, opts)

    unless Process.whereis(ExchangeBuffer) do
      pid = spawn(fn -> Process.sleep(:infinity) end)
      Process.register(pid, ExchangeBuffer)
    end

    :ets.delete_all_objects(:exchange_buffer)
    calls = for i <- 1..200, do: call(variant, i)

    for {request, response} <- calls,
        do: HttpExchangeRecorder.record_exchange_async(request, response, 12_345, 0)

    await(200, 200)
    rows = for {_id, {row, _, _, _}} <- :ets.tab2list(:exchange_buffer), do: row
    # The buffer's table has no order; the seed must give the same rows.
    rows |> Enum.sort_by(& &1.id) |> List.to_tuple()
  end

  defp await(count, 0),
    do: raise("only #{:ets.info(:exchange_buffer, :size)} of #{count} rows were recorded")

  defp await(count, tries) do
    if :ets.info(:exchange_buffer, :size) < count do
      Process.sleep(25)
      await(count, tries - 1)
    end
  end

  defp call(:uniform, i), do: shape(:get, i, 200)
  defp call(:mixed, i), do: shape(kind(:rand.uniform(100)), i, 200 + :rand.uniform(1500))
  defp call(:large, i), do: shape(kind(:rand.uniform(100)), i, 8_000 + :rand.uniform(8_000))

  defp kind(n) when n <= 45, do: :get
  defp kind(n) when n <= 65, do: :post
  defp kind(n) when n <= 80, do: :reverse
  defp kind(n) when n <= 90, do: :traced
  defp kind(n) when n <= 95, do: :mock
  defp kind(_), do: :failed

  defp shape(:get, i, size), do: {request(i, %{}), response(200, json(size))}

  defp shape(:post, i, size) do
    body = json(div(size, 2))

    {request(i, %{
       method: "POST",
       body: body,
       headers: Map.put(headers(), "content-type", "application/json"),
       content_type: "application/json",
       query_params: %{"page" => "#{i}"},
       request_body_received_us: 210
     }), response(201, json(size))}
  end

  defp shape(:reverse, i, size) do
    {request(i, %{
       direction: :reverse,
       reverse_site_id: uuid(),
       usage_plan_id: uuid(),
       client_ref: "client:#{i}",
       client_name: "Order service",
       client_protocol: "HTTP/2"
     }), response(200, json(size))}
  end

  defp shape(:traced, i, size) do
    {request(i, %{
       trace_id: uuid(),
       correlation_id: "order-#{i}",
       environment_id: uuid(),
       metadata: %{"retries" => [%{"attempt" => 1, "status" => 503}]},
       compiled_pipelines_version: 7,
       pipeline_evaluation_time_us: 180,
       pipeline_evaluation_mode: :compiled
     }), response(200, json(size))}
  end

  defp shape(:mock, i, size) do
    {request(i, %{
       executed_test_id: uuid(),
       test_matching_time_us: 40,
       test_matching_mode: :compiled
     }), response(200, json(size))}
  end

  defp shape(:failed, i, _size), do: {request(i, %{}), response(502, "")}

  defp request(i, more) do
    Map.merge(
      %{
        record_id: uuid(),
        method: "GET",
        url: "https://api.upstream.test/v1/orders/#{i}",
        headers: headers(),
        query_params: %{},
        client_ip: "127.0.0.1",
        user_agent: "bench/1.0",
        requested_at: DateTime.utc_now(),
        auth_method: "ip",
        auth_ip: "127.0.0.1",
        tenant_id: @tenant,
        client_id: uuid(),
        client_ref: "client:#{i}",
        client_name: "Local client",
        client_protocol: "HTTP/1.1",
        inbound_connection_id: uuid(),
        environment_id: nil,
        first_byte_response_time_us: 9_876,
        matching_pipelines: [],
        record_execution: false
      },
      more
    )
  end

  defp response(status, body) do
    %Response{
      status: status,
      headers: %{
        "content-type" => ["application/json; charset=utf-8"],
        "date" => ["Thu, 31 Dec 2026 12:00:00 GMT"],
        "server" => ["upstream"],
        "cache-control" => ["no-cache"],
        "x-request-id" => [uuid()]
      },
      body: body,
      trailers: [],
      private: %{outbound_connection_id: uuid(), upstream_protocol: "HTTP/1.1"}
    }
  end

  defp headers do
    %{
      "host" => "api.upstream.test",
      "accept" => "application/json",
      "accept-encoding" => "gzip, deflate, br",
      "user-agent" => "bench/1.0",
      "x-session" => Base.encode16(:rand.bytes(24))
    }
  end

  # JSON of about `size` bytes that compresses as text does, not as zeros.
  defp json(size) do
    items =
      for n <- 1..max(1, div(size, 75)) do
        %{id: n, sku: Base.encode32(:rand.bytes(10)), price: :rand.uniform(99_999), ok: true}
      end

    JSON.encode!(%{items: items})
  end

  def uuid, do: Uniq.UUID.uuid7()

  # `count` rows with ids and connections of their own, in arrival order.
  def fresh(templates, count) do
    size = tuple_size(templates)
    connections = List.to_tuple(for _ <- 1..200, do: Ecto.UUID.dump!(uuid()))

    for i <- 1..count do
      row = elem(templates, rem(i * 7919, size))
      now = DateTime.utc_now()
      row = %{row | id: Ecto.UUID.dump!(uuid()), created_at: now, requested_at: now}

      Enum.reduce([:inbound_connection_id, :outbound_connection_id], row, fn key, row ->
        if row[key], do: %{row | key => elem(connections, :rand.uniform(200) - 1)}, else: row
      end)
    end
  end
end

defmodule Bench.Copy do
  @moduledoc false
  # Binary COPY with Postgrex's own encoder, reached through DBConnection.Query. `prepare/1` reads the columns, the
  # constant defaults and the types once; every row is sent with every column.
  alias Alternera.TrafficRepo

  # Never left to the default: the recorder always sets them.
  @volatile ~w(id created_at requested_at)

  def prepare(conn) do
    %{rows: rows} =
      Postgrex.query!(
        conn,
        """
        SELECT a.attname::text, pg_get_expr(d.adbin, d.adrelid), format_type(a.atttypid, NULL)
        FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
        WHERE a.attrelid = 'http_exchanges'::regclass AND a.attnum > 0 AND NOT a.attisdropped
        ORDER BY a.attnum
        """,
        []
      )

    constants =
      for [name, expr, _type] <- rows, expr != nil, name not in @volatile, do: {name, expr}

    %{rows: [values]} =
      Postgrex.query!(conn, "SELECT " <> Enum.map_join(constants, ", ", &elem(&1, 1)), [])

    defaults = constants |> Enum.map(&elem(&1, 0)) |> Enum.zip(values) |> Map.new()
    names = Enum.map(rows, &hd/1)
    list = Enum.map_join(names, ", ", &~s("#{&1}"))
    params = Enum.map_join(1..length(names), ", ", &"$#{&1}")

    query =
      Postgrex.prepare!(
        conn,
        "bench_types",
        "INSERT INTO http_exchanges (#{list}) VALUES (#{params})"
      )

    columns = for name <- names, do: {String.to_atom(name), Map.get(defaults, name)}

    :persistent_term.put(__MODULE__, %{
      columns: columns,
      query: query,
      count: <<length(names)::16>>,
      sql: "COPY http_exchanges (#{list}) FROM STDIN (FORMAT binary)",
      unnest: unnest_sql(rows, list)
    })
  end

  # One array parameter per column. unnest flattens an array of arrays, so a
  # uuid[] column goes as text ('{...}') and is cast back.
  defp unnest_sql(rows, list) do
    arrays =
      rows
      |> Enum.with_index(1)
      |> Enum.map_join(", ", fn {[_, _, type], n} -> "$#{n}::#{element(type)}[]" end)

    select =
      Enum.map_join(rows, ", ", fn [name, _, type] ->
        if element(type) == type, do: ~s(t."#{name}"), else: ~s(t."#{name}"::#{type})
      end)

    "INSERT INTO http_exchanges (#{list}) SELECT #{select} FROM unnest(#{arrays}) AS t (#{list})"
  end

  defp element("uuid[]"), do: "text"
  defp element(type), do: type

  def unnest(rows, suffix, name) do
    %{columns: columns, unnest: sql} = :persistent_term.get(__MODULE__)

    arrays =
      for {key, default} <- columns do
        for row <- rows do
          case row do
            %{^key => value} when key == :applied_pipeline_ids -> uuids(value)
            %{^key => value} -> value
            _ when key == :applied_pipeline_ids -> uuids(default)
            _ -> default
          end
        end
      end

    TrafficRepo.query!(sql <> suffix, arrays, cache_statement: name).num_rows
  end

  defp uuids(nil), do: nil
  defp uuids(ids), do: "{" <> Enum.map_join(ids, ",", &Ecto.UUID.load!/1) <> "}"

  def insert(rows) do
    copy = :persistent_term.get(__MODULE__)
    # Encoded before the transaction: a value that cannot be is no open one.
    data = [
      <<"PGCOPY\n", 255, "\r\n", 0, 0::32, 0::32>>,
      Enum.map(rows, &row(&1, copy)),
      <<-1::16>>
    ]

    {:ok, _} =
      TrafficRepo.transaction(fn ->
        Enum.into([data], Ecto.Adapters.SQL.stream(TrafficRepo, copy.sql, []))
      end)

    length(rows)
  end

  defp row(row, copy) do
    values =
      for {key, default} <- copy.columns do
        case row do
          %{^key => value} -> value
          _ -> default
        end
      end

    [copy.count | DBConnection.Query.encode(copy.query, values, [])]
  end
end

defmodule Bench.Write do
  @moduledoc false
  alias Alternera.TrafficRepo

  def insert("conflict", rows) do
    {count, _} = TrafficRepo.insert_all("http_exchanges", rows, on_conflict: :nothing)
    count
  end

  def insert("plain", rows) do
    {count, _} = TrafficRepo.insert_all("http_exchanges", rows)
    count
  end

  def insert("copy", rows), do: Bench.Copy.insert(rows)

  def insert("unnest", rows),
    do: Bench.Copy.unnest(rows, " ON CONFLICT DO NOTHING", "bench_unnest")

  def insert("unnest_plain", rows), do: Bench.Copy.unnest(rows, "", "bench_unnest_plain")

  # What production would do: nothing of a refused batch is stored, so the
  # whole batch is sent again the way it is today.
  def with_fallback(method, rows) do
    insert(method, rows)
  rescue
    e in Postgrex.Error ->
      if e.postgres.code == :unique_violation,
        do: {:fallback, insert("conflict", rows)},
        else: reraise(e, __STACKTRACE__)
  end
end

defmodule Bench.Main do
  @moduledoc false
  alias Alternera.TrafficRepo
  alias Bench.{Copy, Rows, Write}

  @methods ~w(conflict plain copy unnest unnest_plain)

  def start do
    Logger.configure(level: :warning)
    if System.get_env("DB_NAME") != "bench", do: raise("DB_NAME must be bench: this truncates")

    for app <- [:ecto_sql, :postgrex, :telemetry, :uniq, :ash, :phoenix_pubsub],
        do: {:ok, _} = Application.ensure_all_started(app)

    config = [stacktrace: false, database: "bench", port: port(), hostname: "localhost"]

    {:ok, _} =
      TrafficRepo.start_link(config ++ [pool_size: 10, parameters: [application_name: "bench"]])

    {:ok, _} = Alternera.Repo.start_link(config ++ [pool_size: 2])

    # What the recorder reaches of the rest of the application.
    :ok = Alternera.Proxy.Interceptors.load!()

    {:ok, conn} = connect()
    {:ok, sampler} = connect()
    partitions(conn)
    Copy.prepare(conn)
    %{conn: conn, sampler: sampler}
  end

  defp port, do: String.to_integer(System.fetch_env!("DB_PORT"))

  defp connect do
    Postgrex.start_link(
      hostname: "localhost",
      port: port(),
      database: "bench",
      username: System.get_env("DB_USER", "postgres"),
      password: System.get_env("DB_PASSWORD", "postgres"),
      types: Alternera.PostgrexTypes,
      timeout: 120_000
    )
  end

  # The tenant's partition and its weeks, as PartitionManager makes them.
  defp partitions(conn) do
    alias Alternera.Partition.{Manager, Period}
    :ok = Manager.create_tenant_partition(:http_exchanges, Rows.tenant())

    for week <- -1..1 do
      period = Period.advance(Period.current(:week), week)
      :ok = Manager.create_time_partition(:http_exchanges, Rows.tenant(), period)
    end

    Postgrex.query!(conn, "TRUNCATE http_exchanges", [])
  end

  ## check: same rows from every method, and the fallback

  def check(%{conn: conn}) do
    for variant <- [:uniform, :mixed, :large] do
      rows = variant |> Rows.capture() |> Rows.fresh(1_000)

      # No pipeline ran for the captured rows: give some the ids of two.
      rows =
        for {row, n} <- Enum.with_index(rows) do
          if rem(n, 7) == 0,
            do:
              Map.put(
                row,
                :applied_pipeline_ids,
                for(_ <- 1..2, do: Ecto.UUID.dump!(Rows.uuid()))
              ),
            else: row
        end

      shapes = rows |> Enum.map(&(&1 |> Map.keys() |> Enum.sort())) |> Enum.uniq()
      cells = Enum.map(rows, &map_size/1)

      IO.puts(
        "#{variant}: #{length(shapes)} different column sets in 1000 rows, " <>
          "#{Enum.min(cells)}-#{Enum.max(cells)} columns set, " <>
          "#{shapes |> List.flatten() |> Enum.uniq() |> length()} in the union, " <>
          "#{Enum.sum(cells)} parameters"
      )

      stored =
        for method <- @methods do
          truncate(conn)
          Write.insert(method, rows)
          stored(conn)
        end

      [first | _] = stored

      IO.puts(
        "  stored rows: #{length(first)}; identical in all methods: #{Enum.all?(stored, &(&1 == first))}"
      )

      if length(first) != 1_000 or Enum.uniq(stored) != [first], do: raise("rows differ")

      for method <- ["plain", "copy", "unnest", "unnest_plain"],
          kind <- [:already_stored, :twice_in_batch] do
        truncate(conn)
        batch = Enum.take(rows, 500)

        {batch, expected} =
          case kind do
            :already_stored ->
              Write.insert("conflict", [Enum.at(batch, 250)])
              {batch, 499}

            :twice_in_batch ->
              {batch ++ [Enum.at(batch, 10)], 500}
          end

        result = Write.with_fallback(method, batch)
        now = stored(conn)
        ids = MapSet.new(batch, & &1.id)
        same = now == Enum.filter(first, fn [id, _] -> id in ids end)

        IO.puts(
          "  #{method}, #{kind}: #{inspect(result)}, #{length(now)} rows, as expected: #{same}"
        )

        wanted = if method == "unnest", do: expected, else: {:fallback, expected}
        if result != wanted or not same, do: raise("fallback failed")
      end
    end

    statement_cache()
    truncate(conn)
  end

  # Whole rows as text, so a value that differs anywhere shows.
  defp stored(conn) do
    Postgrex.query!(conn, "SELECT id, md5(e::text) FROM http_exchanges e ORDER BY id", []).rows
  end

  # Is the server's prepared statement the same one after the next batch?
  defp statement_cache do
    for variant <- [:uniform, :mixed], method <- ["conflict", "unnest"] do
      templates = Rows.capture(variant)

      times =
        TrafficRepo.checkout(fn ->
          for _ <- 1..20 do
            Write.insert(
              method,
              Rows.fresh(Tuple.to_list(templates) |> Enum.shuffle() |> List.to_tuple(), 500)
            )

            TrafficRepo.query!(
              "SELECT prepare_time::text FROM pg_prepared_statements WHERE name IN ('ecto_insert_all_http_exchanges', 'bench_unnest')"
            ).rows
          end
        end)

      IO.puts(
        "statement cache, #{variant}, #{method}: #{length(Enum.uniq(times))} prepares in 20 batches of 500"
      )
    end
  end

  defp truncate(conn), do: Postgrex.query!(conn, "TRUNCATE http_exchanges", [])

  ## time

  def time(state, variant, seed, out) do
    templates = Rows.capture(variant)
    :rand.seed(:exsss, {seed, seed, seed})

    cells =
      case System.get_env("BENCH_CELLS") do
        nil ->
          for m <- @methods, b <- [100, 500, 1000], w <- [1, 10], do: {m, b, w}

        text ->
          for cell <- String.split(text, ",") do
            [m, b, w] = String.split(cell, ":")
            {m, String.to_integer(b), String.to_integer(w)}
          end
      end

    # A round that is thrown away: connections, code and catalog caches.
    for {m, _, _} <- cells, do: run(state, templates, variant, {m, 500, 10}, 10_000)

    for cell <- Enum.shuffle(cells) do
      result = run(state, templates, variant, cell, rows(variant, cell))
      line = result |> Map.put(:seed, seed) |> JSON.encode!()
      File.write!(out, line <> "\n", [:append])
      IO.puts(line)
    end
  end

  # Small batches, as light traffic gives them: fewer rows, or it takes minutes.
  defp rows(_, {_, batch, _}) when batch < 100, do: batch * 1_000
  defp rows(:large, {_, _, 1}), do: 8_000
  defp rows(:large, _), do: 30_000
  defp rows(_, {_, _, 1}), do: 30_000
  defp rows(_, _), do: 100_000

  defp run(%{conn: conn} = state, templates, variant, {method, batch, writers}, count) do
    # As the buffer does it: the rows lie in a table, and a task per batch
    # copies out its own. A writer that held them all would spend its timed
    # batches collecting garbage.
    table = :ets.new(:bench_batches, [:public, :set, read_concurrency: true])

    templates
    |> Rows.fresh(count)
    |> Enum.chunk_every(batch)
    |> Enum.with_index(1)
    |> Enum.each(fn {rows, n} -> :ets.insert(table, {n, rows}) end)

    truncate(conn)
    Postgrex.query!(conn, "CHECKPOINT", [])
    Postgrex.query!(conn, "SELECT pg_advisory_lock(42)", [])
    parent = self()
    sampler = spawn_link(fn -> send(parent, {:waits, sample(state.sampler)}) end)
    next = :atomics.new(1, [])
    go = make_ref()

    pids =
      for _ <- 1..writers do
        spawn_link(fn ->
          receive do
            ^go -> send(parent, {:took, work(method, table, next, [])})
          end
        end)
      end

    :erlang.garbage_collect()
    Process.sleep(100)
    before = counters(conn)
    t0 = System.monotonic_time(:microsecond)
    for pid <- pids, do: send(pid, go)

    took =
      for _ <- pids,
          do:
            (receive do
               {:took, t} -> t
             end)

    wall = System.monotonic_time(:microsecond) - t0
    later = counters(conn)
    Postgrex.query!(conn, "SELECT pg_advisory_unlock(42)", [])

    waits =
      receive do
        {:waits, waits} -> waits
      end

    _ = sampler
    took = took |> List.flatten() |> Enum.sort()
    :ets.delete(table)

    %{rows: [[stored, heap, toast, index]]} =
      Postgrex.query!(
        conn,
        """
        SELECT (SELECT count(*) FROM http_exchanges),
               sum(pg_relation_size(relid)),
               sum(coalesce(pg_total_relation_size(nullif(c.reltoastrelid, 0)), 0)),
               sum(pg_indexes_size(relid))
        FROM pg_partition_tree('http_exchanges') t JOIN pg_class c ON c.oid = t.relid WHERE isleaf
        """,
        []
      )

    if stored != count, do: raise("#{stored} of #{count} rows stored")

    %{
      variant: variant,
      method: method,
      batch: batch,
      writers: writers,
      rows: count,
      rows_per_s: round(count * 1_000_000 / wall),
      batch_ms_p50: ms(took, 0.5),
      batch_ms_p95: ms(took, 0.95),
      elixir_cpu_us: per(later.vm_ms - before.vm_ms, count, 1000),
      reductions: per(later.reductions - before.reductions, count),
      pg_cpu_us: per(later.pg_ms - before.pg_ms, count, 1000),
      wal: per(later.lsn - before.lsn, count),
      lsn: [before.lsn, later.lsn],
      heap: per(int(heap), count),
      toast: per(int(toast), count),
      index: per(int(index), count),
      waits: waits
    }
  end

  defp work(method, table, next, took) do
    n = :atomics.add_get(next, 1, 1)

    if :ets.member(table, n) do
      task =
        Task.async(fn ->
          [{^n, rows}] = :ets.lookup(table, n)
          t0 = System.monotonic_time(:microsecond)
          Write.insert(method, rows)
          System.monotonic_time(:microsecond) - t0
        end)

      work(method, table, next, [Task.await(task, :infinity) | took])
    else
      took
    end
  end

  defp int(%Decimal{} = d), do: Decimal.to_integer(d)
  defp int(i), do: i
  defp per(n, count, factor \\ 1), do: Float.round(n * factor / count, 1)
  defp ms(sorted, q), do: Float.round(Enum.at(sorted, trunc(q * (length(sorted) - 1))) / 1000, 2)

  # CPU time of this VM, and of every process of the server but the sampler's.
  defp counters(conn) do
    %{rows: [[lsn, postmaster]]} =
      Postgrex.query!(
        conn,
        """
        SELECT (pg_current_wal_insert_lsn() - '0/0')::bigint,
               split_part(pg_read_file('postmaster.pid'), E'\\n', 1)::int
        """,
        []
      )

    %{rows: skip} =
      Postgrex.query!(
        conn,
        "SELECT pid FROM pg_stat_activity WHERE query LIKE '%bench_sampler%' AND pid <> pg_backend_pid()",
        []
      )

    skip = List.flatten(skip)
    {text, 0} = System.cmd("ps", ["-A", "-o", "pid=,ppid=,time="])

    pg_ms =
      for line <- String.split(text, "\n", trim: true),
          [pid, ppid, time] <- [String.split(line)],
          String.to_integer(ppid) == postmaster and String.to_integer(pid) not in skip,
          reduce: 0,
          do: (acc -> acc + cpu_ms(time))

    {vm_ms, _} = :erlang.statistics(:runtime)
    {reductions, _} = :erlang.statistics(:exact_reductions)
    %{lsn: lsn, pg_ms: pg_ms, vm_ms: vm_ms, reductions: reductions}
  end

  defp cpu_ms(time) do
    [seconds | larger] = time |> String.split(":") |> Enum.reverse()
    larger = Enum.with_index(larger, 1)
    minutes = Enum.reduce(larger, 0, fn {n, i}, acc -> acc + String.to_integer(n) * 60 ** i end)
    round((minutes + String.to_float(seconds)) * 1000)
  end

  # One statement that looks every 5 ms at what the writers wait for, until
  # the run lets go of lock 42.
  defp sample(conn) do
    Postgrex.query!(
      conn,
      """
      CREATE OR REPLACE FUNCTION bench_sampler() RETURNS TABLE (event text, n bigint) LANGUAGE plpgsql AS $$
      DECLARE seen jsonb[] := '{}';
      BEGIN
        WHILE NOT pg_try_advisory_lock_shared(42) LOOP
          PERFORM pg_stat_clear_snapshot();
          seen := seen || (SELECT jsonb_agg(coalesce(wait_event_type || '/' || wait_event, 'CPU'))
                           FROM pg_stat_activity WHERE application_name = 'bench' AND state <> 'idle');
          PERFORM pg_sleep(0.005);
        END LOOP;
        PERFORM pg_advisory_unlock_shared(42);
        RETURN QUERY SELECT e, count(*) FROM unnest(seen) s, jsonb_array_elements_text(s) e
                     WHERE jsonb_typeof(s) = 'array' GROUP BY 1;
      END $$
      """,
      []
    )

    %{rows: rows} = Postgrex.query!(conn, "SELECT * FROM bench_sampler()", [])
    Map.new(rows, fn [event, n] -> {event, n} end)
  end
end

state = Bench.Main.start()

case System.argv() do
  ["check"] ->
    Bench.Main.check(state)

  ["time", variant, seed, out] when variant in ~w(uniform mixed large) ->
    Bench.Main.time(state, String.to_atom(variant), String.to_integer(seed), out)
end
