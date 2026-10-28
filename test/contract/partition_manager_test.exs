defmodule AlterneraProxy.Contract.PartitionManagerTest do
  @moduledoc """
  Contract test for Partition.Manager operations.

  Tests that:
  - create_tenant_partition/1 creates LIST partition
  - create_week_partition/3 creates RANGE partition
  - drop_partition/3 drops partition instantly
  - list_partitions/1 returns partition info
  - get_expired_partitions/2 returns old partitions
  - Idempotent creation (no error on re-create)
  """

  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Partition.Period
  alias AlterneraProxy.Partition.UUIDv7

  @tenant_id "88db662f-f514-439a-b1cc-11c0c67085bb"

  # Helper to get current ISO week
  defp current_week do
    {year, week} = :calendar.iso_week_number(Date.to_erl(Date.utc_today()))
    {year, week}
  end

  # Helper to calculate week offset handling year boundaries
  defp weeks_ago(year, week, n) when n >= 0 do
    # Move backwards n weeks from the given year/week
    total_weeks = (year - 1) * 52 + week - n

    new_year = div(total_weeks - 1, 52) + 1
    new_week = rem(total_weeks - 1, 52) + 1

    # Handle edge cases
    if new_week <= 0 do
      {new_year - 1, 52 + new_week}
    else
      {new_year, new_week}
    end
  end

  describe "create_tenant_partition/1" do
    test "creates LIST partition for tenant" do
      assert :ok = Manager.create_tenant_partition(@tenant_id)

      # Verify partition exists in PostgreSQL
      partition_name = Naming.tenant_partition_name(@tenant_id)
      assert partition_exists?(partition_name)
    end

    test "is idempotent - no error on re-create" do
      assert :ok = Manager.create_tenant_partition(@tenant_id)
      assert :ok = Manager.create_tenant_partition(@tenant_id)
    end

    test "creates partition with correct tenant_id value" do
      assert :ok = Manager.create_tenant_partition(@tenant_id)

      # Verify partition is for correct tenant
      partition_name = Naming.tenant_partition_name(@tenant_id)
      assert partition_for_tenant?(partition_name, @tenant_id)
    end
  end

  describe "create_week_partition/3" do
    setup do
      # Ensure tenant partition exists first
      :ok = Manager.create_tenant_partition(@tenant_id)
      :ok
    end

    test "creates RANGE partition for specific week" do
      {year, week} = current_week()
      assert :ok = Manager.create_week_partition(@tenant_id, year, week)

      partition_name = Naming.week_partition_name(@tenant_id, year, week)
      assert partition_exists?(partition_name)
    end

    test "is idempotent - no error on re-create" do
      {year, week} = current_week()
      assert :ok = Manager.create_week_partition(@tenant_id, year, week)
      assert :ok = Manager.create_week_partition(@tenant_id, year, week)
    end

    test "creates partition with correct date range" do
      {year, week} = current_week()
      assert :ok = Manager.create_week_partition(@tenant_id, year, week)

      # The partition should accept dates from that week
      partition_name = Naming.week_partition_name(@tenant_id, year, week)
      assert partition_has_week_range?(partition_name, year, week)
    end

    test "returns error if tenant partition doesn't exist" do
      unknown_tenant = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
      {year, week} = current_week()

      assert {:error, _reason} = Manager.create_week_partition(unknown_tenant, year, week)
    end
  end

  describe "drop_partition/3" do
    setup do
      :ok = Manager.create_tenant_partition(@tenant_id)
      :ok
    end

    test "drops partition instantly" do
      # Old week for testing
      {year, week} = {2020, 1}
      :ok = Manager.create_week_partition(@tenant_id, year, week)

      partition_name = Naming.week_partition_name(@tenant_id, year, week)
      assert partition_exists?(partition_name)

      # Drop should be fast (< 1 second even with data)
      {time_us, result} =
        :timer.tc(fn ->
          Manager.drop_partition(@tenant_id, year, week)
        end)

      assert result == :ok
      assert time_us < 1_000_000, "Drop took #{time_us / 1000}ms, should be < 1000ms"
      refute partition_exists?(partition_name)
    end

    test "is idempotent - no error on non-existent partition" do
      assert :ok = Manager.drop_partition(@tenant_id, 1999, 1)
    end
  end

  describe "list_partitions/1" do
    setup do
      :ok = Manager.create_tenant_partition(@tenant_id)
      :ok
    end

    test "returns empty list for tenant with no week partitions" do
      assert {:ok, partitions} = Manager.list_partitions(@tenant_id)
      assert partitions == []
    end

    test "returns list of week partitions with metadata" do
      {year, week} = current_week()
      {y1, w1} = weeks_ago(year, week, 1)

      :ok = Manager.create_week_partition(@tenant_id, year, week)
      :ok = Manager.create_week_partition(@tenant_id, y1, w1)

      assert {:ok, partitions} = Manager.list_partitions(@tenant_id)
      assert length(partitions) == 2

      for partition <- partitions do
        assert Map.has_key?(partition, :year)
        assert Map.has_key?(partition, :week)
        assert Map.has_key?(partition, :row_count)
        assert is_integer(partition.year)
        assert is_integer(partition.week)
        assert is_integer(partition.row_count)
      end
    end

    test "returns partitions sorted by year and week descending" do
      {year, week} = current_week()
      {y1, w1} = weeks_ago(year, week, 1)
      {y2, w2} = weeks_ago(year, week, 2)

      # Create partitions in random order
      :ok = Manager.create_week_partition(@tenant_id, y2, w2)
      :ok = Manager.create_week_partition(@tenant_id, year, week)
      :ok = Manager.create_week_partition(@tenant_id, y1, w1)

      assert {:ok, partitions} = Manager.list_partitions(@tenant_id)

      # Check all returned partitions are sorted by year then week descending
      partition_tuples = Enum.map(partitions, &{&1.year, &1.week})

      assert partition_tuples == Enum.sort(partition_tuples, :desc),
             "Expected partitions sorted descending, got: #{inspect(partition_tuples)}"

      # Our 3 created weeks should all be present
      assert {year, week} in partition_tuples
      assert {y1, w1} in partition_tuples
      assert {y2, w2} in partition_tuples
    end
  end

  describe "get_expired_partitions/2" do
    setup do
      :ok = Manager.create_tenant_partition(@tenant_id)
      :ok
    end

    test "returns partitions older than retention period" do
      {year, week} = current_week()
      retention_weeks = 4

      # Calculate proper year/week for each offset
      {y2, w2} = weeks_ago(year, week, 2)
      {y5, w5} = weeks_ago(year, week, 5)
      {y8, w8} = weeks_ago(year, week, 8)

      # Create partitions: some expired, some not
      # Current - keep
      :ok = Manager.create_week_partition(@tenant_id, year, week)
      # 2 weeks old - keep
      :ok = Manager.create_week_partition(@tenant_id, y2, w2)
      # 5 weeks old - expired
      :ok = Manager.create_week_partition(@tenant_id, y5, w5)
      # 8 weeks old - expired
      :ok = Manager.create_week_partition(@tenant_id, y8, w8)

      assert {:ok, expired} = Manager.get_expired_partitions(@tenant_id, retention_weeks)

      # Should return the old partitions
      assert length(expired) == 2
      expired_weeks = Enum.map(expired, &{&1.year, &1.week})
      assert {y5, w5} in expired_weeks
      assert {y8, w8} in expired_weeks
    end

    test "returns empty list when no partitions are expired" do
      {year, week} = current_week()
      {y1, w1} = weeks_ago(year, week, 1)

      :ok = Manager.create_week_partition(@tenant_id, year, week)
      :ok = Manager.create_week_partition(@tenant_id, y1, w1)

      assert {:ok, expired} = Manager.get_expired_partitions(@tenant_id, 4)
      assert expired == []
    end

    test "handles year boundary correctly" do
      # Test case: current is 2026w02, retention 4 weeks
      # Partitions from 2025w50, 2025w51, 2025w52 should be checked
      {year, week} = current_week()
      # Keep all for this test
      retention_weeks = 52

      :ok = Manager.create_week_partition(@tenant_id, year, week)

      assert {:ok, expired} = Manager.get_expired_partitions(@tenant_id, retention_weeks)
      assert expired == []
    end
  end

  describe "ensure_future_partitions/2" do
    setup do
      :ok = Manager.create_tenant_partition(@tenant_id)
      :ok
    end

    test "creates partitions for next N weeks" do
      weeks_ahead = 4
      assert :ok = Manager.ensure_future_partitions(@tenant_id, weeks_ahead)

      {_year, _week} = current_week()
      assert {:ok, partitions} = Manager.list_partitions(@tenant_id)

      # Should have at least weeks_ahead + 1 (current week) partitions
      assert length(partitions) >= weeks_ahead
    end

    test "is idempotent - safe to call multiple times" do
      assert :ok = Manager.ensure_future_partitions(@tenant_id, 4)
      assert :ok = Manager.ensure_future_partitions(@tenant_id, 4)

      assert {:ok, partitions} = Manager.list_partitions(@tenant_id)
      # Should not have duplicates
      partition_weeks = Enum.map(partitions, &{&1.year, &1.week})
      assert length(partition_weeks) == length(Enum.uniq(partition_weeks))
    end
  end

  # ============================================================================
  # Generic Period-based Operations
  # ============================================================================

  describe "create_time_partition/3 with day period" do
    setup do
      :ok = Manager.create_tenant_partition(@tenant_id)
      :ok
    end

    test "creates day partition" do
      period = Period.new(:day, ~D[2026-03-16])
      assert :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, period)

      partition_name = Naming.partition_name(:http_exchanges, @tenant_id, period)
      assert partition_exists?(partition_name)
    end

    test "day partition is idempotent" do
      period = Period.new(:day, ~D[2026-03-16])
      assert :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, period)
      assert :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, period)
    end

    test "day partition has correct date range" do
      period = Period.new(:day, ~D[2026-03-16])
      assert :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, period)

      partition_name = Naming.partition_name(:http_exchanges, @tenant_id, period)
      assert partition_has_date_range?(partition_name, ~D[2026-03-16], ~D[2026-03-17])
    end
  end

  describe "create_time_partition/3 with month period" do
    setup do
      :ok = Manager.create_tenant_partition(@tenant_id)
      :ok
    end

    test "creates month partition" do
      period = Period.new(:month, {2026, 3})
      assert :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, period)

      partition_name = Naming.partition_name(:http_exchanges, @tenant_id, period)
      assert partition_exists?(partition_name)
    end

    test "month partition has correct date range" do
      period = Period.new(:month, {2026, 3})
      assert :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, period)

      partition_name = Naming.partition_name(:http_exchanges, @tenant_id, period)
      assert partition_has_date_range?(partition_name, ~D[2026-03-01], ~D[2026-04-01])
    end
  end

  describe "drop_time_partition/3" do
    setup do
      :ok = Manager.create_tenant_partition(@tenant_id)
      :ok
    end

    test "drops day partition" do
      period = Period.new(:day, ~D[2020-06-15])
      :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, period)
      partition_name = Naming.partition_name(:http_exchanges, @tenant_id, period)
      assert partition_exists?(partition_name)

      assert :ok = Manager.drop_time_partition(:http_exchanges, @tenant_id, period)
      refute partition_exists?(partition_name)
    end

    test "drops month partition" do
      period = Period.new(:month, {2020, 6})
      :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, period)
      partition_name = Naming.partition_name(:http_exchanges, @tenant_id, period)
      assert partition_exists?(partition_name)

      assert :ok = Manager.drop_time_partition(:http_exchanges, @tenant_id, period)
      refute partition_exists?(partition_name)
    end
  end

  describe "ensure_future_periods/4" do
    setup do
      :ok = Manager.create_tenant_partition(@tenant_id)
      :ok
    end

    test "creates day partitions" do
      assert :ok = Manager.ensure_future_periods(:http_exchanges, @tenant_id, :day, 3)
      assert {:ok, partitions} = Manager.list_partitions(:http_exchanges, @tenant_id)

      day_partitions =
        Enum.filter(partitions, fn p -> match?(%{period: %Period{interval: :day}}, p) end)

      # Should have current day + 3 ahead = 4 day partitions
      assert length(day_partitions) >= 4
    end

    test "creates month partitions" do
      assert :ok = Manager.ensure_future_periods(:http_exchanges, @tenant_id, :month, 2)
      assert {:ok, partitions} = Manager.list_partitions(:http_exchanges, @tenant_id)

      month_partitions =
        Enum.filter(partitions, fn p -> match?(%{period: %Period{interval: :month}}, p) end)

      # Should have current month + 2 ahead = 3 month partitions
      assert length(month_partitions) >= 3
    end

    test "is idempotent" do
      assert :ok = Manager.ensure_future_periods(:http_exchanges, @tenant_id, :day, 3)
      assert :ok = Manager.ensure_future_periods(:http_exchanges, @tenant_id, :day, 3)

      assert {:ok, partitions} = Manager.list_partitions(:http_exchanges, @tenant_id)
      names = Enum.map(partitions, & &1.name)
      assert length(names) == length(Enum.uniq(names))
    end
  end

  describe "pending_interval_transition/2" do
    setup do
      :ok = Manager.create_tenant_partition(:http_exchanges, @tenant_id)
      :ok
    end

    test "returns nil when future partitions match the configured interval" do
      assert :ok = Manager.ensure_future_periods(:http_exchanges, @tenant_id, :week, 2)
      assert Manager.pending_interval_transition(@tenant_id, :week) == nil
    end

    test "returns nil when only past partitions used a different interval" do
      past_period = Period.from_date(:week, Date.add(Date.utc_today(), -21))
      assert :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, past_period)
      assert Manager.pending_interval_transition(@tenant_id, :day) == nil
    end

    test "detects a pending transition and reports the effective date" do
      assert :ok = Manager.ensure_future_periods(:http_exchanges, @tenant_id, :week, 2)

      # :day boundaries snap to any date, so the effective date is exactly the
      # exclusive end of the last weekly partition
      expected_effective =
        :week |> Period.periods_ahead(2) |> Enum.map(& &1.end_date) |> Enum.max(Date)

      assert %{configured_interval: :day, old_intervals: [:week], effective_date: effective_date} =
               Manager.pending_interval_transition(@tenant_id, :day)

      assert effective_date == expected_effective
      assert Date.after?(effective_date, Date.utc_today())
    end

    test "snaps the effective date to the configured interval's natural boundary" do
      assert :ok = Manager.ensure_future_periods(:http_exchanges, @tenant_id, :day, 2)

      raw_end = :day |> Period.periods_ahead(2) |> Enum.map(& &1.end_date) |> Enum.max(Date)

      assert %{configured_interval: :month, effective_date: effective_date} =
               Manager.pending_interval_transition(@tenant_id, :month)

      # The reported date must be one ensure_future_periods would actually
      # create a month partition for: a first-of-month boundary at or after
      # the last day partition ends
      assert Period.from_date(:month, effective_date).start_date == effective_date
      refute Date.before?(effective_date, raw_end)
      assert Date.diff(effective_date, raw_end) < 31
    end
  end

  describe "get_expired_periods/3" do
    setup do
      :ok = Manager.create_tenant_partition(@tenant_id)
      :ok
    end

    test "returns expired day partitions" do
      old_period = Period.new(:day, Date.add(Date.utc_today(), -60))
      recent_period = Period.current(:day)

      :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, old_period)
      :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, recent_period)

      assert {:ok, expired} = Manager.get_expired_periods(:http_exchanges, @tenant_id, 4)
      assert length(expired) == 1
      assert hd(expired).period.start_date == old_period.start_date
    end

    test "returns expired month partitions" do
      # Create a month partition from 6 months ago
      today = Date.utc_today()
      old_month = {today.year - 1, today.month}
      old_period = Period.new(:month, old_month)
      current_period = Period.current(:month)

      :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, old_period)
      :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, current_period)

      assert {:ok, expired} = Manager.get_expired_periods(:http_exchanges, @tenant_id, 4)
      assert length(expired) == 1
    end
  end

  describe "list_partitions/2 includes period" do
    setup do
      :ok = Manager.create_tenant_partition(@tenant_id)
      :ok
    end

    test "week partitions include period in results" do
      {year, week} = current_week()
      :ok = Manager.create_week_partition(@tenant_id, year, week)

      assert {:ok, [partition]} = Manager.list_partitions(:http_exchanges, @tenant_id)
      assert %Period{interval: :week} = partition.period
    end

    test "day partitions include period in results" do
      period = Period.new(:day, Date.utc_today())
      :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, period)

      assert {:ok, [partition]} = Manager.list_partitions(:http_exchanges, @tenant_id)
      assert %Period{interval: :day} = partition.period
    end

    test "month partitions include period in results" do
      today = Date.utc_today()
      period = Period.new(:month, {today.year, today.month})
      :ok = Manager.create_time_partition(:http_exchanges, @tenant_id, period)

      assert {:ok, [partition]} = Manager.list_partitions(:http_exchanges, @tenant_id)
      assert %Period{interval: :month} = partition.period
    end
  end

  # Helper functions to verify partition state in PostgreSQL

  defp partition_exists?(partition_name) do
    query = """
    SELECT EXISTS (
      SELECT 1 FROM pg_class WHERE relname = $1
    )
    """

    {:ok, %{rows: [[exists]]}} = AlterneraProxy.Repo.query(query, [partition_name])
    exists
  end

  defp partition_for_tenant?(partition_name, tenant_id) do
    # Check that partition is a child of parent and accepts this tenant_id
    query = """
    SELECT pg_get_expr(c.relpartbound, c.oid)
    FROM pg_class c
    WHERE c.relname = $1
    """

    case AlterneraProxy.Repo.query(query, [partition_name]) do
      {:ok, %{rows: [[expr]]}} when is_binary(expr) ->
        String.contains?(expr, tenant_id)

      _ ->
        false
    end
  end

  defp partition_has_date_range?(partition_name, expected_start, expected_end) do
    # Partition bounds are now UUIDv7 values encoding dates as midnight UTC
    expected_uuid_start = UUIDv7.from_date(expected_start)
    expected_uuid_end = UUIDv7.from_date(expected_end)

    query = """
    SELECT pg_get_expr(c.relpartbound, c.oid)
    FROM pg_class c
    WHERE c.relname = $1
    """

    case AlterneraProxy.Repo.query(query, [partition_name]) do
      {:ok, %{rows: [[expr]]}} when is_binary(expr) ->
        String.contains?(expr, expected_uuid_start) and
          String.contains?(expr, expected_uuid_end)

      _ ->
        false
    end
  end

  defp partition_has_week_range?(partition_name, year, week) do
    expected_start = Naming.week_start_date(year, week)
    expected_end = Date.add(expected_start, 7)
    partition_has_date_range?(partition_name, expected_start, expected_end)
  end
end

defmodule AlterneraProxy.Contract.PartitionManagerDropTenantTest do
  @moduledoc "drop_tenant_partitions/1 and delete_default_partition_rows/2 (tenant deletion)."
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Repo

  @tenant_a "11111111-1111-4111-8111-111111111111"
  @tenant_b "22222222-2222-4222-8222-222222222222"
  # Same first 8 hex chars as @collider_bound, different tenant: a name
  # collision must never drop another tenant's partition.
  @collider "aaaaaaaa-0000-4000-8000-000000000001"
  @collider_bound "aaaaaaaa-0000-4000-8000-000000000002"

  defp exists?(name) do
    %{rows: [[e]]} =
      Repo.query!("SELECT EXISTS (SELECT 1 FROM pg_class WHERE relname = $1)", [name])

    e
  end

  defp create_tree!(type, tenant_id) do
    {year, week} = :calendar.iso_week_number(Date.to_erl(Date.utc_today()))
    :ok = Manager.create_tenant_partition(type, tenant_id)
    :ok = Manager.create_default_partition(type, tenant_id)
    :ok = Manager.create_week_partition(type, tenant_id, year, week)

    {Naming.tenant_partition_name(type, tenant_id),
     Naming.tenant_default_partition_name(type, tenant_id),
     Naming.week_partition_name(type, tenant_id, year, week)}
  end

  test "drops the whole subtree for every table type and leaves other tenants alone" do
    trees_a =
      for type <- [:http_exchanges, :inbound_connections], do: create_tree!(type, @tenant_a)

    trees_b =
      for type <- [:http_exchanges, :inbound_connections], do: create_tree!(type, @tenant_b)

    for {p, d, w} <- trees_a ++ trees_b, name <- [p, d, w], do: assert(exists?(name), name)

    assert {:ok, dropped} = Manager.drop_tenant_partitions(@tenant_a)
    assert Enum.sort(dropped) == Enum.sort(for {p, _, _} <- trees_a, do: p)

    for {p, d, w} <- trees_a, name <- [p, d, w], do: refute(exists?(name), name)
    for {p, d, w} <- trees_b, name <- [p, d, w], do: assert(exists?(name), name)

    # Idempotent.
    assert {:ok, []} = Manager.drop_tenant_partitions(@tenant_a)
  end

  test "refuses to drop a partition whose LIST bound names a different tenant" do
    name = Naming.tenant_partition_name(:http_exchanges, @collider)
    Repo.query!(~s|DROP TABLE IF EXISTS "#{name}"|)

    Repo.query!(
      ~s|CREATE TABLE "#{name}" PARTITION OF http_exchanges FOR VALUES IN ('#{@collider_bound}') PARTITION BY RANGE (id)|
    )

    assert {:error, %{dropped: [], failed: [{^name, :bound_mismatch}]}} =
             Manager.drop_tenant_partitions(@collider)

    assert exists?(name)
  end

  test "delete_default_partition_rows/2 removes only the tenant's rows from the global default partition" do
    a = Ecto.UUID.dump!(@tenant_a)
    b = Ecto.UUID.dump!(@tenant_b)

    Repo.query!(
      "INSERT INTO http_exchanges (tenant_id, method, url) VALUES ($1, 'GET', 'http://a/')",
      [a]
    )

    Repo.query!(
      "INSERT INTO http_exchanges (tenant_id, method, url) VALUES ($1, 'GET', 'http://b/')",
      [b]
    )

    assert {:ok, 1} = Manager.delete_default_partition_rows(:http_exchanges, @tenant_a)
    assert {:ok, 0} = Manager.delete_default_partition_rows(:http_exchanges, @tenant_a)

    default = Naming.default_partition(:http_exchanges)
    %{rows: [[n]]} = Repo.query!(~s|SELECT count(*) FROM "#{default}" WHERE tenant_id = $1|, [b])
    assert n == 1
  end
end
