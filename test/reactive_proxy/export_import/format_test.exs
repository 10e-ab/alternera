defmodule ReactiveProxy.ExportImport.FormatTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.ExportImport.Format

  describe "current_version/0" do
    test "returns 1" do
      assert Format.current_version() == 1
    end
  end

  describe "supported?/1" do
    test "returns true for current version" do
      assert Format.supported?(1)
    end

    test "returns false for version higher than current" do
      refute Format.supported?(2)
    end

    test "returns false for version 0" do
      refute Format.supported?(0)
    end

    test "returns false for non-integer" do
      refute Format.supported?("1")
      refute Format.supported?(nil)
    end
  end

  describe "migrate/2" do
    test "returns data unchanged for current version" do
      data = %{"name" => "test"}
      assert {:ok, ^data} = Format.migrate(data, 1)
    end

    test "returns error for unsupported higher version" do
      assert {:error, message} = Format.migrate(%{}, 99)
      assert message =~ "Unsupported format version 99"
      assert message =~ "Please upgrade"
    end

    test "returns error for invalid version" do
      assert {:error, _} = Format.migrate(%{}, "bad")
    end
  end

  describe "validate_version/1" do
    test "accepts valid format_version" do
      assert {:ok, 1} = Format.validate_version(%{"format_version" => 1})
    end

    test "rejects unsupported version" do
      assert {:error, message} = Format.validate_version(%{"format_version" => 99})
      assert message =~ "Unsupported"
    end

    test "rejects non-integer version" do
      assert {:error, _} = Format.validate_version(%{"format_version" => "1"})
    end

    test "rejects missing format_version" do
      assert {:error, _} = Format.validate_version(%{})
    end
  end
end
