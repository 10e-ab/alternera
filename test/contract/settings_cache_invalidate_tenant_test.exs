defmodule ReactiveProxy.SettingsCacheInvalidateTenantTest do
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.SettingsCache

  setup do
    {:ok, tenant} =
      Tenant.create(
        %{
          name: "Invalidate Test Tenant #{System.unique_integer([:positive])}",
          ignored_hosts: ["example.com"],
          recording_mode: :record_all
        },
        authorize?: false
      )

    # Update settings cache with new tenant (synchronously)
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    %{tenant: tenant}
  end

  describe "invalidate_tenant/1" do
    test "removes cached settings for tenant", %{tenant: tenant} do
      # Verify settings are cached
      settings = SettingsCache.get_settings(tenant.id)
      assert settings[:ignored_hosts] == ["example.com"]

      # Invalidate (async)
      SettingsCache.invalidate_tenant(tenant.id)

      # Synchronize - wait for cast to complete
      :sys.get_state(SettingsCache.server_name())

      # Settings should be empty after invalidation
      settings_after = SettingsCache.get_settings(tenant.id)
      assert settings_after == %{}
    end

    test "does not affect other tenants", %{tenant: tenant} do
      # Create another tenant
      {:ok, other_tenant} =
        Tenant.create(
          %{
            name: "Other Tenant #{System.unique_integer([:positive])}",
            ignored_hosts: ["other.com"]
          },
          authorize?: false
        )

      SettingsCache.update_tenant_settings_sync(other_tenant.id, other_tenant)

      # Invalidate first tenant
      SettingsCache.invalidate_tenant(tenant.id)
      :sys.get_state(SettingsCache.server_name())

      # Other tenant should still have settings
      other_settings = SettingsCache.get_settings(other_tenant.id)
      assert other_settings[:ignored_hosts] == ["other.com"]
    end
  end

  describe "invalidate_tenant_sync/1" do
    test "synchronously removes cached settings", %{tenant: tenant} do
      # Verify settings are cached
      settings = SettingsCache.get_settings(tenant.id)
      assert settings[:ignored_hosts] == ["example.com"]

      # Invalidate (sync)
      :ok = SettingsCache.invalidate_tenant_sync(tenant.id)

      # Settings should be empty immediately
      settings_after = SettingsCache.get_settings(tenant.id)
      assert settings_after == %{}
    end

    test "handles non-existent tenant gracefully" do
      # Should not raise for non-existent tenant
      :ok = SettingsCache.invalidate_tenant_sync("00000000-0000-0000-0000-000000000000")
    end
  end
end
