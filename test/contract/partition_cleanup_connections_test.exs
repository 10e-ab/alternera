defmodule ReactiveProxy.Contract.PartitionCleanupConnectionsTest do
  @moduledoc """
  Contract tests verifying that PartitionCleanupWorker, PartitionMaintenanceWorker,
  and CreateTenantPartitions all include connection table types.
  """
  use ExUnit.Case, async: true

  describe "PartitionCleanupWorker" do
    test "includes :inbound_connections in table types" do
      table_types = get_module_attribute(ReactiveProxy.Workers.PartitionCleanupWorker)
      assert :inbound_connections in table_types
    end

    test "includes :outbound_connections in table types" do
      table_types = get_module_attribute(ReactiveProxy.Workers.PartitionCleanupWorker)
      assert :outbound_connections in table_types
    end
  end

  describe "PartitionMaintenanceWorker" do
    test "includes :inbound_connections in table types" do
      table_types = get_module_attribute(ReactiveProxy.Workers.PartitionMaintenanceWorker)
      assert :inbound_connections in table_types
    end

    test "includes :outbound_connections in table types" do
      table_types = get_module_attribute(ReactiveProxy.Workers.PartitionMaintenanceWorker)
      assert :outbound_connections in table_types
    end
  end

  describe "CreateTenantPartitions" do
    test "includes :inbound_connections in table types" do
      table_types =
        get_module_attribute(ReactiveProxy.Accounts.Changes.CreateTenantPartitions)

      assert :inbound_connections in table_types
    end

    test "includes :outbound_connections in table types" do
      table_types =
        get_module_attribute(ReactiveProxy.Accounts.Changes.CreateTenantPartitions)

      assert :outbound_connections in table_types
    end
  end

  describe "Settings.Defaults" do
    test "provides inbound_connections_retention_default_weeks" do
      result = ReactiveProxy.Settings.Defaults.inbound_connections_retention_default_weeks()
      assert is_integer(result)
      assert result > 0
    end

    test "provides outbound_connections_retention_default_weeks" do
      result = ReactiveProxy.Settings.Defaults.outbound_connections_retention_default_weeks()
      assert is_integer(result)
      assert result > 0
    end

    test "retention section includes connection defaults" do
      section = ReactiveProxy.Settings.Defaults.section(:retention)
      assert Map.has_key?(section, :inbound_connections_retention_weeks)
      assert Map.has_key?(section, :outbound_connections_retention_weeks)
    end
  end

  # Helper to get @table_types module attribute via reflection.
  # Since module attributes are compile-time, we check if the module
  # has a function that exposes them, or we verify behavior indirectly.
  defp get_module_attribute(module) do
    # Module attributes aren't accessible at runtime, so we read from source
    source_path = module.module_info(:compile)[:source] |> to_string()

    source_path
    |> File.read!()
    |> extract_table_types()
  end

  defp extract_table_types(source) do
    # Extract atoms from @table_types list in source
    case Regex.scan(~r/@table_types\s*\[([\s\S]*?)\]/, source) do
      [[_full, content]] ->
        Regex.scan(~r/:(\w+)/, content)
        |> Enum.map(fn [_, atom] -> String.to_existing_atom(atom) end)

      _ ->
        []
    end
  end
end
