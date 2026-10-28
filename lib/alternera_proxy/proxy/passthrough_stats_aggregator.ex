defmodule AlterneraProxy.Proxy.PassthroughStatsAggregator do
  @moduledoc """
  Aggregation + cleanup logic for passthrough statistics.

  Aggregation strategy:
  - Minute-level data: Kept for 24 hours
  - Hourly aggregates: Created for data 24h-7d old
  - Daily aggregates: Created for data 7d-30d old
  - Data older than 30 days: Deleted

  This used to be a per-node GenServer ticking hourly. That made it run on
  EVERY instance, double-counting rollups and racing on the delete of the
  aggregated minute rows. It is now driven by `PassthroughStatsWorker`, an Oban
  cron job that (like the other rollup/cleanup workers) executes exactly once
  cluster-wide via the shared DB. This module is now a plain library of
  functions; `run/0` is the single entry point.
  """

  require Logger
  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.PassthroughStats
  alias AlterneraProxy.Settings.Defaults

  defp minute_retention_hours,
    do: Defaults.monitoring(:stats_minute_retention_hours, 24)

  defp hourly_retention_days,
    do: Defaults.monitoring(:stats_hourly_retention_days, 7)

  defp daily_retention_days,
    do: Defaults.monitoring(:stats_daily_retention_days, 30)

  @doc """
  Runs one aggregation + cleanup pass. Invoked by `PassthroughStatsWorker`
  (Oban), so it runs once per hour cluster-wide rather than once per node.
  """
  @spec run() :: :ok
  def run do
    Logger.info("Starting passthrough stats aggregation and cleanup")

    try do
      perform_aggregation()
      cleanup_old_data()
    rescue
      error ->
        Logger.error("Error during aggregation: #{inspect(error)}")
    end

    :ok
  end

  defp perform_aggregation do
    now = DateTime.utc_now()

    # Get all tenants - only need id for aggregation
    query = Tenant |> Ash.Query.select([:id])

    case Ash.read(query, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, tenants} ->
        Enum.each(tenants, fn tenant ->
          aggregate_hourly_data(tenant.id, now)
          aggregate_daily_data(tenant.id, now)
        end)

      {:error, error} ->
        Logger.error("Failed to fetch tenants for aggregation: #{inspect(error)}")
    end
  end

  defp aggregate_hourly_data(tenant_id, now) do
    # Aggregate minute-level data older than 24 hours into hourly data
    start_time = DateTime.add(now, -hourly_retention_days() * 24 * 60 * 60, :second)
    end_time = DateTime.add(now, -minute_retention_hours() * 60 * 60, :second)

    # Query minute-level data that needs to be aggregated
    import Ash.Query

    # `period_start` selects the right rows; the id FLOOR is what lets Postgres
    # skip partitions. Sub-partitions are `RANGE (id)` over a time-ordered
    # UUIDv7, so only an id bound prunes — a `period_start` (or `inserted_at`)
    # filter satisfies `RequireTimeRange` while still reading every partition.
    #
    # Only a floor, never a ceiling: an aggregate's id encodes when the ROLLUP
    # ran, not the period it covers, so an id ceiling would hide exactly the
    # historical aggregates this pass exists to find. The floor is sound in the
    # other direction — a row is always written at or after its own period.
    query =
      PassthroughStats
      |> filter(tenant_id == ^tenant_id)
      |> filter(aggregation_level == :minute)
      |> filter(id >= ^UUIDv7.from_datetime(start_time))
      |> filter(period_start >= ^start_time)
      |> filter(period_start < ^end_time)
      |> Ash.Query.select(passthrough_stats_fields())

    case Ash.read(query, tenant: tenant_id, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, minute_stats} ->
        # Group by hour, stats_type, and host
        minute_stats
        |> Enum.group_by(fn stat ->
          hour_start = truncate_to_hour(stat.period_start)
          {hour_start, stat.stats_type, stat.host}
        end)
        |> Enum.each(fn {{hour_start, stats_type, host}, stats} ->
          create_hourly_aggregate(tenant_id, hour_start, stats_type, host, stats)
        end)

        # Delete the minute-level data that was aggregated
        Enum.each(minute_stats, fn stat ->
          case Ash.destroy(stat, actor: AlterneraProxy.SystemActor.new()) do
            :ok ->
              :ok

            {:error, error} ->
              Logger.error("Failed to delete minute stat #{stat.id}: #{inspect(error)}")
          end
        end)

      {:error, error} ->
        Logger.error("Failed to fetch minute stats for hourly aggregation: #{inspect(error)}")
    end
  end

  defp aggregate_daily_data(tenant_id, now) do
    # Aggregate hourly data older than 7 days into daily data
    start_time = DateTime.add(now, -daily_retention_days() * 24 * 60 * 60, :second)
    end_time = DateTime.add(now, -hourly_retention_days() * 24 * 60 * 60, :second)

    import Ash.Query

    # Id floor as in aggregate_hourly_data/2: an hourly aggregate is created by
    # a run that happens after the hour it covers, so its id never sorts below
    # its own period_start.
    query =
      PassthroughStats
      |> filter(tenant_id == ^tenant_id)
      |> filter(aggregation_level == :hour)
      |> filter(id >= ^UUIDv7.from_datetime(start_time))
      |> filter(period_start >= ^start_time)
      |> filter(period_start < ^end_time)
      |> Ash.Query.select(passthrough_stats_fields())

    case Ash.read(query, tenant: tenant_id, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, hourly_stats} ->
        # Group by day, stats_type, and host
        hourly_stats
        |> Enum.group_by(fn stat ->
          day_start = truncate_to_day(stat.period_start)
          {day_start, stat.stats_type, stat.host}
        end)
        |> Enum.each(fn {{day_start, stats_type, host}, stats} ->
          create_daily_aggregate(tenant_id, day_start, stats_type, host, stats)
        end)

        # Delete the hourly data that was aggregated
        Enum.each(hourly_stats, fn stat ->
          case Ash.destroy(stat, actor: AlterneraProxy.SystemActor.new()) do
            :ok ->
              :ok

            {:error, error} ->
              Logger.error("Failed to delete hourly stat #{stat.id}: #{inspect(error)}")
          end
        end)

      {:error, error} ->
        Logger.error("Failed to fetch hourly stats for daily aggregation: #{inspect(error)}")
    end
  end

  defp cleanup_old_data do
    # Delete data older than 30 days
    # Use Ecto directly to bypass Ash multitenancy requirement for cross-tenant cleanup
    cutoff_time =
      DateTime.add(DateTime.utc_now(), -daily_retention_days() * 24 * 60 * 60, :second)

    import Ecto.Query

    {deleted, _} =
      from(s in "passthrough_stats", where: s.period_start < ^cutoff_time)
      |> AlterneraProxy.Repo.delete_all()

    if deleted > 0 do
      Logger.info("Cleaned up #{deleted} old passthrough stats records")
    end
  rescue
    error ->
      Logger.error("Failed to cleanup old passthrough stats: #{inspect(error)}")
  end

  defp create_hourly_aggregate(tenant_id, hour_start, stats_type, host, stats) do
    hour_end = DateTime.add(hour_start, 60 * 60, :second)

    # Calculate aggregated values
    aggregated = aggregate_stats(stats)

    # Check if aggregate already exists
    import Ash.Query

    query =
      PassthroughStats
      |> filter(tenant_id == ^tenant_id)
      |> filter(id >= ^UUIDv7.from_datetime(hour_start))
      |> filter(period_start == ^hour_start)
      |> filter(stats_type == ^stats_type)
      |> filter(host == ^host)
      |> filter(aggregation_level == :hour)

    case Ash.read_one(query, tenant: tenant_id, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, nil} ->
        # Create new hourly aggregate
        PassthroughStats.create(
          %{
            tenant_id: tenant_id,
            period_start: hour_start,
            period_end: hour_end,
            stats_type: stats_type,
            host: host,
            aggregation_level: :hour,
            connection_count: aggregated.connection_count,
            request_count: aggregated.request_count,
            bytes_sent: aggregated.bytes_sent,
            bytes_received: aggregated.bytes_received,
            total_response_time_us: aggregated.total_response_time_us,
            min_response_time_us: aggregated.min_response_time_us,
            max_response_time_us: aggregated.max_response_time_us,
            avg_response_time_us: aggregated.avg_response_time_us,
            status_codes: aggregated.status_codes,
            fallback_reasons: aggregated.fallback_reasons,
            last_request_at: aggregated.last_request_at,
            last_request_host: aggregated.last_request_host
          },
          tenant: tenant_id,
          actor: AlterneraProxy.SystemActor.new()
        )

      {:ok, existing} ->
        # Minute rows for this hour that arrived after it was first rolled up:
        # fold them INTO the existing aggregate. Writing `aggregated` alone
        # replaced the hour's totals with the late batch's, and the rows behind
        # the earlier totals are already deleted.
        PassthroughStats.update(existing, aggregate_stats([existing | stats]),
          tenant: tenant_id,
          actor: AlterneraProxy.SystemActor.new()
        )

      {:error, error} ->
        Logger.error("Failed to check for existing hourly aggregate: #{inspect(error)}")
    end
    |> log_write_failure("hourly", tenant_id, host)
  end

  defp create_daily_aggregate(tenant_id, day_start, stats_type, host, stats) do
    day_end = DateTime.add(day_start, 24 * 60 * 60, :second)

    aggregated = aggregate_stats(stats)

    import Ash.Query

    query =
      PassthroughStats
      |> filter(tenant_id == ^tenant_id)
      |> filter(id >= ^UUIDv7.from_datetime(day_start))
      |> filter(period_start == ^day_start)
      |> filter(stats_type == ^stats_type)
      |> filter(host == ^host)
      |> filter(aggregation_level == :day)

    case Ash.read_one(query, tenant: tenant_id, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, nil} ->
        PassthroughStats.create(
          %{
            tenant_id: tenant_id,
            period_start: day_start,
            period_end: day_end,
            stats_type: stats_type,
            host: host,
            aggregation_level: :day,
            connection_count: aggregated.connection_count,
            request_count: aggregated.request_count,
            bytes_sent: aggregated.bytes_sent,
            bytes_received: aggregated.bytes_received,
            total_response_time_us: aggregated.total_response_time_us,
            min_response_time_us: aggregated.min_response_time_us,
            max_response_time_us: aggregated.max_response_time_us,
            avg_response_time_us: aggregated.avg_response_time_us,
            status_codes: aggregated.status_codes,
            fallback_reasons: aggregated.fallback_reasons,
            last_request_at: aggregated.last_request_at,
            last_request_host: aggregated.last_request_host
          },
          tenant: tenant_id,
          actor: AlterneraProxy.SystemActor.new()
        )

      {:ok, existing} ->
        # As for the hourly aggregate: add to it, never replace it.
        PassthroughStats.update(existing, aggregate_stats([existing | stats]),
          tenant: tenant_id,
          actor: AlterneraProxy.SystemActor.new()
        )

      {:error, error} ->
        Logger.error("Failed to check for existing daily aggregate: #{inspect(error)}")
    end
    |> log_write_failure("daily", tenant_id, host)
  end

  # The create/update results above are otherwise dropped on the floor, which
  # is how a PassthroughStats.update that could never succeed went unnoticed.
  defp log_write_failure({:error, error}, level, tenant_id, host) do
    Logger.error(
      "Failed to write #{level} passthrough aggregate for tenant #{tenant_id}, " <>
        "host #{inspect(host)}: #{inspect(error)}"
    )

    {:error, error}
  end

  defp log_write_failure(result, _level, _tenant_id, _host), do: result

  defp aggregate_stats(stats) do
    Enum.reduce(
      stats,
      %{
        connection_count: 0,
        request_count: 0,
        bytes_sent: 0,
        bytes_received: 0,
        total_response_time_us: 0,
        min_response_time_us: nil,
        max_response_time_us: nil,
        status_codes: %{},
        fallback_reasons: %{},
        last_request_at: nil,
        last_request_host: nil
      },
      fn stat, acc ->
        %{
          connection_count: acc.connection_count + (stat.connection_count || 0),
          request_count: acc.request_count + (stat.request_count || 0),
          bytes_sent: acc.bytes_sent + (stat.bytes_sent || 0),
          bytes_received: acc.bytes_received + (stat.bytes_received || 0),
          total_response_time_us: acc.total_response_time_us + (stat.total_response_time_us || 0),
          min_response_time_us: min_value(acc.min_response_time_us, stat.min_response_time_us),
          max_response_time_us: max_value(acc.max_response_time_us, stat.max_response_time_us),
          status_codes: merge_maps(acc.status_codes, stat.status_codes || %{}),
          fallback_reasons: merge_maps(acc.fallback_reasons, stat.fallback_reasons || %{}),
          last_request_at: latest_timestamp(acc.last_request_at, stat.last_request_at),
          last_request_host:
            latest_host(
              acc.last_request_at,
              stat.last_request_at,
              acc.last_request_host,
              stat.last_request_host
            )
        }
      end
    )
    |> Map.put(:avg_response_time_us, calculate_avg_response_time(stats))
  end

  defp calculate_avg_response_time(stats) do
    total_requests = Enum.sum(Enum.map(stats, &(&1.request_count || 0)))
    total_time = Enum.sum(Enum.map(stats, &(&1.total_response_time_us || 0)))

    if total_requests > 0 do
      div(total_time, total_requests)
    else
      0
    end
  end

  defp merge_maps(map1, map2) do
    Map.merge(map1, map2, fn _k, v1, v2 -> v1 + v2 end)
  end

  defp min_value(nil, v), do: v
  defp min_value(v, nil), do: v
  defp min_value(v1, v2), do: min(v1, v2)

  defp max_value(nil, v), do: v
  defp max_value(v, nil), do: v
  defp max_value(v1, v2), do: max(v1, v2)

  defp latest_timestamp(nil, t), do: t
  defp latest_timestamp(t, nil), do: t

  defp latest_timestamp(t1, t2) do
    if DateTime.compare(t1, t2) == :gt, do: t1, else: t2
  end

  defp latest_host(nil, _t2, _h1, h2), do: h2
  defp latest_host(_t1, nil, h1, _h2), do: h1

  defp latest_host(t1, t2, h1, h2) do
    if DateTime.compare(t1, t2) == :gt, do: h1, else: h2
  end

  defp truncate_to_hour(datetime) do
    datetime
    |> DateTime.truncate(:second)
    |> Map.put(:minute, 0)
    |> Map.put(:second, 0)
    |> Map.put(:microsecond, {0, 6})
  end

  defp truncate_to_day(datetime) do
    datetime
    |> DateTime.truncate(:second)
    |> Map.put(:hour, 0)
    |> Map.put(:minute, 0)
    |> Map.put(:second, 0)
    |> Map.put(:microsecond, {0, 6})
  end

  # Fields needed for aggregation calculations
  defp passthrough_stats_fields do
    [
      :id,
      :period_start,
      :stats_type,
      :host,
      :connection_count,
      :request_count,
      :bytes_sent,
      :bytes_received,
      :total_response_time_us,
      :min_response_time_us,
      :max_response_time_us,
      :status_codes,
      :fallback_reasons,
      :last_request_at,
      :last_request_host
    ]
  end
end
