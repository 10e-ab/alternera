defmodule ReactiveProxy.Contract.PartitionNamingTableTypesTest do
  @moduledoc """
  Contract tests for table-agnostic Partition.Naming functions.

  Tests that Naming functions work correctly for all table types:
  - :http_exchanges
  - :websocket_sessions
  - :websocket_messages
  - :rule_executions
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Partition.Naming

  @tenant_id "88db662f-f514-439a-b1cc-11c0c67085bb"

  describe "parent_table/1" do
    test "returns http_exchanges for :http_exchanges" do
      assert Naming.parent_table(:http_exchanges) == "http_exchanges"
    end

    test "returns websocket_sessions for :websocket_sessions" do
      assert Naming.parent_table(:websocket_sessions) == "websocket_sessions"
    end

    test "returns websocket_messages for :websocket_messages" do
      assert Naming.parent_table(:websocket_messages) == "websocket_messages"
    end

    test "returns rule_executions for :rule_executions" do
      assert Naming.parent_table(:rule_executions) == "rule_executions"
    end
  end

  describe "table_prefix/1" do
    test "returns http_exchanges for :http_exchanges" do
      assert Naming.table_prefix(:http_exchanges) == "http_exchanges"
    end

    test "returns ws_sessions for :websocket_sessions" do
      assert Naming.table_prefix(:websocket_sessions) == "ws_sessions"
    end

    test "returns ws_messages for :websocket_messages" do
      assert Naming.table_prefix(:websocket_messages) == "ws_messages"
    end

    test "returns rule_exec for :rule_executions" do
      assert Naming.table_prefix(:rule_executions) == "rule_exec"
    end
  end

  describe "timestamp_column/1" do
    test "returns :requested_at for :http_exchanges" do
      assert Naming.timestamp_column(:http_exchanges) == :requested_at
    end

    test "returns :connected_at for :websocket_sessions" do
      assert Naming.timestamp_column(:websocket_sessions) == :connected_at
    end

    test "returns :timestamp for :websocket_messages" do
      assert Naming.timestamp_column(:websocket_messages) == :timestamp
    end

    test "returns :inserted_at for :rule_executions" do
      assert Naming.timestamp_column(:rule_executions) == :inserted_at
    end
  end

  describe "tenant_partition_name/2" do
    test "returns correct format for http_exchanges" do
      assert Naming.tenant_partition_name(:http_exchanges, @tenant_id) ==
               "http_exchanges_tenant_88db662f"
    end

    test "returns correct format for websocket_sessions" do
      assert Naming.tenant_partition_name(:websocket_sessions, @tenant_id) ==
               "ws_sessions_tenant_88db662f"
    end

    test "returns correct format for websocket_messages" do
      assert Naming.tenant_partition_name(:websocket_messages, @tenant_id) ==
               "ws_messages_tenant_88db662f"
    end

    test "returns correct format for rule_executions" do
      assert Naming.tenant_partition_name(:rule_executions, @tenant_id) ==
               "rule_exec_tenant_88db662f"
    end
  end

  describe "week_partition_name/4" do
    test "returns correct format for http_exchanges" do
      assert Naming.week_partition_name(:http_exchanges, @tenant_id, 2025, 48) ==
               "http_exchanges_tenant_88db662f_2025w48"
    end

    test "returns correct format for websocket_sessions" do
      assert Naming.week_partition_name(:websocket_sessions, @tenant_id, 2025, 48) ==
               "ws_sessions_tenant_88db662f_2025w48"
    end

    test "returns correct format for websocket_messages" do
      assert Naming.week_partition_name(:websocket_messages, @tenant_id, 2025, 48) ==
               "ws_messages_tenant_88db662f_2025w48"
    end

    test "returns correct format for rule_executions" do
      assert Naming.week_partition_name(:rule_executions, @tenant_id, 2025, 48) ==
               "rule_exec_tenant_88db662f_2025w48"
    end

    test "zero-pads single digit weeks" do
      assert Naming.week_partition_name(:websocket_sessions, @tenant_id, 2025, 1) ==
               "ws_sessions_tenant_88db662f_2025w01"
    end
  end

  describe "week_storage_path/4" do
    test "returns http subdirectory for http_exchanges" do
      assert Naming.week_storage_path(:http_exchanges, @tenant_id, 2025, 48) ==
               "#{@tenant_id}/http/2025w48"
    end

    test "returns websocket subdirectory for websocket_messages" do
      assert Naming.week_storage_path(:websocket_messages, @tenant_id, 2025, 48) ==
               "#{@tenant_id}/websocket/2025w48"
    end

    test "returns nil for tables without file storage" do
      # websocket_sessions and rule_executions don't have file storage
      assert Naming.week_storage_path(:websocket_sessions, @tenant_id, 2025, 48) == nil
      assert Naming.week_storage_path(:rule_executions, @tenant_id, 2025, 48) == nil
    end
  end

  describe "parse_partition_name/1 with table types" do
    test "parses http_exchanges tenant partition" do
      assert {:ok, result} = Naming.parse_partition_name("http_exchanges_tenant_88db662f")
      assert result.table_type == :http_exchanges
      assert result.tenant_short_id == "88db662f"
      assert result.year == nil
      assert result.week == nil
    end

    test "parses http_exchanges week partition" do
      assert {:ok, result} = Naming.parse_partition_name("http_exchanges_tenant_88db662f_2025w48")
      assert result.table_type == :http_exchanges
      assert result.tenant_short_id == "88db662f"
      assert result.year == 2025
      assert result.week == 48
    end

    test "parses ws_sessions tenant partition" do
      assert {:ok, result} = Naming.parse_partition_name("ws_sessions_tenant_88db662f")
      assert result.table_type == :websocket_sessions
      assert result.tenant_short_id == "88db662f"
    end

    test "parses ws_sessions week partition" do
      assert {:ok, result} = Naming.parse_partition_name("ws_sessions_tenant_88db662f_2025w48")
      assert result.table_type == :websocket_sessions
      assert result.year == 2025
      assert result.week == 48
    end

    test "parses ws_messages tenant partition" do
      assert {:ok, result} = Naming.parse_partition_name("ws_messages_tenant_88db662f")
      assert result.table_type == :websocket_messages
    end

    test "parses ws_messages week partition" do
      assert {:ok, result} = Naming.parse_partition_name("ws_messages_tenant_88db662f_2025w01")
      assert result.table_type == :websocket_messages
      assert result.week == 1
    end

    test "parses rule_exec tenant partition" do
      assert {:ok, result} = Naming.parse_partition_name("rule_exec_tenant_88db662f")
      assert result.table_type == :rule_executions
    end

    test "parses rule_exec week partition" do
      assert {:ok, result} = Naming.parse_partition_name("rule_exec_tenant_88db662f_2025w48")
      assert result.table_type == :rule_executions
      assert result.year == 2025
      assert result.week == 48
    end

    test "returns error for invalid partition name" do
      assert :error = Naming.parse_partition_name("invalid_partition_name")
    end
  end

  describe "backward compatibility" do
    test "tenant_partition_name/1 still works for http_exchanges" do
      # Original single-argument function should still work
      assert Naming.tenant_partition_name(@tenant_id) == "http_exchanges_tenant_88db662f"
    end

    test "week_partition_name/3 still works for http_exchanges" do
      # Original three-argument function should still work
      assert Naming.week_partition_name(@tenant_id, 2025, 48) ==
               "http_exchanges_tenant_88db662f_2025w48"
    end

    test "week_storage_path/3 still works for http_exchanges" do
      # Original three-argument function should still work
      assert Naming.week_storage_path(@tenant_id, 2025, 48) == "#{@tenant_id}/http/2025w48"
    end
  end
end
