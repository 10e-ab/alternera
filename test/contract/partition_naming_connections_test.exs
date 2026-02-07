defmodule ReactiveProxy.Contract.PartitionNamingConnectionsTest do
  @moduledoc """
  Contract tests for Partition.Naming functions for connection table types.

  Tests that Naming functions work correctly for:
  - :inbound_connections
  - :outbound_connections
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Partition.Naming

  @tenant_id "88db662f-f514-439a-b1cc-11c0c67085bb"

  describe "parent_table/1" do
    test "returns inbound_connections for :inbound_connections" do
      assert Naming.parent_table(:inbound_connections) == "inbound_connections"
    end

    test "returns outbound_connections for :outbound_connections" do
      assert Naming.parent_table(:outbound_connections) == "outbound_connections"
    end
  end

  describe "table_prefix/1" do
    test "returns inbound_conn for :inbound_connections" do
      assert Naming.table_prefix(:inbound_connections) == "inbound_conn"
    end

    test "returns outbound_conn for :outbound_connections" do
      assert Naming.table_prefix(:outbound_connections) == "outbound_conn"
    end
  end

  describe "timestamp_column/1" do
    test "returns :connected_at for :inbound_connections" do
      assert Naming.timestamp_column(:inbound_connections) == :connected_at
    end

    test "returns :connected_at for :outbound_connections" do
      assert Naming.timestamp_column(:outbound_connections) == :connected_at
    end
  end

  describe "tenant_partition_name/2" do
    test "returns correct format for inbound_connections" do
      assert Naming.tenant_partition_name(:inbound_connections, @tenant_id) ==
               "inbound_conn_tenant_88db662f"
    end

    test "returns correct format for outbound_connections" do
      assert Naming.tenant_partition_name(:outbound_connections, @tenant_id) ==
               "outbound_conn_tenant_88db662f"
    end
  end

  describe "week_partition_name/4" do
    test "returns correct format for inbound_connections" do
      assert Naming.week_partition_name(:inbound_connections, @tenant_id, 2026, 6) ==
               "inbound_conn_tenant_88db662f_2026w06"
    end

    test "returns correct format for outbound_connections" do
      assert Naming.week_partition_name(:outbound_connections, @tenant_id, 2026, 6) ==
               "outbound_conn_tenant_88db662f_2026w06"
    end

    test "zero-pads single digit weeks" do
      assert Naming.week_partition_name(:inbound_connections, @tenant_id, 2026, 1) ==
               "inbound_conn_tenant_88db662f_2026w01"
    end
  end

  describe "week_storage_path/4" do
    test "returns nil for inbound_connections (no file storage)" do
      assert Naming.week_storage_path(:inbound_connections, @tenant_id, 2026, 6) == nil
    end

    test "returns nil for outbound_connections (no file storage)" do
      assert Naming.week_storage_path(:outbound_connections, @tenant_id, 2026, 6) == nil
    end
  end

  describe "parse_partition_name/1" do
    test "parses inbound_conn tenant partition" do
      assert {:ok, result} = Naming.parse_partition_name("inbound_conn_tenant_88db662f")
      assert result.table_type == :inbound_connections
      assert result.tenant_short_id == "88db662f"
      assert result.year == nil
      assert result.week == nil
    end

    test "parses inbound_conn week partition" do
      assert {:ok, result} = Naming.parse_partition_name("inbound_conn_tenant_88db662f_2026w06")
      assert result.table_type == :inbound_connections
      assert result.tenant_short_id == "88db662f"
      assert result.year == 2026
      assert result.week == 6
    end

    test "parses outbound_conn tenant partition" do
      assert {:ok, result} = Naming.parse_partition_name("outbound_conn_tenant_88db662f")
      assert result.table_type == :outbound_connections
      assert result.tenant_short_id == "88db662f"
      assert result.year == nil
      assert result.week == nil
    end

    test "parses outbound_conn week partition" do
      assert {:ok, result} = Naming.parse_partition_name("outbound_conn_tenant_88db662f_2026w06")
      assert result.table_type == :outbound_connections
      assert result.tenant_short_id == "88db662f"
      assert result.year == 2026
      assert result.week == 6
    end
  end

  describe "round-trip consistency for connections" do
    test "inbound_connections week partition name can be parsed back" do
      name = Naming.week_partition_name(:inbound_connections, @tenant_id, 2026, 6)
      assert {:ok, parsed} = Naming.parse_partition_name(name)

      assert parsed.table_type == :inbound_connections
      assert parsed.tenant_short_id == Naming.short_tenant_id(@tenant_id)
      assert parsed.year == 2026
      assert parsed.week == 6
    end

    test "outbound_connections week partition name can be parsed back" do
      name = Naming.week_partition_name(:outbound_connections, @tenant_id, 2026, 6)
      assert {:ok, parsed} = Naming.parse_partition_name(name)

      assert parsed.table_type == :outbound_connections
      assert parsed.tenant_short_id == Naming.short_tenant_id(@tenant_id)
      assert parsed.year == 2026
      assert parsed.week == 6
    end

    test "inbound_connections tenant partition name can be parsed back" do
      name = Naming.tenant_partition_name(:inbound_connections, @tenant_id)
      assert {:ok, parsed} = Naming.parse_partition_name(name)

      assert parsed.table_type == :inbound_connections
      assert parsed.tenant_short_id == Naming.short_tenant_id(@tenant_id)
    end

    test "outbound_connections tenant partition name can be parsed back" do
      name = Naming.tenant_partition_name(:outbound_connections, @tenant_id)
      assert {:ok, parsed} = Naming.parse_partition_name(name)

      assert parsed.table_type == :outbound_connections
      assert parsed.tenant_short_id == Naming.short_tenant_id(@tenant_id)
    end
  end
end
