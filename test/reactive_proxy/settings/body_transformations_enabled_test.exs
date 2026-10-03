defmodule ReactiveProxy.Settings.BodyTransformationsEnabledTest do
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SettingsCache

  test "a nil tenant is false" do
    refute Settings.body_transformations_enabled?(nil)
  end

  test "defaults to false, true after an update" do
    tenant = create_tenant()
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    refute Settings.body_transformations_enabled?(tenant.id)

    updated =
      tenant
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    assert %Tenant{body_transformations_enabled: true} = updated
    SettingsCache.update_tenant_settings_sync(tenant.id, updated)
    assert Settings.body_transformations_enabled?(tenant.id)
  end
end
