defmodule AlterneraProxy.Integration.PassthroughStatsAggregationTest do
  @moduledoc """
  `passthrough_stats` is a partitioned table, so the rollup's reads need a
  bound `RequireTimeRange` accepts. `period_start` is not one (the table is
  range-partitioned by id), and the hourly rollup used to fail every run with
  `TimeRangeRequired` before it reached a single row.
  """

  # `Manager.create_tenant_partition/1,2` takes ACCESS EXCLUSIVE on the shared
  # parent table and the sandbox transaction holds it for the rest of the test,
  # blocking every other async test's queries against that table. Not async —
  # see `Partition.Manager.create_tenant_partition/2`.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Proxy.PassthroughStats
  alias AlterneraProxy.Proxy.PassthroughStatsAggregator

  setup do
    tenant = create_tenant(%{name: "Passthrough Stats Rollup Test"})
    :ok = Manager.create_tenant_partition(:passthrough_stats, tenant.id)
    {year, week} = :calendar.iso_week_number(Date.to_erl(Date.utc_today()))
    :ok = Manager.create_week_partition(:passthrough_stats, tenant.id, year, week)

    %{tenant: tenant}
  end

  test "rolls minute rows past the minute-retention window into an hourly aggregate",
       %{tenant: tenant} do
    # Older than the 24h minute retention, newer than the 7d hourly window.
    period_start = DateTime.add(DateTime.utc_now(), -30, :hour)

    {:ok, minute_row} = create_minute_stat(tenant, period_start)

    assert :ok = PassthroughStatsAggregator.run()

    assert [hourly] = read_level(tenant, :hour)
    assert hourly.request_count == minute_row.request_count
    # The rolled-up minute row is deleted once aggregated.
    assert [] = read_level(tenant, :minute)
  end

  test "a second run for the same hour adds to the hourly aggregate", %{tenant: tenant} do
    # Minute rows for an hour can arrive after that hour was first rolled up.
    # The second run finds the existing hourly row and updates it — the branch
    # that failed on every call until PassthroughStats.update stopped trying
    # an atomic update.
    hour_start =
      DateTime.utc_now()
      |> DateTime.add(-30, :hour)
      |> Map.merge(%{minute: 0, second: 0, microsecond: {0, 6}})

    {:ok, first} = create_minute_stat(tenant, DateTime.add(hour_start, 5, :minute))
    assert :ok = PassthroughStatsAggregator.run()

    {:ok, second} = create_minute_stat(tenant, DateTime.add(hour_start, 20, :minute))
    assert :ok = PassthroughStatsAggregator.run()

    assert [hourly] = read_level(tenant, :hour)
    assert hourly.request_count == first.request_count + second.request_count
  end

  defp create_minute_stat(tenant, period_start) do
    PassthroughStats.create(
      %{
        tenant_id: tenant.id,
        period_start: period_start,
        period_end: DateTime.add(period_start, 60, :second),
        stats_type: :http_passthrough,
        host: "example.com",
        aggregation_level: :minute,
        connection_count: 2,
        request_count: 7,
        bytes_sent: 100,
        bytes_received: 200,
        total_response_time_us: 7000
      },
      tenant: tenant.id,
      actor: AlterneraProxy.SystemActor.new()
    )
  end

  defp read_level(tenant, level) do
    require Ash.Query

    PassthroughStats
    |> Ash.Query.filter(aggregation_level == ^level)
    |> Ash.Query.filter(inserted_at >= ^DateTime.add(DateTime.utc_now(), -1, :hour))
    |> Ash.read!(tenant: tenant.id, actor: AlterneraProxy.SystemActor.new())
  end
end
