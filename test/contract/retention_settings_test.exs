defmodule AlterneraProxy.Contract.RetentionSettingsTest do
  @moduledoc """
  Contract test for Settings.Defaults retention week functions.

  Tests that:
  - retention_min/0 reads :min_weeks from Application config
  - retention_max/0 reads :max_weeks from Application config
  - retention_default/0 reads :default_weeks from Application config
  - Falls back to defaults when config not set (1, 12, 4)
  """

  use ExUnit.Case, async: false

  alias AlterneraProxy.Settings.Defaults

  # Save and restore Application config around tests
  setup do
    # Save original config
    original_retention = Application.get_env(:alternera_proxy, :retention)

    on_exit(fn ->
      # Restore original config
      if original_retention do
        Application.put_env(:alternera_proxy, :retention, original_retention)
      else
        Application.delete_env(:alternera_proxy, :retention)
      end
    end)

    # Clear config for clean test state
    Application.delete_env(:alternera_proxy, :retention)

    :ok
  end

  describe "retention_min/0" do
    test "returns 0 as default when config not set (0 = keep forever)" do
      assert Defaults.retention_min() == 0
    end

    test "reads :min_weeks from Application config" do
      Application.put_env(:alternera_proxy, :retention, min_weeks: 2)
      assert Defaults.retention_min() == 2
    end
  end

  describe "retention_max/0" do
    test "returns 12 as default when config not set" do
      assert Defaults.retention_max() == 12
    end

    test "reads :max_weeks from Application config" do
      Application.put_env(:alternera_proxy, :retention, max_weeks: 52)
      assert Defaults.retention_max() == 52
    end
  end

  describe "retention_default/0" do
    test "returns 4 as default when config not set" do
      assert Defaults.retention_default() == 4
    end

    test "reads :default_weeks from Application config" do
      Application.put_env(:alternera_proxy, :retention, default_weeks: 8)
      assert Defaults.retention_default() == 8
    end
  end
end
