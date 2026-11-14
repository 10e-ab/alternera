defmodule AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpersTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers

  describe "format_bytes/2" do
    test "renders the blank placeholder for a missing or non-numeric value" do
      assert FormatHelpers.format_bytes(nil) == "-"
      assert FormatHelpers.format_bytes(nil, "—") == "—"
      assert FormatHelpers.format_bytes(nil, "") == ""
      assert FormatHelpers.format_bytes("12") == "-"
    end

    test "zero and negative counts render 0 B" do
      assert FormatHelpers.format_bytes(0) == "0 B"
      assert FormatHelpers.format_bytes(-5) == "0 B"
    end

    test "steps through B, KB, MB and GB, moving up when rounding reaches 1024" do
      assert FormatHelpers.format_bytes(1023) == "1023 B"
      assert FormatHelpers.format_bytes(1024) == "1.0 KB"
      assert FormatHelpers.format_bytes(1536) == "1.5 KB"
      assert FormatHelpers.format_bytes(1_048_575) == "1.0 MB"
      assert FormatHelpers.format_bytes(1_048_576) == "1.0 MB"
      assert FormatHelpers.format_bytes(1_073_741_823) == "1.0 GB"
      assert FormatHelpers.format_bytes(1_073_741_824) == "1.0 GB"
      assert FormatHelpers.format_bytes(5 * 1_073_741_824) == "5.0 GB"
    end

    test "rounds to one decimal" do
      assert FormatHelpers.format_bytes(1_310_720) == "1.3 MB"
      assert FormatHelpers.format_bytes(1_363_149) == "1.3 MB"
    end

    test "a float under a kilobyte renders whole bytes" do
      assert FormatHelpers.format_bytes(511.6) == "512 B"
      assert FormatHelpers.format_bytes(1023.6) == "1.0 KB"
    end
  end

  describe "format_number/1" do
    test "a non-number renders 0" do
      assert FormatHelpers.format_number(nil) == "0"
    end

    test "counts below a thousand render as they are" do
      assert FormatHelpers.format_number(0) == "0"
      assert FormatHelpers.format_number(999) == "999"
      assert FormatHelpers.format_number(2.345) == "2.3"
      assert FormatHelpers.format_number(999.96) == "1.0K"
    end

    test "thousands and millions shorten to K and M" do
      assert FormatHelpers.format_number(1_000) == "1.0K"
      assert FormatHelpers.format_number(12_345) == "12.3K"
      assert FormatHelpers.format_number(999_999) == "1.0M"
      assert FormatHelpers.format_number(1_000_000) == "1.0M"
      assert FormatHelpers.format_number(2_560_000) == "2.6M"
    end
  end

  describe "format_duration/2" do
    @start ~U[2026-01-01 00:00:00Z]

    test "no start and no finish" do
      assert FormatHelpers.format_duration(nil, @start) == "—"
      assert FormatHelpers.format_duration(@start, nil) == "Running..."
    end

    test "seconds, minutes and hours" do
      assert FormatHelpers.format_duration(@start, DateTime.add(@start, 59)) == "59.0 s"
      assert FormatHelpers.format_duration(@start, DateTime.add(@start, 60)) == "1 min 0 s"
      assert FormatHelpers.format_duration(@start, DateTime.add(@start, 3599)) == "59 min 59 s"

      assert FormatHelpers.format_duration(@start, DateTime.add(@start, 3600 + 120)) ==
               "1 h 2 min"
    end
  end
end
