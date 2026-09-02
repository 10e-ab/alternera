defmodule ReactiveProxy.Proxy.TrafficQuery do
  @moduledoc """
  Helpers for querying the partitioned traffic tables.

  `ReactiveProxy.Proxy.Preparations.RequireTimeRange` refuses any read of
  those tables that cannot prune partitions. A few reads genuinely have to
  cross all of them — a retention sweep, an export, "the most recent
  execution of this test, whenever it was" — and they say so here rather
  than by accident:

      TestExecution
      |> Ash.Query.filter(test_id == ^id)
      |> TrafficQuery.all_history("latest execution for one test")
      |> Ash.read_one(...)

  The reason is mandatory and the call site is greppable, so the set of
  all-history readers stays small and reviewable instead of growing back
  into the default.
  """

  @doc """
  Marks a traffic-table query as a deliberate all-history read.

  `reason` is recorded on the query context; it exists to be read by the
  next person who wonders why this query has no bound.
  """
  @spec all_history(Ash.Query.t() | Ash.Resource.t(), String.t()) :: Ash.Query.t()
  def all_history(query_or_resource, reason) when is_binary(reason) and reason != "" do
    query_or_resource
    |> Ash.Query.new()
    |> Ash.Query.put_context(:unbounded_traffic_scan, reason)
  end
end
