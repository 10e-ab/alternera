defmodule ReactiveProxy.Contract.RetentionSettingsTest do
  @moduledoc """
  Contract test for Settings.Defaults retention week functions.

  Tests that:
  - retention_min_weeks/0 reads :min_weeks from Application config
  - retention_max_weeks/0 reads :max_weeks from Application config
  - retention_default_weeks/0 reads :default_weeks from Application config
  - Falls back to defaults when config not set (1, 12, 4)
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.Settings.Defaults

  # Save and restore Application config around tests
  setup do
    # Save original config
    original_retention = Application.get_env(:reactive_proxy, :retention)

    on_exit(fn ->
      # Restore original config
      if original_retention do
        Application.put_env(:reactive_proxy, :retention, original_retention)
      else
        Application.delete_env(:reactive_proxy, :retention)
      end
    end)

    # Clear config for clean test state
    Application.delete_env(:reactive_proxy, :retention)

    :ok
  end

  describe "retention_min_weeks/0" do
    test "returns 1 as default when config not set" do
      assert Defaults.retention_min_weeks() == 1
    end

    test "reads :min_weeks from Application config" do
      Application.put_env(:reactive_proxy, :retention, min_weeks: 2)
      assert Defaults.retention_min_weeks() == 2
    end

    test "handles integer values correctly" do
      Application.put_env(:reactive_proxy, :retention, min_weeks: 5)
      assert Defaults.retention_min_weeks() == 5
    end
  end

  describe "retention_max_weeks/0" do
    test "returns 12 as default when config not set" do
      assert Defaults.retention_max_weeks() == 12
    end

    test "reads :max_weeks from Application config" do
      Application.put_env(:reactive_proxy, :retention, max_weeks: 52)
      assert Defaults.retention_max_weeks() == 52
    end

    test "handles integer values correctly" do
      Application.put_env(:reactive_proxy, :retention, max_weeks: 24)
      assert Defaults.retention_max_weeks() == 24
    end
  end

  describe "retention_default_weeks/0" do
    test "returns 4 as default when config not set" do
      assert Defaults.retention_default_weeks() == 4
    end

    test "reads :default_weeks from Application config" do
      Application.put_env(:reactive_proxy, :retention, default_weeks: 8)
      assert Defaults.retention_default_weeks() == 8
    end

    test "handles integer values correctly" do
      Application.put_env(:reactive_proxy, :retention, default_weeks: 6)
      assert Defaults.retention_default_weeks() == 6
    end
  end

  describe "configuration validation" do
    test "all retention functions return positive integers" do
      assert is_integer(Defaults.retention_min_weeks())
      assert Defaults.retention_min_weeks() > 0

      assert is_integer(Defaults.retention_max_weeks())
      assert Defaults.retention_max_weeks() > 0

      assert is_integer(Defaults.retention_default_weeks())
      assert Defaults.retention_default_weeks() > 0
    end

    test "default value is between min and max" do
      min = Defaults.retention_min_weeks()
      max = Defaults.retention_max_weeks()
      default = Defaults.retention_default_weeks()

      assert default >= min, "default (#{default}) should be >= min (#{min})"
      assert default <= max, "default (#{default}) should be <= max (#{max})"
    end
  end
end
