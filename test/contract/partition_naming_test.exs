defmodule AlterneraProxy.Contract.PartitionNamingTest do
  @moduledoc """
  Contract test for Partition.Naming functions.

  Tests that:
  - short_tenant_id/1 returns first 8 chars
  - week_string/2 returns formatted week (e.g., "2025w01")
  - tenant_partition_name/1 returns correct format
  - week_partition_name/3 returns correct format
  - parse_partition_name/1 parses back to components
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Partition.Period

  @tenant_id "88db662f-f514-439a-b1cc-11c0c67085bb"

  describe "short_tenant_id/1" do
    test "returns first 8 characters of UUID" do
      assert Naming.short_tenant_id(@tenant_id) == "88db662f"
    end

    test "handles UUID without dashes" do
      uuid = "88db662ff514439ab1cc11c0c67085bb"
      assert Naming.short_tenant_id(uuid) == "88db662f"
    end

    test "works with different UUIDs" do
      assert Naming.short_tenant_id("27fac2d4-abcd-1234-5678-123456789012") == "27fac2d4"
      assert Naming.short_tenant_id("5d4355c5-1111-2222-3333-444455556666") == "5d4355c5"
    end

    # The short id names partition tables in DDL; eight arbitrary characters
    # used to pass.
    test "raises on anything but a UUID" do
      for bad <- ["../../x", "88db662f", "88db662g-f514-439a-b1cc-11c0c67085bb", ""] do
        assert_raise ArgumentError, fn -> Naming.short_tenant_id(bad) end
      end
    end
  end

  describe "tenant_uuid!/1" do
    test "returns a UUID unchanged, hyphenated or not, any case" do
      for id <- [@tenant_id, "88db662ff514439ab1cc11c0c67085bb", String.upcase(@tenant_id)] do
        assert Naming.tenant_uuid!(id) == id
      end
    end

    test "raises on a quote, a path or a short id" do
      for bad <- ["x') OR true --", "#{@tenant_id}/..", "#{@tenant_id}'"] do
        assert_raise ArgumentError, fn -> Naming.tenant_uuid!(bad) end
      end
    end
  end

  describe "week_string/2" do
    test "formats single-digit week with zero padding" do
      assert Naming.week_string(2025, 1) == "2025w01"
      assert Naming.week_string(2025, 9) == "2025w09"
    end

    test "formats double-digit week correctly" do
      assert Naming.week_string(2025, 10) == "2025w10"
      assert Naming.week_string(2025, 48) == "2025w48"
      assert Naming.week_string(2025, 52) == "2025w52"
    end

    test "handles week 53 (leap years)" do
      assert Naming.week_string(2020, 53) == "2020w53"
    end

    test "works with different years" do
      assert Naming.week_string(2024, 15) == "2024w15"
      assert Naming.week_string(2026, 30) == "2026w30"
    end
  end

  describe "tenant_partition_name/1" do
    test "returns correct format for tenant partition" do
      assert Naming.tenant_partition_name(@tenant_id) == "http_exchanges_tenant_88db662f"
    end

    test "uses short tenant ID in name" do
      name = Naming.tenant_partition_name("27fac2d4-abcd-1234-5678-123456789012")
      assert name == "http_exchanges_tenant_27fac2d4"
    end
  end

  describe "week_partition_name/3" do
    test "returns correct format for week partition" do
      name = Naming.week_partition_name(@tenant_id, 2025, 48)
      assert name == "http_exchanges_tenant_88db662f_2025w48"
    end

    test "pads week number with zero" do
      name = Naming.week_partition_name(@tenant_id, 2025, 1)
      assert name == "http_exchanges_tenant_88db662f_2025w01"
    end

    test "handles week 53" do
      name = Naming.week_partition_name(@tenant_id, 2020, 53)
      assert name == "http_exchanges_tenant_88db662f_2020w53"
    end
  end

  describe "parse_partition_name/1" do
    test "parses tenant partition name" do
      assert {:ok, parsed} = Naming.parse_partition_name("http_exchanges_tenant_88db662f")
      assert parsed.tenant_short_id == "88db662f"
      assert parsed.year == nil
      assert parsed.week == nil
    end

    test "parses week partition name" do
      assert {:ok, parsed} = Naming.parse_partition_name("http_exchanges_tenant_88db662f_2025w48")
      assert parsed.tenant_short_id == "88db662f"
      assert parsed.year == 2025
      assert parsed.week == 48
    end

    test "parses single-digit week" do
      assert {:ok, parsed} = Naming.parse_partition_name("http_exchanges_tenant_27fac2d4_2025w01")
      assert parsed.tenant_short_id == "27fac2d4"
      assert parsed.year == 2025
      assert parsed.week == 1
    end

    test "returns error for invalid format" do
      assert :error = Naming.parse_partition_name("invalid_name")
      assert :error = Naming.parse_partition_name("http_exchanges_2025w48")
      assert :error = Naming.parse_partition_name("")
    end
  end

  describe "round-trip consistency" do
    test "week_partition_name can be parsed back" do
      name = Naming.week_partition_name(@tenant_id, 2025, 48)
      assert {:ok, parsed} = Naming.parse_partition_name(name)

      assert parsed.tenant_short_id == Naming.short_tenant_id(@tenant_id)
      assert parsed.year == 2025
      assert parsed.week == 48
    end

    test "tenant_partition_name can be parsed back" do
      name = Naming.tenant_partition_name(@tenant_id)
      assert {:ok, parsed} = Naming.parse_partition_name(name)

      assert parsed.tenant_short_id == Naming.short_tenant_id(@tenant_id)
    end
  end

  # ============================================================================
  # Generic Period-based functions
  # ============================================================================

  describe "partition_name/3" do
    test "generates day partition name" do
      period = Period.new(:day, ~D[2026-03-16])
      name = Naming.partition_name(:http_exchanges, @tenant_id, period)
      assert name == "http_exchanges_tenant_88db662f_d20260316"
    end

    test "generates week partition name (same as week_partition_name)" do
      period = Period.new(:week, {2025, 48})
      name = Naming.partition_name(:http_exchanges, @tenant_id, period)
      assert name == "http_exchanges_tenant_88db662f_2025w48"
    end

    test "generates month partition name" do
      period = Period.new(:month, {2026, 3})
      name = Naming.partition_name(:http_exchanges, @tenant_id, period)
      assert name == "http_exchanges_tenant_88db662f_m202603"
    end

    test "works with different table types" do
      period = Period.new(:day, ~D[2026-03-16])
      name = Naming.partition_name(:websocket_sessions, @tenant_id, period)
      assert name == "ws_sessions_tenant_88db662f_d20260316"
    end
  end

  describe "storage_path/3" do
    test "generates day storage path" do
      period = Period.new(:day, ~D[2026-03-16])
      path = Naming.storage_path(:http_exchanges, @tenant_id, period)
      assert path == "#{@tenant_id}/http/d20260316"
    end

    test "generates week storage path" do
      period = Period.new(:week, {2025, 48})
      path = Naming.storage_path(:http_exchanges, @tenant_id, period)
      assert path == "#{@tenant_id}/http/2025w48"
    end

    test "generates month storage path" do
      period = Period.new(:month, {2026, 3})
      path = Naming.storage_path(:http_exchanges, @tenant_id, period)
      assert path == "#{@tenant_id}/http/m202603"
    end

    test "raises on a tenant id that is not a UUID" do
      period = Period.new(:day, ~D[2026-03-16])

      assert_raise ArgumentError, fn ->
        Naming.storage_path(:http_exchanges, "../../etc", period)
      end
    end

    test "returns nil for table types without file storage" do
      period = Period.new(:day, ~D[2026-03-16])
      assert nil == Naming.storage_path(:pipeline_executions, @tenant_id, period)
    end
  end

  describe "parse_partition_name/1 with day and month" do
    test "parses day partition name" do
      assert {:ok, parsed} =
               Naming.parse_partition_name("http_exchanges_tenant_88db662f_d20260316")

      assert parsed.table_type == :http_exchanges
      assert parsed.tenant_short_id == "88db662f"
      assert parsed.period.interval == :day
      assert parsed.period.start_date == ~D[2026-03-16]
      # year/week are nil for day partitions
      assert parsed.year == nil
      assert parsed.week == nil
    end

    test "parses month partition name" do
      assert {:ok, parsed} =
               Naming.parse_partition_name("http_exchanges_tenant_88db662f_m202603")

      assert parsed.table_type == :http_exchanges
      assert parsed.tenant_short_id == "88db662f"
      assert parsed.period.interval == :month
      assert parsed.period.start_date == ~D[2026-03-01]
      assert parsed.year == nil
      assert parsed.week == nil
    end

    test "week partition includes period in result" do
      assert {:ok, parsed} =
               Naming.parse_partition_name("http_exchanges_tenant_88db662f_2025w48")

      assert parsed.year == 2025
      assert parsed.week == 48
      assert parsed.period.interval == :week
    end

    test "tenant partition has nil period" do
      assert {:ok, parsed} = Naming.parse_partition_name("http_exchanges_tenant_88db662f")
      assert parsed.period == nil
    end

    test "parses day partition for different table types" do
      assert {:ok, parsed} =
               Naming.parse_partition_name("ws_sessions_tenant_88db662f_d20260316")

      assert parsed.table_type == :websocket_sessions
      assert parsed.period.interval == :day
    end

    test "parses month partition for different table types" do
      assert {:ok, parsed} =
               Naming.parse_partition_name("pipeline_exec_tenant_88db662f_m202603")

      assert parsed.table_type == :pipeline_executions
      assert parsed.period.interval == :month
    end
  end

  describe "partition_name/3 round-trip" do
    test "day partition name can be parsed back" do
      period = Period.new(:day, ~D[2026-03-16])
      name = Naming.partition_name(:http_exchanges, @tenant_id, period)
      assert {:ok, parsed} = Naming.parse_partition_name(name)

      assert parsed.tenant_short_id == Naming.short_tenant_id(@tenant_id)
      assert parsed.period.interval == :day
      assert parsed.period.start_date == ~D[2026-03-16]
    end

    test "month partition name can be parsed back" do
      period = Period.new(:month, {2026, 3})
      name = Naming.partition_name(:http_exchanges, @tenant_id, period)
      assert {:ok, parsed} = Naming.parse_partition_name(name)

      assert parsed.tenant_short_id == Naming.short_tenant_id(@tenant_id)
      assert parsed.period.interval == :month
      assert parsed.period.start_date == ~D[2026-03-01]
    end
  end
end
