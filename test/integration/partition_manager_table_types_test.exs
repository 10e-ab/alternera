defmodule AlterneraProxy.Integration.PartitionManagerTableTypesTest do
  @moduledoc """
  `Partition.Manager`'s week-partition lifecycle, once per partitioned table
  type: create the tenant partition and a week under it (both idempotent),
  list it, create future weeks, report an old week as expired, drop it
  (idempotent too).

  The Manager is table-agnostic — it reads the parent table and prefix from
  `Partition.Naming` — so this is one test per type rather than a suite per
  table. What differs per table is how rows are inserted and routed, which
  the per-resource `*_partition_test.exs` files cover; the deeper Manager
  behaviour (date ranges, expiry, day/month periods) is in
  `test/contract/partition_manager_test.exs`.

  Not async: `create_tenant_partition/2` takes ACCESS EXCLUSIVE on the shared
  parent table and the sandbox transaction holds it for the rest of the test.
  """
  # async: false — create_tenant_partition/2 takes ACCESS EXCLUSIVE on the
  # shared parent table for the rest of the sandbox transaction.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Partition.{Manager, Naming}

  for type <- Naming.table_types() do
    test "#{type}: create, list, extend and drop a tenant's week partitions" do
      type = unquote(type)
      tenant_id = create_tenant().id
      {year, week} = Naming.current_week()

      assert :ok = Manager.create_tenant_partition(type, tenant_id)
      assert :ok = Manager.create_tenant_partition(type, tenant_id)
      assert relation_exists?(Naming.tenant_partition_name(type, tenant_id))

      week_partition = Naming.week_partition_name(type, tenant_id, year, week)
      assert :ok = Manager.create_week_partition(type, tenant_id, year, week)
      assert :ok = Manager.create_week_partition(type, tenant_id, year, week)
      assert relation_exists?(week_partition)

      assert {:ok, partitions} = Manager.list_partitions(type, tenant_id)
      assert Enum.any?(partitions, &(&1.year == year and &1.week == week))

      assert :ok = Manager.ensure_future_partitions(type, tenant_id, 4)
      assert {:ok, partitions} = Manager.list_partitions(type, tenant_id)
      assert length(partitions) >= 4

      assert :ok = Manager.create_week_partition(type, tenant_id, 2020, 1)
      assert {:ok, expired} = Manager.get_expired_partitions(type, tenant_id, 4)
      assert Enum.any?(expired, &(&1.year == 2020 and &1.week == 1))
      refute Enum.any?(expired, &(&1.year == year and &1.week == week))

      assert :ok = Manager.drop_partition(type, tenant_id, year, week)
      refute relation_exists?(week_partition)
      assert :ok = Manager.drop_partition(type, tenant_id, year, week)
    end
  end

  defp relation_exists?(name) do
    %{rows: [[oid]]} = AlterneraProxy.Repo.query!("SELECT to_regclass($1)", [name])
    oid != nil
  end
end
