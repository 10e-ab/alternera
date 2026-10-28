defmodule AlterneraProxy.Integration.ConnectionPartitionTest do
  @moduledoc """
  Integration tests for connection table partitioning.

  Tests that:
  - Inbound/outbound connections route to correct tenant partitions
  - Connections land in correct week sub-partitions
  - Default-partition row counts include the connection tables

  The Manager lifecycle for these tables is covered with every other table
  type in `PartitionManagerTableTypesTest`.
  """

  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Partition.{Manager, Naming}
  alias AlterneraProxy.Repo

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
end
