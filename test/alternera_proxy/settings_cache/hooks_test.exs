defmodule AlterneraProxy.SettingsCache.HooksTest do
  @moduledoc """
  `SettingsCache` calls the parts above the Kernel through
  `SettingsCache.Hooks`. The caller is tested where it always was, by what a
  settings change leaves behind; this pins what moved with the inversion: that
  config names an implementation of the whole contract.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Application.SettingsCacheHooks
  alias AlterneraProxy.SettingsCache.Hooks

  test "config names an implementation of every hook" do
    implementation = Application.fetch_env!(:alternera_proxy, :settings_cache_hooks)
    assert implementation == SettingsCacheHooks
    assert Code.ensure_loaded?(implementation)

    for {name, arity} <- Hooks.behaviour_info(:callbacks) do
      assert function_exported?(implementation, name, arity), "#{name}/#{arity}"
    end
  end
end
