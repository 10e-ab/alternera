defmodule ReactiveProxy.Contract.PartitionNamingTest do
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

  alias ReactiveProxy.Partition.Naming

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
end
