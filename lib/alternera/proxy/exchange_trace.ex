defmodule Alternera.Proxy.ExchangeTrace do
  @moduledoc """
  The exchanges of one trace (`Proxy.TraceContext`): a client exchange, the
  calls its pipelines made at any depth, and whatever else was recorded
  under the same trace id (an internal sender's requests, a client's
  separate requests under one `traceparent`).

  A member is a row whose `trace_id` is the trace, or the row whose own id
  is: an exchange that started a trace stores nothing for it
  (`trace_id` NULL), so every read is `trace_id == T or id == T`. A read
  given a `:correlation_id` (`Proxy.CorrelationHeader`) takes the exchanges
  that share that value too: an integration that hands on its own id and no
  `traceparent` leaves its calls in traces of their own.

  ## The time window

  Every read is bounded to 60 minutes (`window_minutes/0`) either side of an
  exchange the caller holds (`:around`, the expanded row), as an id range
  (`window/1`): `http_exchanges` is partitioned by id, so the range prunes
  to the partitions of those two hours. `Preparations.RequireTimeRange`
  counts any filter on `id` as a bound, which `trace_id == T or id == T`
  would satisfy without pruning anything; the explicit range is what keeps
  the read narrow. A trace's members are the exchanges of one request and
  its calls, seconds apart; a client that reuses one `traceparent` for
  hours sees the members within the window.

  Reads run as the system actor in the tenant, like
  `ExchangeCalls.count_calls/2`; a failed read is logged and returned as an
  error for the caller to show.
  """

  require Logger
  require Ash.Query

  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.HttpExchange
  alias Alternera.SystemActor

  # The most members a trace view shows; the filtered table pages the rest.
  @limit 200

  # How far either side of the exchange in hand a trace is read.
  @window_minutes 60

  @typedoc "One node of a trace's tree: a member, its calls, and whether its parent is gone."
  @type tree_node :: %{exchange: map(), children: [tree_node()], orphan?: boolean()}

  @typedoc "An inclusive id range: the lowest and the highest id a read admits."
  @type window :: {String.t(), String.t()}

  @doc "The most members `members/3` returns by default."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc "How many minutes either side of the exchange in hand a trace is read."
  @spec window_minutes() :: pos_integer()
  def window_minutes, do: @window_minutes

  @doc """
  The id range #{@window_minutes} minutes either side of the time of
  exchange id `around` (a UUIDv7). `:error` for an id that does not decode.
  """
  @spec window(String.t()) :: {:ok, window()} | :error
  def window(around) when is_binary(around) do
    case UUIDv7.to_datetime(around) do
      {:ok, at} ->
        {:ok,
         {UUIDv7.from_datetime(DateTime.add(at, -@window_minutes * 60, :second)),
          UUIDv7.upper_bound(DateTime.add(at, @window_minutes * 60, :second))}}

      {:error, _} ->
        :error
    end
  rescue
    # An id whose leading bits are not a real millisecond (a hand-edited
    # link) can decode to a time outside the calendar.
    ArgumentError -> :error
  end

  @doc """
  The query for the members of `trace_id` within `window`, oldest first, at
  most `limit` rows, with those of `correlation_id` when it is not nil.
  Read it with the tenant and an actor.
  """
  @spec members_query(String.t(), String.t(), window(), pos_integer(), String.t() | nil) ::
          Ash.Query.t()
  def members_query(tenant_id, trace_id, window, limit, correlation_id \\ nil) do
    tenant_id
    |> member_filter(trace_id, window, correlation_id)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.limit(limit)
  end

  defp member_filter(tenant_id, trace_id, {from, to}, nil) do
    Ash.Query.filter(
      HttpExchange,
      tenant_id == ^tenant_id and (trace_id == ^trace_id or id == ^trace_id) and id >= ^from and
        id <= ^to
    )
  end

  defp member_filter(tenant_id, trace_id, {from, to}, correlation_id) do
    Ash.Query.filter(
      HttpExchange,
      tenant_id == ^tenant_id and
        (trace_id == ^trace_id or id == ^trace_id or correlation_id == ^correlation_id) and
        id >= ^from and id <= ^to
    )
  end

  @doc """
  The members of `trace_id` within #{@window_minutes} minutes of the
  exchange `opts[:around]` (required), oldest first: `{:ok, %{rows:, more?:}}`,
  with `more?` true when there are more than `opts[:limit]` (default
  `limit/0`). `opts[:select]` narrows the columns read, and
  `opts[:correlation_id]` adds the exchanges that share that value.
  """
  @spec members(String.t(), String.t(), keyword()) ::
          {:ok, %{rows: [map()], more?: boolean()}} | {:error, term()}
  def members(tenant_id, trace_id, opts) do
    limit = Keyword.get(opts, :limit, @limit)

    with {:ok, window} <- window_of(opts) do
      tenant_id
      |> members_query(trace_id, window, limit + 1, Keyword.get(opts, :correlation_id))
      |> maybe_select(Keyword.get(opts, :select))
      |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
      |> case do
        {:ok, rows} ->
          {:ok, %{rows: Enum.take(rows, limit), more?: length(rows) > limit}}

        {:error, error} ->
          Logger.error(
            "Could not read the members of trace #{trace_id} of tenant #{tenant_id}: " <>
              inspect(error)
          )

          {:error, error}
      end
    end
  end

  # The window around `opts[:around]`; a read without one is a bug, so it
  # raises, and an id that does not decode is an error the caller shows.
  defp window_of(opts) do
    around = Keyword.fetch!(opts, :around)

    case window(around) do
      {:ok, window} ->
        {:ok, window}

      :error ->
        Logger.error("Trace read around #{inspect(around)}, which is not a UUIDv7; not read")
        {:error, :invalid_around}
    end
  end

  defp maybe_select(query, nil), do: query
  defp maybe_select(query, fields), do: Ash.Query.select(query, fields)

  @doc """
  How many exchanges the trace has within #{@window_minutes} minutes of the
  exchange `opts[:around]` (required), for the expanded row's
  "N exchanges", with those of `opts[:correlation_id]` as `members/3` has
  them. A failed count is logged and answers 0.
  """
  @spec count(String.t(), String.t(), keyword()) :: non_neg_integer()
  def count(tenant_id, trace_id, opts) do
    with {:ok, window} <- window_of(opts),
         {:ok, count} <-
           tenant_id
           |> member_filter(trace_id, window, Keyword.get(opts, :correlation_id))
           |> Ash.count(actor: SystemActor.new(), tenant: tenant_id) do
      count
    else
      {:error, :invalid_around} ->
        0

      {:error, error} ->
        Logger.error(
          "Could not count the members of trace #{trace_id} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        0
    end
  end

  @doc """
  The members nested by `parent_exchange_id`, each level oldest first. A
  member whose parent is not among them is a top-level node; it is marked
  `orphan?` when it has a parent (one retention dropped, or one outside the
  window), not when it is a root.
  """
  @spec tree([map()]) :: [tree_node()]
  def tree(rows) do
    ids = MapSet.new(rows, & &1.id)
    by_parent = Enum.group_by(rows, &parent_in(&1, ids))

    by_parent
    |> Map.get(:top, [])
    |> Enum.sort_by(& &1.id)
    |> Enum.map(&node(&1, by_parent, ids))
  end

  defp parent_in(%{parent_exchange_id: parent}, ids) when is_binary(parent) do
    if MapSet.member?(ids, parent), do: parent, else: :top
  end

  defp parent_in(_row, _ids), do: :top

  defp node(row, by_parent, ids) do
    children =
      by_parent
      |> Map.get(row.id, [])
      |> Enum.sort_by(& &1.id)
      |> Enum.map(&node(&1, by_parent, ids))

    parent = Map.get(row, :parent_exchange_id)

    %{
      exchange: row,
      children: children,
      orphan?: is_binary(parent) and not MapSet.member?(ids, parent)
    }
  end
end
