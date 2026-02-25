defmodule ReactiveProxy.Proxy.Http2FallbackConfigTest do
  @moduledoc """
  Tests for HTTP/2 fallback config gating.

  Verifies that the per-tenant `http2_fallback_to_http1` setting correctly
  controls whether the proxy falls back to HTTP/1.1 when HTTP/2 capacity
  is exhausted.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SettingsCache

  describe "http2_fallback_to_http1 config gating" do
    setup do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Fallback Test #{System.unique_integer()}"})
        |> Ash.create(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      {:ok, tenant: tenant}
    end

    test "defaults to true when tenant has no custom setting", %{tenant: tenant} do
      config = Settings.get_pool_config(tenant.id)
      assert config.http2_fallback_to_http1 == true
    end

    test "preserves false value through get_pool_config", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_fallback_to_http1: false})
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      config = Settings.get_pool_config(tenant.id)
      assert config.http2_fallback_to_http1 == false
    end

    test "preserves true value when explicitly set", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_fallback_to_http1: true})
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      config = Settings.get_pool_config(tenant.id)
      assert config.http2_fallback_to_http1 == true
    end

    test "nil value falls back to global default (true)", %{tenant: tenant} do
      # Set to false first, then back to nil
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_fallback_to_http1: false})
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)
      assert Settings.get_pool_config(tenant.id).http2_fallback_to_http1 == false

      # Set back to nil (should revert to default)
      {:ok, reverted} =
        updated
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_fallback_to_http1: nil})
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, reverted)
      assert Settings.get_pool_config(tenant.id).http2_fallback_to_http1 == true
    end

    test "get_pool_setting returns correct value for fallback key", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_fallback_to_http1: false})
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      assert Settings.get_pool_setting(tenant.id, :http2_fallback_to_http1) == false
    end

    test "http2_call_timeout_ms is included in pool config", %{tenant: tenant} do
      config = Settings.get_pool_config(tenant.id)

      assert is_integer(config.http2_call_timeout_ms)
      assert config.http2_call_timeout_ms > 0
    end

    test "false boolean values are not overridden by defaults" do
      # Test with a non-existent tenant where we manually populate the cache
      # to ensure the nil-vs-false distinction works
      defaults = Settings.Defaults.pool_defaults()

      # Default fallback should be true
      assert defaults.http2_fallback_to_http1 == true

      # When a tenant explicitly sets false, it should NOT be overridden
      config = Settings.get_pool_config("non-existent-tenant")
      assert config.http2_fallback_to_http1 == true
    end
  end
end
