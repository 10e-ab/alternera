defmodule AlterneraProxy.Integration.PartitionRoutingTest do
  @moduledoc """
  Integration test for partition insert routing.

  Tests that:
  - New exchange goes to correct tenant partition
  - Exchange lands in correct week partition
  - A tenant filter and an id range each prune the partitions they cannot match
  """

  # `Manager.create_tenant_partition/1,2` takes ACCESS EXCLUSIVE on the shared
  # parent table and the sandbox transaction holds it for the rest of the test,
  # blocking every other async test's queries against that table. Not async —
  # see `Partition.Manager.create_tenant_partition/2`.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.HttpExchange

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

  describe "queries are pruned to the partitions they can match" do
    # Plan text names every leaf partition the query would scan, so a pruned
    # plan is one that does NOT name the partition it should have skipped.

    test "a tenant filter skips other tenants' partitions", %{
      tenant: tenant,
      year: year,
      week: week
    } do
      {:ok, _exchange} = create_exchange(tenant)

      other =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Routing Test Other #{System.unique_integer([:positive])}"
        })
        |> Ash.create!(authorize?: false)

      :ok = Manager.create_tenant_partition(other.id)
      :ok = Manager.create_week_partition(other.id, year, week)

      plan =
        explain("SELECT * FROM http_exchanges WHERE tenant_id = $1", [
          Ecto.UUID.dump!(tenant.id)
        ])

      assert plan =~ Naming.tenant_partition_name(tenant.id)
      refute plan =~ Naming.tenant_partition_name(other.id)
    end

    test "an id range skips the tenant's other weeks", %{tenant: tenant, year: year, week: week} do
      {:ok, _exchange} = create_exchange(tenant)
      :ok = Manager.create_week_partition(tenant.id, 2020, 1)

      # The partition key is the UUIDv7 id, so a time window is an id range.
      week_start = DateTime.new!(week_start_date(year, week), ~T[00:00:00], "Etc/UTC")
      week_end = DateTime.add(week_start, 7, :day)

      plan =
        explain(
          "SELECT * FROM http_exchanges WHERE tenant_id = $1 AND id >= $2 AND id < $3",
          [
            Ecto.UUID.dump!(tenant.id),
            Ecto.UUID.dump!(UUIDv7.from_datetime(week_start)),
            Ecto.UUID.dump!(UUIDv7.from_datetime(week_end))
          ]
        )

      assert plan =~ Naming.week_partition_name(tenant.id, year, week)
      refute plan =~ Naming.week_partition_name(tenant.id, 2020, 1)
    end
  end

  defp explain(sql, params) do
    {:ok, %{rows: [[plan]]}} = AlterneraProxy.Repo.query("EXPLAIN (FORMAT JSON) " <> sql, params)
    inspect(plan)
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

    id = AlterneraProxy.UUIDv7TestHelper.uuid7_from_datetime(requested_at)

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

    case AlterneraProxy.Repo.query(query, [Ecto.UUID.dump!(exchange_id)]) do
      {:ok, %{rows: [[partition]]}} -> partition
      _ -> nil
    end
  end
end
