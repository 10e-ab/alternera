defmodule AlterneraProxy.Settings.BodyTransformationsEnabledTest do
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SettingsCache

  test "a nil tenant is false" do
    refute Settings.body_transformations_enabled?(nil)
  end

  test "defaults to true, false after an update" do
    tenant = create_tenant()
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    assert Settings.body_transformations_enabled?(tenant.id)

    updated =
      tenant
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: false},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    assert %Tenant{body_transformations_enabled: false} = updated
    SettingsCache.update_tenant_settings_sync(tenant.id, updated)
    refute Settings.body_transformations_enabled?(tenant.id)
  end
end
