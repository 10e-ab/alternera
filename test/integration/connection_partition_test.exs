defmodule ReactiveProxy.Integration.ConnectionPartitionTest do
  @moduledoc """
  Integration tests for connection table partitioning.

  Tests that:
  - Inbound/outbound connections route to correct tenant partitions
  - Connections land in correct week sub-partitions
  - Partition manager operations work for connection table types
  - Cleanup worker correctly identifies connection retention
  """

  use ReactiveProxy.DataCase, async: false

  @moduletag :integration

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Partition.{Manager, Naming}
  alias ReactiveProxy.Repo

  @tenant_id "88db662f-f514-439a-b1cc-11c0c67085bb"
  @year 2099
  @week 48

  # --- Partition Manager Operations ---

  describe "create_tenant_partition/2 for connections" do
    test "creates tenant partition for inbound_connections" do
      if parent_table_exists?(:inbound_connections) do
        assert :ok = Manager.create_tenant_partition(:inbound_connections, @tenant_id)

        partition_name = Naming.tenant_partition_name(:inbound_connections, @tenant_id)
        assert Manager.partition_exists?(partition_name)

        cleanup_partition(:inbound_connections, @tenant_id)
      end
    end

    test "creates tenant partition for outbound_connections" do
      if parent_table_exists?(:outbound_connections) do
        assert :ok = Manager.create_tenant_partition(:outbound_connections, @tenant_id)

        partition_name = Naming.tenant_partition_name(:outbound_connections, @tenant_id)
        assert Manager.partition_exists?(partition_name)

        cleanup_partition(:outbound_connections, @tenant_id)
      end
    end

    test "is idempotent for connection partitions" do
      if parent_table_exists?(:inbound_connections) do
        assert :ok = Manager.create_tenant_partition(:inbound_connections, @tenant_id)
        assert :ok = Manager.create_tenant_partition(:inbound_connections, @tenant_id)

        cleanup_partition(:inbound_connections, @tenant_id)
      end
    end
  end

  describe "create_week_partition/4 for connections" do
    test "creates week partition for inbound_connections" do
      if parent_table_exists?(:inbound_connections) do
        :ok = Manager.create_tenant_partition(:inbound_connections, @tenant_id)
        assert :ok = Manager.create_week_partition(:inbound_connections, @tenant_id, @year, @week)

        partition_name =
          Naming.week_partition_name(:inbound_connections, @tenant_id, @year, @week)

        assert Manager.partition_exists?(partition_name)

        cleanup_partition(:inbound_connections, @tenant_id)
      end
    end

    test "creates week partition for outbound_connections" do
      if parent_table_exists?(:outbound_connections) do
        :ok = Manager.create_tenant_partition(:outbound_connections, @tenant_id)

        assert :ok =
                 Manager.create_week_partition(:outbound_connections, @tenant_id, @year, @week)

        partition_name =
          Naming.week_partition_name(:outbound_connections, @tenant_id, @year, @week)

        assert Manager.partition_exists?(partition_name)

        cleanup_partition(:outbound_connections, @tenant_id)
      end
    end
  end

  describe "drop_partition/4 for connections" do
    test "drops week partition for inbound_connections" do
      if parent_table_exists?(:inbound_connections) do
        :ok = Manager.create_tenant_partition(:inbound_connections, @tenant_id)
        :ok = Manager.create_week_partition(:inbound_connections, @tenant_id, @year, @week)

        partition_name =
          Naming.week_partition_name(:inbound_connections, @tenant_id, @year, @week)

        assert Manager.partition_exists?(partition_name)

        assert :ok = Manager.drop_partition(:inbound_connections, @tenant_id, @year, @week)
        refute Manager.partition_exists?(partition_name)

        cleanup_partition(:inbound_connections, @tenant_id)
      end
    end

    test "is idempotent - no error when partition doesn't exist" do
      assert :ok = Manager.drop_partition(:inbound_connections, @tenant_id, @year, 99)
    end
  end

  describe "list_partitions/2 for connections" do
    test "lists week partitions for inbound_connections" do
      if parent_table_exists?(:inbound_connections) do
        :ok = Manager.create_tenant_partition(:inbound_connections, @tenant_id)
        :ok = Manager.create_week_partition(:inbound_connections, @tenant_id, @year, @week)
        :ok = Manager.create_week_partition(:inbound_connections, @tenant_id, @year, @week - 1)

        {:ok, partitions} = Manager.list_partitions(:inbound_connections, @tenant_id)

        assert length(partitions) >= 2

        Enum.each(partitions, fn p ->
          assert is_integer(p.year)
          assert is_integer(p.week)
          assert is_integer(p.row_count)
        end)

        cleanup_partition(:inbound_connections, @tenant_id)
      end
    end
  end

  describe "get_expired_partitions/3 for connections" do
    test "returns expired partitions for inbound_connections" do
      if parent_table_exists?(:inbound_connections) do
        :ok = Manager.create_tenant_partition(:inbound_connections, @tenant_id)
        :ok = Manager.create_week_partition(:inbound_connections, @tenant_id, 2020, 1)

        {:ok, expired} = Manager.get_expired_partitions(:inbound_connections, @tenant_id, 4)

        assert Enum.any?(expired, fn p -> p.year == 2020 and p.week == 1 end)

        cleanup_partition(:inbound_connections, @tenant_id)
      end
    end
  end

  describe "ensure_future_partitions/3 for connections" do
    test "creates partitions for upcoming weeks" do
      if parent_table_exists?(:inbound_connections) do
        :ok = Manager.create_tenant_partition(:inbound_connections, @tenant_id)

        assert :ok = Manager.ensure_future_partitions(:inbound_connections, @tenant_id, 2)

        {:ok, partitions} = Manager.list_partitions(:inbound_connections, @tenant_id)
        {current_year, current_week} = Naming.current_week()

        assert Enum.any?(partitions, fn p ->
                 p.year == current_year and p.week == current_week
               end)

        cleanup_partition(:inbound_connections, @tenant_id)
      end
    end
  end

  # --- Data Routing ---

  describe "connection insert routing" do
    setup do
      tenant =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Connection Partition Test #{System.unique_integer([:positive])}"
        })
        |> Ash.create!(authorize?: false)

      for table_type <- [:inbound_connections, :outbound_connections] do
        :ok = Manager.create_tenant_partition(table_type, tenant.id)
        {year, week} = current_week()
        :ok = Manager.create_week_partition(table_type, tenant.id, year, week)
      end

      {year, week} = current_week()
      %{tenant: tenant, year: year, week: week}
    end

    test "inbound connection lands in correct tenant partition", %{tenant: tenant} do
      id = insert_inbound_connection(tenant.id)

      partition = get_row_partition("inbound_connections", id)
      assert String.contains?(partition, Naming.short_tenant_id(tenant.id))
    end

    test "outbound connection lands in correct tenant partition", %{tenant: tenant} do
      id = insert_outbound_connection(tenant.id)

      partition = get_row_partition("outbound_connections", id)
      assert String.contains?(partition, Naming.short_tenant_id(tenant.id))
    end

    test "inbound connection lands in correct week partition", %{
      tenant: tenant,
      year: year,
      week: week
    } do
      id = insert_inbound_connection(tenant.id)

      partition = get_row_partition("inbound_connections", id)
      expected_suffix = "#{year}w#{String.pad_leading("#{week}", 2, "0")}"

      assert String.contains?(partition, expected_suffix),
             "Expected partition containing #{expected_suffix}, got #{partition}"
    end

    test "connections from different tenants go to different partitions", %{tenant: tenant1} do
      tenant2 =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Connection Partition Test 2 #{System.unique_integer([:positive])}"
        })
        |> Ash.create!(authorize?: false)

      for table_type <- [:inbound_connections, :outbound_connections] do
        :ok = Manager.create_tenant_partition(table_type, tenant2.id)
        {year, week} = current_week()
        :ok = Manager.create_week_partition(table_type, tenant2.id, year, week)
      end

      id1 = insert_inbound_connection(tenant1.id)
      id2 = insert_inbound_connection(tenant2.id)

      partition1 = get_row_partition("inbound_connections", id1)
      partition2 = get_row_partition("inbound_connections", id2)

      refute partition1 == partition2
      assert String.contains?(partition1, Naming.short_tenant_id(tenant1.id))
      assert String.contains?(partition2, Naming.short_tenant_id(tenant2.id))
    end
  end

  # --- count_default_partition_rows ---

  describe "count_default_partition_rows/1" do
    setup do
      tenant =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Default Partition Test #{System.unique_integer([:positive])}"
        })
        |> Ash.create!(authorize?: false)

      for table_type <- [:inbound_connections, :outbound_connections] do
        :ok = Manager.create_tenant_partition(table_type, tenant.id)
        :ok = Manager.create_default_partition(table_type, tenant.id)
      end

      %{tenant: tenant}
    end

    test "includes connection types in results", %{tenant: tenant} do
      result = Manager.count_default_partition_rows(tenant.id)

      assert Map.has_key?(result, :inbound_connections)
      assert Map.has_key?(result, :outbound_connections)
      assert result.inbound_connections == 0
      assert result.outbound_connections == 0
    end
  end

  # --- Helpers ---

  defp current_week do
    {year, week} = :calendar.iso_week_number(Date.to_erl(Date.utc_today()))
    {year, week}
  end

  # Traffic tables are range-sub-partitioned on the UUIDv7 timestamp prefix,
  # so a v4 id has random "timestamp" bits and lands outside every week
  # partition (check_violation). Generate the same v7 ids the app writes.
  defp traffic_row_id, do: Uniq.UUID.uuid7()

  defp insert_inbound_connection(tenant_id) do
    id = traffic_row_id()
    now = DateTime.utc_now()

    Repo.insert_all("inbound_connections", [
      %{
        id: Ecto.UUID.dump!(id),
        connection_id: "conn_#{System.unique_integer([:positive])}",
        connection_type: "https",
        client_ip: "127.0.0.1",
        client_port: Enum.random(10_000..60_000),
        target_host: "example.com",
        target_port: 443,
        connected_at: now,
        tenant_id: Ecto.UUID.dump!(tenant_id),
        inserted_at: now,
        updated_at: now
      }
    ])

    id
  end

  defp insert_outbound_connection(tenant_id) do
    id = traffic_row_id()
    now = DateTime.utc_now()

    Repo.insert_all("outbound_connections", [
      %{
        id: Ecto.UUID.dump!(id),
        pool_type: "streaming_h2_holder",
        host: "example.com",
        port: 443,
        connection_type: "https",
        connected_at: now,
        tenant_id: Ecto.UUID.dump!(tenant_id),
        inserted_at: now,
        updated_at: now
      }
    ])

    id
  end

  defp get_row_partition(table_name, id) do
    query = """
    SELECT tableoid::regclass::text
    FROM #{table_name}
    WHERE id = $1
    """

    case Repo.query(query, [Ecto.UUID.dump!(id)]) do
      {:ok, %{rows: [[partition]]}} -> partition
      _ -> nil
    end
  end

  defp parent_table_exists?(table_type) do
    parent_table = Naming.parent_table(table_type)

    sql = """
    SELECT EXISTS (
      SELECT 1 FROM pg_partitioned_table pt
      JOIN pg_class c ON pt.partrelid = c.oid
      WHERE c.relname = $1
    )
    """

    case ReactiveProxy.Repo.query(sql, [parent_table]) do
      {:ok, %{rows: [[true]]}} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp cleanup_partition(table_type, tenant_id) do
    case Manager.list_partitions(table_type, tenant_id) do
      {:ok, partitions} ->
        Enum.each(partitions, fn %{year: y, week: w} ->
          Manager.drop_partition(table_type, tenant_id, y, w)
        end)

      _ ->
        :ok
    end

    # Drop default partition
    default_name = Naming.tenant_default_partition_name(table_type, tenant_id)
    ReactiveProxy.Repo.query("DROP TABLE IF EXISTS #{default_name}")

    # Drop tenant partition
    tenant_partition = Naming.tenant_partition_name(table_type, tenant_id)
    ReactiveProxy.Repo.query("DROP TABLE IF EXISTS #{tenant_partition}")
  rescue
    _ -> :ok
  end
end
