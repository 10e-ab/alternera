defmodule AlterneraProxy.SystemTest.TrafficBound do
  @moduledoc """
  Time bounds for system-test reads of the partitioned traffic tables.

  `AlterneraProxy.Proxy.Preparations.RequireTimeRange` refuses any read of
  those tables that cannot prune partitions, so a verification query filtered
  only on `tenant_id` (or on `session_id`, or on `http_exchange_id`) comes
  back as an error — which every call site here turns into `nil`/`[]`, i.e.
  "the proxy never recorded it". Bounding the query is what tells the two
  apart.

  The bound is an `id` range, not a timestamp: the traffic tables are RANGE
  partitioned on their time-ordered UUIDv7 primary key, so only an id bound
  actually prunes (see the `TrafficQuery` moduledoc). A timestamp filter
  would satisfy the guard while still reading every partition.

  A system test reads back what it just wrote, seconds ago, so the default
  window is deliberately short. Widen it explicitly for the handful of
  assertions that reach back to an earlier phase of the same test.
  """

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.TrafficQuery

  @default_minutes 60

  @doc """
  Lower `id` bound for rows written in the last `minutes` (default one hour).

  Use it as `Ash.Query.filter(id >= ^TrafficBound.id_floor())`.
  """
  @spec id_floor(pos_integer()) :: String.t()
  def id_floor(minutes \\ @default_minutes) when is_integer(minutes) and minutes > 0 do
    DateTime.utc_now()
    |> DateTime.add(-minutes * 60, :second)
    |> UUIDv7.from_datetime()
  end

  @doc """
  Lower `id` bound for a row written *because of* another row — a test or pipeline
  execution recorded for an exchange, keyed by that exchange's id.

  Delegates to `TrafficQuery.id_floor_for/2` so the harness and the
  application agree on the rule (and on its clock-skew slack).
  """
  @spec id_floor_for(String.t()) :: String.t()
  def id_floor_for(related_id) when is_binary(related_id),
    do: TrafficQuery.id_floor_for(related_id)
end
