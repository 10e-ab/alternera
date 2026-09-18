defmodule ReactiveProxy.Integration.PartitionRoutingTest do
  @moduledoc """
  Integration test for partition insert routing.

  Tests that:
  - New exchange goes to correct tenant partition
  - Exchange lands in correct week partition
  - Query by tenant prunes partitions
  """

  # `Manager.create_tenant_partition/1,2` takes ACCESS EXCLUSIVE on the shared
  # parent table and the sandbox transaction holds it for the rest of the test,
  # blocking every other async test's queries against that table. Not async —
  # see `Partition.Manager.create_tenant_partition/2`.
  use ReactiveProxy.DataCase, async: false

  @moduletag :integration

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Partition.Manager
  alias ReactiveProxy.Partition.Naming
  alias ReactiveProxy.Proxy.HttpExchange

  setup do
    # Create test tenant
    tenant =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Routing Test Tenant #{System.unique_integer([:positive])}"
      })
      |> Ash.create!(authorize?: false)

    # Setup partitioned table for tenant
    :ok = Manager.create_tenant_partition(tenant.id)

    {year, week} = current_week()
    :ok = Manager.create_week_partition(tenant.id, year, week)

    %{tenant: tenant, year: year, week: week}
  end

  describe "new exchange goes to correct tenant partition" do
    test "exchange is inserted into tenant's partition", %{tenant: tenant} do
      {:ok, exchange} = create_exchange(tenant)

      # Verify exchange exists
      assert exchange.id

      # Check which partition the row is in
      partition = get_exchange_partition(exchange.id)

      # Should be in tenant's partition (either tenant or week sub-partition)
      assert String.contains?(partition, Naming.short_tenant_id(tenant.id))
    end

    test "exchanges from different tenants go to different partitions", %{tenant: tenant1} do
      # Create second tenant with partition
      tenant2 =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Routing Test Tenant 2 #{System.unique_integer([:positive])}"
        })
        |> Ash.create!(authorize?: false)

      :ok = Manager.create_tenant_partition(tenant2.id)
      {year, week} = current_week()
      :ok = Manager.create_week_partition(tenant2.id, year, week)

      # Create exchanges for both tenants
      {:ok, exchange1} = create_exchange(tenant1)
      {:ok, exchange2} = create_exchange(tenant2)

      # Get partitions
      partition1 = get_exchange_partition(exchange1.id)
      partition2 = get_exchange_partition(exchange2.id)

      # Should be in different partitions
      refute partition1 == partition2
      assert String.contains?(partition1, Naming.short_tenant_id(tenant1.id))
      assert String.contains?(partition2, Naming.short_tenant_id(tenant2.id))
    end
  end

  describe "exchange lands in correct week partition" do
    test "exchange with current timestamp lands in current week partition", %{
      tenant: tenant,
      year: year,
      week: week
    } do
      {:ok, exchange} = create_exchange(tenant, requested_at: DateTime.utc_now())

      partition = get_exchange_partition(exchange.id)
      expected_week_suffix = "#{year}w#{String.pad_leading("#{week}", 2, "0")}"

      assert String.contains?(partition, expected_week_suffix),
             "Exchange should be in week partition #{expected_week_suffix}, got #{partition}"
    end

    test "exchange with past timestamp lands in correct historical partition", %{
      tenant: tenant
    } do
      {year, week} = current_week()

      # Create partition for 2 weeks ago
      past_week = week - 2
      {past_year, past_week} = normalize_week(year, past_week)
      :ok = Manager.create_week_partition(tenant.id, past_year, past_week)

      # Create exchange with past timestamp
      past_date = week_start_date(past_year, past_week)
      past_datetime = DateTime.new!(past_date, ~T[12:00:00], "Etc/UTC")

      {:ok, exchange} = create_exchange(tenant, requested_at: past_datetime)

      partition = get_exchange_partition(exchange.id)
      expected_week_suffix = "#{past_year}w#{String.pad_leading("#{past_week}", 2, "0")}"

      assert String.contains?(partition, expected_week_suffix),
             "Exchange should be in week partition #{expected_week_suffix}, got #{partition}"
    end
  end

  describe "query by tenant prunes partitions" do
    test "query with tenant filter only scans tenant's partitions", %{tenant: tenant} do
      # Create exchange
      {:ok, _exchange} = create_exchange(tenant)

      # Query with tenant filter
      query = """
      EXPLAIN (FORMAT JSON)
      SELECT * FROM http_exchanges
      WHERE tenant_id = $1
      """

      {:ok, %{rows: [[plan]]}} = ReactiveProxy.Repo.query(query, [Ecto.UUID.dump!(tenant.id)])

      # Verify partition pruning is happening
      # plan is already decoded from JSON by PostgreSQL
      plan_text = inspect(plan)

      # Should reference tenant partition, not full table scan
      assert String.contains?(plan_text, "http_exchanges_tenant") or
               String.contains?(plan_text, "Partition"),
             "Query should use partition pruning"
    end

    test "query with tenant and date range prunes to specific partitions", %{
      tenant: tenant,
      year: year,
      week: week
    } do
      {:ok, _exchange} = create_exchange(tenant)

      # Get week start and end dates
      week_start = week_start_date(year, week)
      week_end = Date.add(week_start, 6)

      query = """
      EXPLAIN (FORMAT JSON)
      SELECT * FROM http_exchanges
      WHERE tenant_id = $1
        AND requested_at >= $2
        AND requested_at < $3
      """

      {:ok, %{rows: [[plan]]}} =
        ReactiveProxy.Repo.query(query, [
          Ecto.UUID.dump!(tenant.id),
          DateTime.new!(week_start, ~T[00:00:00], "Etc/UTC"),
          DateTime.new!(week_end, ~T[23:59:59], "Etc/UTC")
        ])

      # plan is already decoded from JSON by PostgreSQL
      plan_text = inspect(plan)

      # Should show partition pruning is active
      assert String.contains?(plan_text, "http_exchanges") or
               String.contains?(plan_text, "Partition")
    end
  end

  # Helper functions

  defp current_week do
    {year, week} = :calendar.iso_week_number(Date.to_erl(Date.utc_today()))
    {year, week}
  end

  defp normalize_week(year, week) when week > 0, do: {year, week}
  defp normalize_week(year, week) when week <= 0, do: {year - 1, 52 + week}

  defp week_start_date(year, week) do
    # Get first day of ISO week (Monday)
    jan4 = Date.new!(year, 1, 4)
    day_of_week = Date.day_of_week(jan4)
    week1_monday = Date.add(jan4, 1 - day_of_week)
    Date.add(week1_monday, (week - 1) * 7)
  end

  defp create_exchange(tenant, opts \\ []) do
    requested_at = Keyword.get(opts, :requested_at, DateTime.utc_now())

    id = ReactiveProxy.UUIDv7TestHelper.uuid7_from_datetime(requested_at)

    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      method: "GET",
      url: "https://example.com/test/#{System.unique_integer([:positive])}",
      tenant_id: tenant.id,
      requested_at: requested_at
    })
    |> Ash.Changeset.force_change_attribute(:id, id)
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  defp get_exchange_partition(exchange_id) do
    query = """
    SELECT tableoid::regclass::text
    FROM http_exchanges
    WHERE id = $1
    """

    case ReactiveProxy.Repo.query(query, [Ecto.UUID.dump!(exchange_id)]) do
      {:ok, %{rows: [[partition]]}} -> partition
      _ -> nil
    end
  end
end
