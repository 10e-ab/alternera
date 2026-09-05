defmodule ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow do
  @moduledoc """
  Gives a named read of a partitioned traffic table a default `id` window when
  the caller supplied none.

  `ReactiveProxy.Proxy.Preparations.RequireTimeRange` refuses a read that
  cannot prune partitions. For the search actions
  `ReactiveProxy.Proxy.Preparations.LimitDefaultDateRange` already supplies the
  missing bound — but only when the query carries no filter of its own, which
  is exactly what a *named* read like `active_sessions` or `by_upstream_host`
  does carry. Those actions were therefore refused outright on every call, from
  their own code-interface functions included.

  Hence this: the same idea as `LimitDefaultDateRange`'s 24h fallback, but
  keyed off whether the query is *bounded*, not whether it is *filtered*. A
  caller who names a window — an id range, a timestamp, `date_from`/`date_to`,
  or a deliberate all-history scan — keeps it untouched.

  The default is one unit of the tenant's retention period, matching
  `ReactiveProxy.Proxy.TrafficQuery.default_lookback_start/2` and the MCP query
  guards, so "no window given" means the same span everywhere.

  ## Options

    * `:anchor_argument` — an argument holding the id of the row this one was
      written *because of* (a session for its messages). The floor is then that
      row's own id rather than a wall-clock window, which is both tighter and
      correct for a row older than the window — see
      `ReactiveProxy.Proxy.TrafficQuery.id_floor_for/2`. Falls back to the
      tenant window when the argument is absent or unusable.
    * `:fields` — the resource's own timestamp attributes, for deciding whether
      the caller already bounded the query. Defaults to the usual traffic
      timestamps.
  """

  use Ash.Resource.Preparation

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Proxy.TrafficQuery

  @timestamp_fields [:created_at, :inserted_at, :requested_at, :timestamp, :started_at]

  @impl true
  def prepare(query, opts, _context) do
    if bounded?(query, Keyword.get(opts, :fields, @timestamp_fields)) do
      query
    else
      Ash.Query.do_filter(query,
        id: [greater_than_or_equal: floor_id(query, opts[:anchor_argument])]
      )
    end
  end

  defp floor_id(query, nil), do: tenant_window_floor(query)

  defp floor_id(query, anchor_argument) do
    case Ash.Query.get_argument(query, anchor_argument) do
      value when is_binary(value) -> TrafficQuery.id_floor_for(value)
      _absent -> tenant_window_floor(query)
    end
  end

  defp tenant_window_floor(query) do
    query.tenant
    |> TrafficQuery.default_lookback_start()
    |> UUIDv7.from_datetime()
  end

  defp bounded?(query, fields) do
    is_binary(query.context[:unbounded_traffic_scan]) or
      Ash.Query.get_argument(query, :date_from) != nil or
      Ash.Query.get_argument(query, :date_to) != nil or
      filters_on?(query, [:id | fields])
  end

  defp filters_on?(%{filter: nil}, _fields), do: false

  defp filters_on?(%{filter: filter}, fields) do
    filter
    |> Ash.Filter.list_refs()
    |> Enum.any?(fn
      %{relationship_path: [], attribute: attribute} when is_atom(attribute) ->
        attribute in fields

      %{relationship_path: [], attribute: %{name: name}} ->
        name in fields

      _ ->
        false
    end)
  rescue
    # An un-inspectable filter is not evidence that a bound is missing. Adding
    # one anyway would silently narrow a query the caller did bound;
    # RequireTimeRange still has the last word if it turns out unbounded.
    _error -> true
  end
end
