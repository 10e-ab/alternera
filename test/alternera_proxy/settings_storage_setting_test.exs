defmodule AlterneraProxy.SettingsStorageSettingTest do
  @moduledoc """
  `Settings.get_storage_setting/2`: a tenant's own recording size limits
  (`body_max_size_bytes`, `websocket_max_body_size_bytes`) reach the
  settings cache; nil falls back to the global default and 0 is kept as
  "no limit".
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.SettingsCache

  setup do
    {:ok, tenant: AlterneraProxy.TestHelpers.create_tenant()}
  end

  defp set_limits(tenant, params) do
    tenant
    |> Ash.Changeset.for_update(:update_storage_settings, params)
    |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(
      tenant.id,
      Ash.get!(Tenant, tenant.id, authorize?: false)
    )
  end

  test "a tenant's own limits are returned", %{tenant: tenant} do
    set_limits(tenant, %{body_max_size_bytes: 1_000, websocket_max_body_size_bytes: 2_000})

    assert Settings.get_storage_setting(tenant.id, :body_max_size_bytes) == 1_000
    assert Settings.get_storage_setting(tenant.id, :websocket_max_body_size_bytes) == 2_000
  end

  test "0 is no limit, not the default", %{tenant: tenant} do
    set_limits(tenant, %{body_max_size_bytes: 0})

    assert Settings.get_storage_setting(tenant.id, :body_max_size_bytes) == 0
  end

  test "nil falls back to the global default", %{tenant: tenant} do
    set_limits(tenant, %{body_max_size_bytes: nil, websocket_max_body_size_bytes: nil})

    assert Settings.get_storage_setting(tenant.id, :body_max_size_bytes) ==
             Defaults.body_max_size_bytes()

    assert Settings.get_storage_setting(tenant.id, :websocket_max_body_size_bytes) ==
             Defaults.websocket_max_body_size_bytes()
  end
end
