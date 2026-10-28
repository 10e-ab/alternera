defmodule AlterneraProxy.Contract.PartitionCleanupConnectionsTest do
  @moduledoc """
  Contract tests verifying that partition maintenance covers the connection
  table types.

  PartitionCleanupWorker, PartitionMaintenanceWorker, and CreateTenantPartitions
  all derive their `@table_types` from the canonical `Naming.table_types/0`
  (backed by `Naming.@table_configs`), so covering a table type means: it is in
  the canonical list, and each module still sources its list from there instead
  of re-hardcoding it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Accounts.Changes.CreateTenantPartitions
  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.Workers.{PartitionCleanupWorker, PartitionMaintenanceWorker}

  describe "canonical table types" do
    test "include :inbound_connections and :outbound_connections" do
      table_types = Naming.table_types()
      assert :inbound_connections in table_types
      assert :outbound_connections in table_types
    end
  end

  describe "table-type list is not re-hardcoded" do
    # Module attributes aren't accessible at runtime, so verify from source
    # that each module derives @table_types from the canonical helper rather
    # than duplicating the list (duplication is how connection tables went
    # missing from maintenance in the past).
    for module <- [PartitionCleanupWorker, PartitionMaintenanceWorker, CreateTenantPartitions] do
      test "#{inspect(module)} derives @table_types from Naming.table_types/0" do
        source =
          unquote(module).module_info(:compile)[:source]
          |> to_string()
          |> File.read!()

        assert source =~ "@table_types AlterneraProxy.Partition.Naming.table_types()"
      end
    end
  end

  describe "Settings.Defaults" do
    test "provides inbound_connections_retention_default" do
      result = Defaults.inbound_connections_retention_default()
      assert is_integer(result)
      assert result > 0
    end

    test "provides outbound_connections_retention_default" do
      result = Defaults.outbound_connections_retention_default()
      assert is_integer(result)
      assert result > 0
    end

    test "retention section includes connection defaults" do
      section = Defaults.section(:retention)
      assert Map.has_key?(section, :inbound_connections_retention)
      assert Map.has_key?(section, :outbound_connections_retention)
    end
  end
end
