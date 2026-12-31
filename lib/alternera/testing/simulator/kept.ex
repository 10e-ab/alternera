defmodule Alternera.Testing.Simulator.Kept do
  @moduledoc """
  The kept copy of a simulation's recorded window
  (`Testing.SimulationExchange`), read and written in bulk.

  A window can hold millions of exchanges, so nothing here loads it whole:
  the copy inserts page by page, the flows are put together by one statement
  in the database (`link/1`), and a run reads the clients' requests in the
  order of their time, a page at a time (`clients/3`), with the answers of
  just those flows (`answers/2`).

  ## What belongs together

  The rows that share `trace_id` are one flow. Its first row in time is the
  request a client made, if nothing of ours made it (`client` true after
  `link/1`), and the rest are the calls it led to. A flow whose first row is
  a pipeline's own call began before the window: it has no client's request,
  and nothing of it is sent.

  A call's `ordinal` is its place among its flow's calls to the same method,
  host and path. With `position`, the number another system gave the call,
  it says which recorded call a call of a run is (`Simulator.Answers`).
  """

  import Ecto.Query

  alias Alternera.Repo

  @table "simulation_exchanges"

  # A page of requests carries the bodies up to this size; a larger one is
  # read when its request is handed to the sender (`request_body/1`).
  @inline_body_bytes 65_536

  # What a run answers a call with, and how it is found.
  @answer_fields [
    :id,
    :root_id,
    :client,
    :by_pipeline,
    :position,
    :ordinal,
    :method,
    :host,
    :path,
    :status_code,
    :response_headers,
    :response_body,
    :response_problem,
    :response_time_us
  ]

  @doc "Removes the simulation's kept rows."
  @spec delete(String.t()) :: :ok
  def delete(simulation_id) do
    Repo.delete_all(from(e in @table, where: e.simulation_id == ^dump(simulation_id)))
    :ok
  end

  @doc "Inserts rows as `Simulator.Recording` makes them; ids as strings."
  @spec insert([map()]) :: :ok
  def insert([]), do: :ok

  def insert(rows) do
    Repo.insert_all(@table, Enum.map(rows, &dumped/1))
    :ok
  end

  defp dumped(row) do
    row
    |> Map.update!(:id, &dump/1)
    |> Map.update!(:tenant_id, &dump/1)
    |> Map.update!(:simulation_id, &dump/1)
    |> Map.update!(:exchange_id, &dump/1)
    |> Map.update!(:trace_id, &dump/1)
    |> Map.update!(:direction, &to_string/1)
  end

  # What a kept row takes besides its headers and bodies, about.
  @row_bytes 300

  @doc "About how many bytes `rows` take, as `insert/1` stores them."
  @spec bytes([map()]) :: non_neg_integer()
  def bytes(rows), do: rows |> Enum.map(&row_bytes/1) |> Enum.sum()

  defp row_bytes(row) do
    @row_bytes + byte_size(row.request_body || <<>>) + byte_size(row.response_body || <<>>) +
      :erlang.external_size(row.request_headers) + :erlang.external_size(row.response_headers)
  end

  @doc """
  About how many bytes the tenant's simulations keep of recorded traffic. A
  ready copy says so itself (`bytes` in the simulation's `recording`); the
  rows of one made before that was written are summed.
  """
  @spec tenant_bytes(String.t()) :: non_neg_integer()
  def tenant_bytes(tenant_id) do
    %{rows: [[bytes]]} =
      Repo.query!(
        """
        SELECT coalesce(sum(coalesce(
          (s.recording->>'bytes')::bigint,
          (SELECT sum(
             $2::bigint + coalesce(octet_length(e.request_body), 0)
             + coalesce(octet_length(e.response_body), 0)
             + coalesce(pg_column_size(e.request_headers), 0)
             + coalesce(pg_column_size(e.response_headers), 0))
           FROM simulation_exchanges e WHERE e.simulation_id = s.id),
          0)), 0)::bigint
        FROM simulations s
        WHERE s.tenant_id = $1
        """,
        [dump(tenant_id), @row_bytes],
        timeout: :infinity
      )

    bytes
  end

  @doc """
  Puts the flows together: which row is the client's request, which request
  each row belongs to, and each call's place among the calls like it.
  """
  @spec link(String.t()) :: :ok
  def link(simulation_id) do
    Repo.query!(
      """
      WITH flows AS (
        SELECT id,
               first_value(id) OVER flow AS root,
               row_number() OVER flow = 1 AND client AS client
        FROM simulation_exchanges
        WHERE simulation_id = $1
        WINDOW flow AS (PARTITION BY trace_id ORDER BY offset_us, id)
      ), placed AS (
        SELECT e.id, f.root, f.client,
               row_number() OVER (
                 PARTITION BY f.root, f.client, e.method, e.host, e.path
                 ORDER BY e.offset_us, e.id
               ) AS ordinal
        FROM simulation_exchanges e
        JOIN flows f ON f.id = e.id
        WHERE e.simulation_id = $1
      )
      UPDATE simulation_exchanges e
      SET root_id = p.root, client = p.client, ordinal = p.ordinal
      FROM placed p
      WHERE e.id = p.id AND e.simulation_id = $1
      """,
      [dump(simulation_id)],
      timeout: :infinity
    )

    :ok
  end

  @doc """
  What the copy holds: the clients' requests, the calls they led to, and how
  many of the requests cannot be sent as they are, by why.
  """
  @spec counts(String.t()) :: map()
  def counts(simulation_id) do
    rows =
      Repo.all(
        from(e in @table,
          where: e.simulation_id == ^dump(simulation_id),
          group_by: [e.client, e.request_problem],
          select: {e.client, e.request_problem, count()}
        )
      )

    Enum.reduce(rows, %{"requests" => 0, "calls" => 0, "problems" => %{}}, fn
      {true, nil, n}, acc ->
        Map.update!(acc, "requests", &(&1 + n))

      {true, problem, n}, acc ->
        acc
        |> Map.update!("requests", &(&1 + n))
        |> update_in(["problems", problem], &((&1 || 0) + n))

      {false, _problem, n}, acc ->
        Map.update!(acc, "calls", &(&1 + n))
    end)
  end

  @doc """
  The next clients' requests after `cursor` (`{offset_us, id}`, or nil for
  the first), in the order of their time, at most `limit`.
  """
  @spec clients(String.t(), {integer(), String.t()} | nil, pos_integer()) :: [map()]
  def clients(simulation_id, cursor, limit) do
    from(e in @table,
      where: e.simulation_id == ^dump(simulation_id) and e.client,
      order_by: [e.offset_us, e.id],
      limit: ^limit,
      select: %{
        id: e.id,
        offset_us: e.offset_us,
        direction: e.direction,
        method: e.method,
        url: e.url,
        host: e.host,
        path: e.path,
        request_headers: e.request_headers,
        request_body:
          fragment(
            "CASE WHEN octet_length(?) <= ? THEN ? END",
            e.request_body,
            ^@inline_body_bytes,
            e.request_body
          ),
        body_bytes: fragment("coalesce(octet_length(?), 0)", e.request_body),
        request_problem: e.request_problem,
        redacted: e.redacted,
        response_time_us: e.response_time_us
      }
    )
    |> after_cursor(cursor)
    |> Repo.all()
    |> Enum.map(&loaded/1)
  end

  defp after_cursor(query, nil), do: query

  defp after_cursor(query, {offset_us, id}) do
    id = dump(id)

    where(
      query,
      [e],
      e.offset_us > ^offset_us or (e.offset_us == ^offset_us and e.id > ^id)
    )
  end

  @doc "The request body of the kept row `id`, or nil."
  @spec request_body(String.t()) :: binary() | nil
  def request_body(id) do
    Repo.one(from(e in @table, where: e.id == ^dump(id), select: e.request_body))
  end

  @doc "The recorded answer of the kept row `id`: its status, headers and body, or nil."
  @spec response(String.t()) :: map() | nil
  def response(id) do
    Repo.one(
      from(e in @table,
        where: e.id == ^dump(id),
        select: %{
          status: e.status_code,
          headers: e.response_headers,
          body: e.response_body
        }
      )
    )
  end

  @doc "The answers of the flows of the clients' requests `root_ids`: theirs and their calls'."
  @spec answers(String.t(), [String.t()]) :: [map()]
  def answers(_simulation_id, []), do: []

  def answers(simulation_id, root_ids) do
    roots = Enum.map(root_ids, &dump/1)

    from(e in @table,
      where: e.simulation_id == ^dump(simulation_id) and e.root_id in ^roots,
      select: map(e, ^@answer_fields)
    )
    |> Repo.all()
    |> Enum.map(&loaded/1)
  end

  @doc """
  The redacted fields of the clients' requests, each with how many requests
  it is in, the most frequent first.
  """
  @spec redacted_fields(String.t(), pos_integer()) :: [%{field: String.t(), count: integer()}]
  def redacted_fields(simulation_id, limit \\ 50) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT field, count(*)
        FROM simulation_exchanges, unnest(redacted) AS field
        WHERE simulation_id = $1 AND client
        GROUP BY field
        ORDER BY count(*) DESC, field
        LIMIT $2
        """,
        [dump(simulation_id), limit]
      )

    for [field, count] <- rows, do: %{field: field, count: count}
  end

  @doc """
  The window's rows by method, host and path, for saying which send row or
  answer rule each falls under: at most `limit` groups, the most frequent
  first, each with the `count` of rows it stands for and one of their URLs.
  `client` picks the clients' requests or the calls they led to.
  """
  @spec heads(String.t(), boolean(), pos_integer()) :: [map()]
  def heads(simulation_id, client, limit \\ 2_000) do
    from(e in @table,
      where:
        e.simulation_id == ^dump(simulation_id) and e.client == ^client and
          not is_nil(e.root_id),
      group_by: [e.method, e.host, e.path, e.direction],
      order_by: [desc: count()],
      limit: ^limit,
      select: %{
        method: e.method,
        host: e.host,
        path: e.path,
        direction: e.direction,
        count: count(),
        unsendable: filter(count(), not is_nil(e.request_problem)),
        redacted: filter(count(), e.request_problem == "redacted"),
        unanswerable: filter(count(), not is_nil(e.response_problem)),
        url: min(e.url)
      }
    )
    |> Repo.all()
  end

  @doc """
  The calls the clients' requests led to, by the method, host and path of
  the request and of the call: at most `limit` groups, the most frequent
  first, each with its `count` and one of the calls' URLs.
  """
  @spec led_to(String.t(), pos_integer()) :: [map()]
  def led_to(simulation_id, limit \\ 2_000) do
    id = dump(simulation_id)

    from(c in @table,
      join: r in @table,
      on: r.id == c.root_id and r.simulation_id == ^id,
      where: c.simulation_id == ^id and not c.client and r.client,
      group_by: [r.method, r.host, r.path, c.method, c.host, c.path],
      order_by: [desc: count()],
      limit: ^limit,
      select: %{
        root_method: r.method,
        root_host: r.host,
        root_path: r.path,
        method: c.method,
        host: c.host,
        path: c.path,
        count: count(),
        unanswerable: filter(count(), not is_nil(c.response_problem)),
        url: min(c.url)
      }
    )
    |> Repo.all()
  end

  defp loaded(row) do
    row
    |> load_id(:id)
    |> load_id(:root_id)
    |> then(fn
      %{direction: direction} = row when is_binary(direction) ->
        %{row | direction: String.to_existing_atom(direction)}

      row ->
        row
    end)
  end

  defp load_id(row, key) do
    case row do
      %{^key => <<_::128>> = raw} -> %{row | key => Ecto.UUID.load!(raw)}
      row -> row
    end
  end

  defp dump(id), do: Ecto.UUID.dump!(id)
end
