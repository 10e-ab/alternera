defmodule AlterneraProxy.SettingsSearchSortRowThresholdTest do
  @moduledoc """
  `Settings.get_search_sort_row_threshold/1`: a tenant's own Search Sort
  Limit reaches the settings cache; nil (and no tenant at all) falls back to
  the global `sort_row_threshold`.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.SettingsCache

  setup do
    {:ok, tenant: AlterneraProxy.TestHelpers.create_tenant()}
  end

  defp set_threshold(tenant, value) do
    tenant
    |> Ash.Changeset.for_update(:update_monitor, %{search_sort_row_threshold: value})
    |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(
      tenant.id,
      Ash.get!(Tenant, tenant.id, authorize?: false)
    )
  end

  test "a tenant's own limit is returned", %{tenant: tenant} do
    set_threshold(tenant, 250_000)

    assert Settings.get_search_sort_row_threshold(tenant.id) == 250_000
  end

  test "nil falls back to the global default", %{tenant: tenant} do
    set_threshold(tenant, nil)

    assert Settings.get_search_sort_row_threshold(tenant.id) ==
             Defaults.search_sort_row_threshold()
  end

  test "no tenant gets the global default" do
    assert Settings.get_search_sort_row_threshold(nil) == Defaults.search_sort_row_threshold()
  end

  test "a value below the minimum is refused", %{tenant: tenant} do
    assert_raise Ash.Error.Invalid, fn -> set_threshold(tenant, 10) end
  end
end
