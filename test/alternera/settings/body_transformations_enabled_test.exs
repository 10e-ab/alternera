defmodule Alternera.Settings.BodyTransformationsEnabledTest do
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.Tenant
  alias Alternera.Settings
  alias Alternera.SettingsCache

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
