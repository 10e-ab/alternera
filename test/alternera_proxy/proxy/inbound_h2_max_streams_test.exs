defmodule AlterneraProxy.Proxy.InboundH2MaxStreamsTest do
  @moduledoc """
  Unit tests for per-tenant inbound_http2_max_concurrent_streams enforcement.

  Tests the settings layer (tenant setting → SettingsCache → get_pool_setting).
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.SettingsCache

  # ── Settings layer tests ───────────────────────────────────────────────

  describe "inbound_http2_max_concurrent_streams setting" do
    setup do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "H2 Streams Test #{System.unique_integer()}"
        })
        |> Ash.create(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      {:ok, tenant: tenant}
    end

    test "defaults to global default when tenant has no custom setting", %{tenant: tenant} do
      value = Settings.get_pool_setting(tenant.id, :inbound_http2_max_concurrent_streams)
      global_default = Defaults.inbound_http2_max_concurrent_streams()

      assert value == global_default
      assert is_integer(value)
      assert value > 0
    end

    test "returns tenant-specific value when set", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 5
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      assert Settings.get_pool_setting(tenant.id, :inbound_http2_max_concurrent_streams) == 5
    end

    test "nil value falls back to global default", %{tenant: tenant} do
      # Set to 5 first
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 5
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)
      assert Settings.get_pool_setting(tenant.id, :inbound_http2_max_concurrent_streams) == 5

      # Set back to nil — should revert to default
      {:ok, reverted} =
        updated
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: nil
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, reverted)

      assert Settings.get_pool_setting(tenant.id, :inbound_http2_max_concurrent_streams) ==
               Defaults.inbound_http2_max_concurrent_streams()
    end

    test "included in get_pool_config map", %{tenant: tenant} do
      config = Settings.get_pool_config(tenant.id)

      assert Map.has_key?(config, :inbound_http2_max_concurrent_streams)

      assert config.inbound_http2_max_concurrent_streams ==
               Defaults.inbound_http2_max_concurrent_streams()
    end

    test "custom value included in get_pool_config map", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 42
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      config = Settings.get_pool_config(tenant.id)
      assert config.inbound_http2_max_concurrent_streams == 42
    end

    test "rejects values below minimum (1)", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 0
        })
        |> Ash.update(authorize?: false)

      assert match?({:error, _}, result)
    end

    test "rejects values above maximum (1000)", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 1001
        })
        |> Ash.update(authorize?: false)

      assert match?({:error, _}, result)
    end

    test "cached in SettingsCache after sync update", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 42
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      cached = SettingsCache.get_settings(tenant.id)
      assert cached.inbound_http2_max_concurrent_streams == 42
    end
  end
end
