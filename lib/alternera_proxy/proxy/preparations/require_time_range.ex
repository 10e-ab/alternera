defmodule AlterneraProxy.Proxy.Preparations.RequireTimeRange do
  @moduledoc """
  Refuses a read of a partitioned traffic table that cannot prune partitions.

  Installed via each traffic resource's `preparations` block, so it covers
  EVERY read action — `Ash.read`, `Ash.get`, `Ash.count!`, relationship
  loads, and any action added later — rather than the handful of search
  actions `LimitDefaultDateRange` opts into. The two are complementary:
  `LimitDefaultDateRange` supplies a default window for the UI search actions
  and caps the scan; this one makes the absence of a bound an error instead
  of a slow query.

  A query counts as bounded when any of these constrain it:

    * a filter touching the primary key (`id`) — ids are UUIDv7, so an
      equality or a range bound prunes partitions; this is what makes
      `Ash.get/3` and every FK-followed single-row fetch legal;
    * a filter on one of the resource's timestamp fields (`:fields` option,
      defaulting to the usual traffic timestamps);
    * `date_from` / `date_to` arguments, which the per-resource search
      preparation later turns into an id-range filter — they are user intent
      even before that rewrite happens;
    * an explicit `:unbounded_traffic_scan` context carrying a reason, for
      the handful of jobs (retention sweeps, exports) whose whole purpose is
      to cross partitions.

  See `AlterneraProxy.Proxy.Errors.TimeRangeRequired` for why this is enforced
  rather than documented.
  """

  use Ash.Resource.Preparation

  require Logger

  alias AlterneraProxy.Proxy.Errors.TimeRangeRequired

  @default_fields [:created_at, :inserted_at, :requested_at, :timestamp, :started_at]

  @impl true
  def prepare(query, opts, _context) do
    fields = Keyword.get(opts, :fields, @default_fields)

    # Two checkpoints, because no single one sees every query.
    #
    # `before_action` is the accurate one: preparations run inside
    # `for_read/4`, and the common shape is
    #
    #     Resource |> Ash.Query.for_read(:search, args) |> Ash.Query.filter(...)
    #
    # so at preparation time the caller's bound is not attached yet. The hook
    # runs once the query is fully built, immediately before the data layer.
    query = Ash.Query.before_action(query, &check(&1, fields))

    # But aggregate runs (`Ash.count!`, `Ash.aggregate`) never execute those
    # hooks — and an unbounded COUNT is precisely the query that scanned ten
    # gigabytes in `ProxyUser.destroy` and 500ed identity rotation. Those
    # arrive here fully built (the caller filters, THEN counts), so a query
    # that already carries a real filter can be judged now. A query with no
    # filter yet is still being assembled; it is left to the hook.
    if filtered_beyond_tenant?(query), do: check(query, fields), else: query
  end

  defp check(query, fields) do
    cond do
      not enforceable?(query) ->
        query

      bounded?(query, fields) ->
        query

      true ->
        Ash.Query.add_error(
          query,
          TimeRangeRequired.exception(resource: query.resource, fields: fields)
        )
    end
  end

  # Not every query reaching a read action is a query someone wrote.
  #
  # When a caller filters THROUGH a relationship, Ash resolves the related
  # resource with a query of its own — most often carrying nothing but that
  # resource's authorization filter (`tenant.memberships.user_id == ^actor`).
  # Every ref in such a filter walks a relationship path; a bound belongs on
  # the query the operator actually wrote, not on the subquery Ash generated
  # to answer it. A query with no refs at all is the opposite case — a bare
  # full-table read — and is exactly what this exists to stop.
  defp enforceable?(query) do
    case filter_refs(query) do
      [] -> true
      refs -> Enum.any?(refs, &own_ref?/1)
    end
  end

  defp bounded?(query, fields) do
    deliberate_unbounded_scan?(query) or
      explicit_date_args?(query) or
      filters_on?(query, [:id | fields])
  end

  # The reason is required: `put_context(:unbounded_traffic_scan, true)` is
  # not an escape hatch, a sentence explaining the sweep is.
  defp deliberate_unbounded_scan?(query) do
    is_binary(query.context[:unbounded_traffic_scan])
  end

  # Arguments, not filters: the search actions rewrite these into an id range
  # in a LATER preparation, so at this point they are only visible here.
  defp explicit_date_args?(query) do
    Ash.Query.get_argument(query, :date_from) != nil or
      Ash.Query.get_argument(query, :date_to) != nil
  end

  # Only the resource's OWN fields can bound it — `session.started_at` bounds
  # the sessions table, not this one.
  defp filters_on?(query, fields) do
    query
    |> filter_refs()
    |> Enum.filter(&own_ref?/1)
    |> Enum.any?(&(ref_name(&1) in fields))
  end

  # Ash's multitenancy adds `tenant_id` on its own, so it is not evidence
  # that the caller has finished building the query.
  defp filtered_beyond_tenant?(query) do
    query
    |> filter_refs()
    |> Enum.filter(&own_ref?/1)
    |> Enum.any?(&(ref_name(&1) not in [nil, :tenant_id]))
  end

  defp own_ref?(%{relationship_path: []}), do: true
  defp own_ref?(%{relationship_path: _}), do: false
  defp own_ref?(_), do: false

  defp filter_refs(%{filter: nil}), do: []

  defp filter_refs(%{filter: filter}) do
    # `list_refs/1`, not `list_predicates/1`: a predicate is an operator
    # struct (`%Eq{left: %Ref{}, right: _}`) with no `:attribute` key of its
    # own, so reaching for one raises — and the rescue below would then wave
    # every query through.
    Ash.Filter.list_refs(filter)
  rescue
    # An un-inspectable filter is not evidence of a missing bound, and this
    # preparation must never be the reason a working query starts failing on
    # a filter shape it did not anticipate. A synthetic `id` ref reads as
    # "bounded" to every caller of this function.
    error ->
      Logger.warning(
        "[RequireTimeRange] could not inspect filter, allowing query: #{Exception.message(error)}"
      )

      [%{attribute: :id, relationship_path: []}]
  end

  defp ref_name(%{attribute: attribute}) when is_atom(attribute), do: attribute
  defp ref_name(%{attribute: %{name: name}}), do: name
  defp ref_name(_), do: nil
end
