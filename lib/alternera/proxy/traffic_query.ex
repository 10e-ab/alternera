defmodule Alternera.Proxy.TrafficQuery do
  @moduledoc """
  Helpers for querying the partitioned traffic tables.

  `Alternera.Proxy.Preparations.RequireTimeRange` refuses any read of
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

  alias Alternera.Partition.UUIDv7
  alias Alternera.Settings.Defaults

  @zero_uuid "00000000-0000-0000-0000-000000000000"

  @doc """
  Start of the default lookback window for a tenant: ONE unit of its
  configured retention period.

  Retention is configured as a number of partition intervals
  (`Tenant.partition_interval`, one of `:hour`, `:day`, `:week`, `:month`), so
  "one unit" means a day for a daily tenant, a week for a weekly one, a month
  for a monthly one — never "all history". An hourly tenant gets a day too
  (`default_window_start/2`): the hour is there to keep a partition small, and
  a lookup that finds nothing older than an hour would seem to have lost rows.

  This is the window a lookup falls back to when the caller gave no time range
  of their own. An unknown or unreadable tenant falls back to a week, the
  default interval for new tenants.

  Read from the tenant row rather than from `SettingsCache`: the cache map
  does not carry `partition_interval` (a lookup there silently returns the
  `:week` fallback for every tenant), and adding it would change where
  the old period tree's files are looked for — a separate, pre-existing bug
  with a data-migration cost of its own.
  """
  @spec default_lookback_start(String.t() | nil, DateTime.t()) :: DateTime.t()
  def default_lookback_start(tenant_id, now \\ DateTime.utc_now()) do
    tenant_id |> partition_interval() |> default_window_start(now)
  end

  @doc """
  Start of the default lookback window for a partition interval: one interval
  back, and a day for `:hour`. For callers that already hold the tenant.
  """
  @spec default_window_start(atom(), DateTime.t()) :: DateTime.t()
  def default_window_start(interval, now \\ DateTime.utc_now())
  def default_window_start(:hour, now), do: window_start(:hour, 24, now)
  def default_window_start(interval, now), do: window_start(interval, 1, now)

  @doc """
  Start of the window in which a tenant's rows can still EXIST: its retention
  period, in its own partition intervals.

  For a sweep whose job is to leave nothing behind — the boot pass that closes
  every session its previous run left open. One unit is the right default for
  a lookup or a periodic tick, but too narrow there: nothing else closes a
  live instance's own stale rows (`OrphanSweepWorker` covers dead and
  `NULL` instances only), so a row older than the window would stay open
  forever.

  `retention_periods` of 0 means "keep forever". No bounded query can promise
  closure for that, so the window is capped at the maximum retention the
  installation allows; a row older than THAT can still be stranded (a wrong
  status in the monitor for a session that ended long ago) and is reaped
  whenever the owning instance id goes away.
  """
  @spec retention_horizon_start(atom(), non_neg_integer(), DateTime.t()) :: DateTime.t()
  def retention_horizon_start(interval, retention_periods, now \\ DateTime.utc_now()) do
    periods =
      case retention_periods do
        n when is_integer(n) and n > 0 -> n
        _keep_forever_or_unset -> max_retention_periods(interval)
      end

    window_start(interval, periods, now)
  end

  @doc """
  Start of a window `count` partition intervals wide. The pure core of the
  functions above, for callers that already hold the tenant's settings.
  """
  @spec window_start(atom(), pos_integer(), DateTime.t()) :: DateTime.t()
  def window_start(interval, count, now \\ DateTime.utc_now())
      when is_integer(count) and count > 0 do
    DateTime.shift(now, lookback_shift(interval, count))
  end

  defp lookback_shift(:hour, count), do: [hour: -count]
  defp lookback_shift(:day, count), do: [day: -count]
  defp lookback_shift(:month, count), do: [month: -count]
  defp lookback_shift(_week, count), do: [week: -count]

  defp max_retention_periods(interval) do
    {_min, max} = Defaults.retention_bounds(interval)
    max
  end

  # The tenant row, not the settings cache — see default_lookback_start/2.
  defp partition_interval(tenant_id) when is_binary(tenant_id) do
    case Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, %{partition_interval: interval}} when interval in [:hour, :day, :week, :month] ->
        interval

      _ ->
        :week
    end
  end

  defp partition_interval(_tenant_id), do: :week

  @doc """
  Lower `id` bound for rows written *because of* another row.

  A pipeline execution, a test execution or a snapshot is written at or after the
  exchange it records, and every traffic id is a time-ordered UUIDv7 — so the
  related row's own id is a sound floor for the follow-up row, and it is a
  floor the partitioned table can prune on. That is what makes an
  `exchange_id == ^id` lookup legal without widening it to all history.

  `slack` (default one hour, expressed as a `DateTime.shift/2` argument)
  absorbs clock skew between the node that wrote the first row and the node
  that wrote the second. An id that is not a decodable UUIDv7 yields the zero
  UUID — a bound that prunes nothing, but keeps the query legal rather than
  raising in a caller that has no way to recover.
  """
  @spec id_floor_for(String.t(), Duration.t() | keyword()) :: String.t()
  def id_floor_for(related_id, slack \\ [hour: -1]) when is_binary(related_id) do
    case UUIDv7.to_datetime(related_id) do
      {:ok, written_at} ->
        written_at |> DateTime.shift(slack) |> floor_at_epoch() |> UUIDv7.from_datetime()

      {:error, :invalid_uuid} ->
        @zero_uuid
    end
  rescue
    # `to_datetime/1` checks that the id parses as a UUID, not that its leading
    # 48 bits are a real millisecond — a well-formed v4 (or a hand-edited link)
    # can decode to a time outside the calendar and raise. These ids arrive
    # from client params, so the answer is an empty result, never a crashed
    # LiveView.
    ArgumentError ->
      @zero_uuid
  end

  # `from_datetime/1` encodes the timestamp as an UNSIGNED 48-bit integer, so a
  # pre-epoch instant — an id from the first hour of 1970, or any non-v7 id
  # whose leading bytes are small — wraps to the year 10889 and yields a floor
  # that matches NOTHING. The epoch is the earliest meaningful floor.
  defp floor_at_epoch(%DateTime{} = dt) do
    if DateTime.to_unix(dt, :millisecond) < 0, do: DateTime.from_unix!(0), else: dt
  end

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
