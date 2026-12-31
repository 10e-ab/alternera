defmodule Alternera.Proxy.RecordingCopy do
  @moduledoc """
  Writes a batch of recording rows with PostgreSQL's binary `COPY`, which
  costs both the server and this node about half the CPU per row that
  `insert_all` does for a wide table.

  `COPY` has three limits that `insert_all` does not, and the caller
  (`Alternera.Proxy.RecordingRetry.insert_classified/3`) meets each of them
  with `insert_all`:

    * It has no `ON CONFLICT`: a row that is in the table already refuses the
      whole batch.
    * It has no `DEFAULT` for one value: a row is sent with every column, and
      a column the row lacks with its default as read from the catalog. A
      default that is computed for each row cannot be sent, so a row that
      lacks such a column (`always_set/0`) is not written here.
    * It needs a transaction of its own, so nothing is written here for a
      caller that is in one: a refused batch would abort the caller's work.

  The columns, their types and their defaults are read once per repo and
  table and kept in `:persistent_term`. A column added meanwhile gets its
  default from the server until a row carries it; that row, or a batch refused
  for the shape of the table, makes the next one read the catalog again, at
  most once a minute.

  Values are encoded by Postgrex, through the `DBConnection.Query` protocol
  and a prepared statement that is never executed: it has one parameter per
  column, so it carries the encoder of each.
  """

  alias Ecto.Adapters.SQL

  # Never left to the default, which is `uuidv7()` or `now()`.
  @always_set ~w(id created_at requested_at)

  @header <<"PGCOPY\n", 255, "\r\n", 0, 0::32, 0::32>>
  @trailer <<-1::16>>

  @doc "The columns with a default that differs per row, which a row must carry."
  @spec always_set() :: [String.t()]
  def always_set, do: @always_set

  @doc """
  Writes `rows` in one `COPY`. All of them are durable on `{:ok, count}`, and
  none of them otherwise: `:not_written` for rows `COPY` cannot take,
  `{:error, exception}` for a batch that was refused or never reached the
  server. An exit of the pool checkout is the caller's to catch.
  """
  @spec insert(Ecto.Repo.t(), String.t(), [map()]) ::
          {:ok, non_neg_integer()} | :not_written | {:error, Exception.t()}
  def insert(repo, table, rows) do
    if repo.in_transaction?() do
      :not_written
    else
      write(repo, table, rows)
    end
  rescue
    exception ->
      if stale?(exception), do: forget_old(repo, table)
      {:error, exception}
  end

  # Whether what is kept about the table may be what is wrong: a changed column
  # or type, or types whose server stopped with the last connection. Not for a
  # refused value or a duplicate, and not for a database that is out of room,
  # connections or time: neither says anything about the table.
  @stale_codes ~w(0A000 08P01 22P03 22P04 XX000)

  defp stale?(%Postgrex.Error{postgres: %{pg_code: "42" <> _}}), do: true
  defp stale?(%Postgrex.Error{postgres: %{pg_code: code}}), do: code in @stale_codes
  defp stale?(%Postgrex.Error{}), do: true
  defp stale?(%DBConnection.EncodeError{}), do: true
  defp stale?(%ArgumentError{}), do: true
  defp stale?(_exception), do: false

  # Erasing a persistent term makes every process on the node collect its
  # garbage, and a refused value can look like a changed type. So what was read
  # less than this ago is kept whatever the error, and the batches in between go
  # with `insert_all`.
  @min_age_ms 60_000

  defp forget_old(repo, table) do
    case :persistent_term.get({__MODULE__, repo, table}, nil) do
      %{read_at: read_at} ->
        if System.monotonic_time(:millisecond) - read_at >= @min_age_ms,
          do: forget(repo, table),
          else: :ok

      nil ->
        :ok
    end
  end

  @doc "Drops what is kept about `table`; the next batch reads it again."
  @spec forget(Ecto.Repo.t(), String.t()) :: :ok
  def forget(repo, table) do
    :persistent_term.erase({__MODULE__, repo, table})
    :ok
  end

  defp write(repo, table, rows) do
    target = target(repo, table)

    # Encoded before the transaction, so that a value that cannot be encoded
    # opens none, and no connection is held meanwhile.
    case encode(rows, target, []) do
      {:ok, encoded} ->
        {:ok, _} =
          repo.transaction(fn ->
            Enum.into(
              [[@header, encoded, @trailer]],
              SQL.stream(repo, target.statement)
            )
          end)

        {:ok, length(rows)}

      :unknown_column ->
        forget_old(repo, table)
        :not_written

      :not_written ->
        :not_written
    end
  end

  defp encode([], _target, encoded), do: {:ok, Enum.reverse(encoded)}

  defp encode([row | rows], target, encoded) do
    case values(target.columns, row, [], 0) do
      :not_written ->
        :not_written

      # Every key of the row was a column.
      {values, found} when found == map_size(row) ->
        fields = DBConnection.Query.encode(target.query, values, [])
        encode(rows, target, [[target.count | fields] | encoded])

      _values_and_fewer ->
        :unknown_column
    end
  end

  defp values([], _row, values, found), do: {Enum.reverse(values), found}

  defp values([{column, default} | columns], row, values, found) do
    case row do
      %{^column => value} -> values(columns, row, [value | values], found + 1)
      _ when default == :always_set -> :not_written
      _ -> values(columns, row, [default | values], found)
    end
  end

  defp target(repo, table) do
    key = {__MODULE__, repo, table}

    case :persistent_term.get(key, nil) do
      nil ->
        target = read_target(repo, table)
        :persistent_term.put(key, target)
        target

      target ->
        target
    end
  end

  defp read_target(repo, table) do
    %{rows: columns} =
      repo.query!(
        """
        SELECT a.attname::text, pg_get_expr(d.adbin, d.adrelid)
        FROM pg_attribute a
        LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
        WHERE a.attrelid = $1::text::regclass AND a.attnum > 0
          AND NOT a.attisdropped AND a.attgenerated = ''
        ORDER BY a.attnum
        """,
        [table]
      )

    names = Enum.map(columns, fn [name, _default] -> name end)
    list = Enum.map_join(names, ", ", &quoted/1)
    params = Enum.map_join(1..length(names), ", ", &"$#{&1}")
    insert = "INSERT INTO #{quoted(table)} (#{list}) VALUES (#{params})"

    %{
      read_at: System.monotonic_time(:millisecond),
      columns: with_defaults(repo, columns),
      count: <<length(names)::16>>,
      query: prepare!(repo, insert),
      statement: "COPY #{quoted(table)} (#{list}) FROM STDIN (FORMAT binary)"
    }
  end

  # Each column with the value a row that lacks it is sent with.
  defp with_defaults(repo, columns) do
    constants =
      for [name, default] <- columns, default != nil, name not in @always_set, do: {name, default}

    %{rows: [values]} =
      repo.query!("SELECT " <> Enum.map_join(constants, ", ", fn {_name, sql} -> sql end))

    defaults =
      constants |> Enum.zip_with(values, fn {name, _sql}, v -> {name, v} end) |> Map.new()

    for [name, _default] <- columns do
      default = if name in @always_set, do: :always_set, else: defaults[name]
      # Atoms of our own schema, as many as the table has columns.
      {String.to_atom(name), default}
    end
  end

  # Unnamed, so nothing stays behind on the connection.
  defp prepare!(repo, statement) do
    meta = Ecto.Adapter.lookup_meta(repo.get_dynamic_repo())

    pool =
      case meta do
        %{partition_supervisor: {name, _}} -> {:via, PartitionSupervisor, {name, self()}}
        %{pid: pool} -> pool
      end

    Postgrex.prepare!(pool, "", statement, meta.opts)
  end

  defp quoted(name), do: ~s("#{name}")
end
