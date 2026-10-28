defmodule AlterneraProxy.SettingsCacheBodyMatchingFlagTest do
  @moduledoc """
  `SettingsCache.body_matching_enabled?/1` answers from an entry of its own,
  beside the tenant's settings map, so a request does not copy the map out
  of ETS to read one field. The entry must follow every write and delete of
  the settings.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SettingsCache

  setup do
    {:ok, tenant} =
      Tenant.create(
        %{name: "Body Matching Flag #{System.unique_integer([:positive])}"},
        authorize?: false
      )

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    %{tenant: tenant}
  end

  defp set_body_matching(tenant, enabled?) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, %{body_matching_enabled: enabled?}, authorize?: false)
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  test "follows the cached settings as they are updated", %{tenant: tenant} do
    refute SettingsCache.body_matching_enabled?(tenant.id)

    tenant = set_body_matching(tenant, true)
    assert SettingsCache.body_matching_enabled?(tenant.id)
    assert Settings.body_matching_enabled?(tenant.id)
    assert SettingsCache.get_settings(tenant.id).body_matching_enabled == true

    set_body_matching(tenant, false)
    refute SettingsCache.body_matching_enabled?(tenant.id)
    refute Settings.body_matching_enabled?(tenant.id)
  end

  test "answers for a binary tenant id as for its string form", %{tenant: tenant} do
    set_body_matching(tenant, true)

    assert SettingsCache.body_matching_enabled?(Ecto.UUID.dump!(tenant.id))
  end

  test "is dropped with the settings when the tenant is invalidated", %{tenant: tenant} do
    set_body_matching(tenant, true)

    :ok = SettingsCache.invalidate_tenant_sync(tenant.id)

    refute SettingsCache.body_matching_enabled?(tenant.id)
    assert SettingsCache.get_settings(tenant.id) == %{}
  end

  test "is false for a nil tenant and for a tenant never cached" do
    refute SettingsCache.body_matching_enabled?(nil)
    refute SettingsCache.body_matching_enabled?(Ecto.UUID.generate())
  end
end
