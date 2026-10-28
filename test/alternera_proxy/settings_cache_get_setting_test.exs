defmodule AlterneraProxy.SettingsCacheGetSettingTest do
  @moduledoc """
  `SettingsCache.get_setting/3` reads one field of a tenant's settings
  without copying the map: it answers what `Map.get(get_settings(id), key,
  default)` answers, for every field, after every save and after the
  tenant's entry is dropped.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.SettingsCache

  defp save(tenant, attrs) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
      |> Ash.update!(authorize?: false)

    :ok = SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  setup do
    tenant = create_tenant()
    :ok = SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  test "every field reads as it does from the map", %{tenant: tenant} do
    settings = SettingsCache.get_settings(tenant.id)
    assert map_size(settings) > 10

    for {key, value} <- settings,
        do: assert(SettingsCache.get_setting(tenant.id, key, :default) == value, "#{key}")
  end

  test "a field the settings lack, a nil tenant and an unknown one read the default",
       %{tenant: tenant} do
    assert SettingsCache.get_setting(tenant.id, :no_such_setting, :default) == :default
    assert SettingsCache.get_setting(nil, :redaction_enabled, :default) == :default

    assert SettingsCache.get_setting(Ecto.UUID.generate(), :redaction_enabled, :default) ==
             :default
  end

  test "a save is read at once", %{tenant: tenant} do
    refute SettingsCache.get_setting(tenant.id, :redaction_enabled, false)
    save(tenant, %{redaction_enabled: true})
    assert SettingsCache.get_setting(tenant.id, :redaction_enabled, false)
  end

  test "a dropped tenant reads the default again", %{tenant: tenant} do
    assert SettingsCache.get_setting(tenant.id, :recording_mode, :default) != :default

    :ok = SettingsCache.invalidate_tenant_sync(tenant.id)
    assert SettingsCache.get_setting(tenant.id, :recording_mode, :default) == :default
  end
end
