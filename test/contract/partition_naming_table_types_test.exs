defmodule ReactiveProxy.Contract.PartitionNamingTableTypesTest do
  @moduledoc """
  Contract for the table-agnostic `Partition.Naming` functions, over every
  partitioned table type.

  The expected values are written out here rather than read from
  `Naming`'s own config, so a changed prefix or column fails a test instead
  of agreeing with itself. A new table type fails the coverage test until it
  is added to `@expected`.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Partition.Naming

  @tenant_id "88db662f-f514-439a-b1cc-11c0c67085bb"

  # table type => {parent table, partition prefix, timestamp column, storage subdir}
  @expected %{
    http_exchanges: {"http_exchanges", "http_exchanges", :requested_at, "http"},
    websocket_sessions: {"websocket_sessions", "ws_sessions", :connected_at, nil},
    websocket_messages: {"websocket_messages", "ws_messages", :timestamp, "websocket"},
    rule_executions: {"rule_executions", "rule_exec", :inserted_at, nil},
    test_executions: {"test_executions", "test_exec", :inserted_at, nil},
    passthrough_stats: {"passthrough_stats", "pass_stats", :period_start, nil},
    certificate_errors: {"certificate_errors", "cert_errors", :occurred_at, nil},
    performance_metrics: {"performance_metric_snapshots", "perf_metrics", :snapshot_at, nil},
    inbound_connections: {"inbound_connections", "inbound_conn", :connected_at, nil},
    outbound_connections: {"outbound_connections", "outbound_conn", :connected_at, nil}
  }

  test "every table type is covered here" do
    assert Enum.sort(Naming.table_types()) == Enum.sort(Map.keys(@expected))
  end

  for {type, {parent, prefix, column, subdir}} <- @expected do
    describe "#{type}" do
      test "parent table, prefix, timestamp column and storage path" do
        type = unquote(type)

        assert Naming.parent_table(type) == unquote(parent)
        assert Naming.table_prefix(type) == unquote(prefix)
        assert Naming.timestamp_column(type) == unquote(column)

        expected_path =
          if unquote(subdir), do: "#{@tenant_id}/#{unquote(subdir)}/2025w48", else: nil

        assert Naming.week_storage_path(type, @tenant_id, 2025, 48) == expected_path
      end

      test "tenant and week partition names, and both parse back" do
        type = unquote(type)
        tenant_partition = "#{unquote(prefix)}_tenant_88db662f"

        assert Naming.tenant_partition_name(type, @tenant_id) == tenant_partition

        assert Naming.week_partition_name(type, @tenant_id, 2025, 48) ==
                 "#{tenant_partition}_2025w48"

        assert {:ok, %{table_type: ^type, tenant_short_id: "88db662f", year: nil, week: nil}} =
                 Naming.parse_partition_name(tenant_partition)

        assert {:ok, %{table_type: ^type, tenant_short_id: "88db662f", year: 2025, week: 48}} =
                 Naming.parse_partition_name("#{tenant_partition}_2025w48")
      end
    end
  end

  test "single-digit weeks are zero-padded and parse back" do
    name = Naming.week_partition_name(:websocket_sessions, @tenant_id, 2025, 1)

    assert name == "ws_sessions_tenant_88db662f_2025w01"
    assert {:ok, %{year: 2025, week: 1}} = Naming.parse_partition_name(name)
  end

  test "a name that is not a partition does not parse" do
    assert :error = Naming.parse_partition_name("invalid_partition_name")
  end

  test "week_storage_path/3 is the http_exchanges path" do
    assert Naming.week_storage_path(@tenant_id, 2025, 48) == "#{@tenant_id}/http/2025w48"
  end
end
