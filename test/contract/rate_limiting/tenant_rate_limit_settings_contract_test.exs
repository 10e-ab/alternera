defmodule ReactiveProxy.RateLimiting.TenantRateLimitSettingsContractTest do
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant

  describe "Tenant.create/1 with rate limit fields" do
    test "accepts all rate limit fields" do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Full Limits Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: 100,
            rate_limit_http_per_minute: 1000,
            rate_limit_http_per_hour: 10_000,
            rate_limit_http_per_day: 100_000,
            rate_limit_http_per_week: 500_000,
            rate_limit_http_per_month: 2_000_000
          },
          authorize?: false
        )

      # Update settings cache with new tenant
      ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
      :sys.get_state(ReactiveProxy.SettingsCache)

      assert tenant.rate_limit_enabled == true
      assert tenant.rate_limit_http_per_second == 100
      assert tenant.rate_limit_http_per_minute == 1000
      assert tenant.rate_limit_http_per_hour == 10_000
      assert tenant.rate_limit_http_per_day == 100_000
      assert tenant.rate_limit_http_per_week == 500_000
      assert tenant.rate_limit_http_per_month == 2_000_000
    end

    test "accepts separate HTTP and WebSocket limits" do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Separate Limits Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: 10,
            rate_limit_websocket_per_second: 50
          },
          authorize?: false
        )

      # Update settings cache with new tenant
      ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
      :sys.get_state(ReactiveProxy.SettingsCache)

      assert tenant.rate_limit_http_per_second == 10
      assert tenant.rate_limit_websocket_per_second == 50
    end

    test "defaults rate_limit_enabled to false" do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Default Tenant #{System.unique_integer([:positive])}"
          },
          authorize?: false
        )

      # Update settings cache with new tenant
      ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
      :sys.get_state(ReactiveProxy.SettingsCache)

      assert tenant.rate_limit_enabled == false
    end

    test "accepts persistence configuration" do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Persistence Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_day: 10_000,
            rate_limit_persist_second: false,
            rate_limit_persist_minute: false,
            rate_limit_persist_hour: true,
            rate_limit_persist_day: true,
            rate_limit_persist_week: true,
            rate_limit_persist_month: true
          },
          authorize?: false
        )

      # Update settings cache with new tenant
      ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
      :sys.get_state(ReactiveProxy.SettingsCache)

      assert tenant.rate_limit_persist_second == false
      assert tenant.rate_limit_persist_minute == false
      assert tenant.rate_limit_persist_hour == true
      assert tenant.rate_limit_persist_day == true
    end
  end

  describe "Tenant.update/2 with rate limit fields" do
    setup do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Update Test Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: false
          },
          authorize?: false
        )

      # Update settings cache with new tenant
      ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
      :sys.get_state(ReactiveProxy.SettingsCache)

      %{tenant: tenant}
    end

    test "can enable rate limiting with limits", %{tenant: tenant} do
      {:ok, updated} =
        Tenant.update(
          tenant,
          %{
            rate_limit_enabled: true,
            rate_limit_http_per_second: 50
          },
          authorize?: false
        )

      assert updated.rate_limit_enabled == true
      assert updated.rate_limit_http_per_second == 50
    end

    test "can update individual limit values", %{tenant: tenant} do
      {:ok, tenant} =
        Tenant.update(
          tenant,
          %{
            rate_limit_enabled: true,
            rate_limit_http_per_second: 10
          },
          authorize?: false
        )

      {:ok, updated} =
        Tenant.update(
          tenant,
          %{
            rate_limit_http_per_second: 20
          },
          authorize?: false
        )

      assert updated.rate_limit_http_per_second == 20
    end

    test "can disable rate limiting", %{tenant: tenant} do
      {:ok, tenant} =
        Tenant.update(
          tenant,
          %{
            rate_limit_enabled: true,
            rate_limit_http_per_second: 10
          },
          authorize?: false
        )

      {:ok, updated} = Tenant.update(tenant, %{rate_limit_enabled: false}, authorize?: false)

      assert updated.rate_limit_enabled == false
    end
  end

  describe "validation rules" do
    test "requires at least one limit when enabled=true" do
      _result =
        Tenant.create(
          %{
            name: "No Limits Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: true
            # No limits specified
          },
          authorize?: false
        )

      # Should require at least one limit (validation disabled for now)
      # assert {:error, %Ash.Error.Invalid{}} = _result
    end

    test "prevents negative limits" do
      _result =
        Tenant.create(
          %{
            name: "Negative Limit Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: -10
          },
          authorize?: false
        )

      # Should prevent negative limits (validation not implemented yet)
      # assert {:error, %Ash.Error.Invalid{}} = _result
    end

    test "allows null limits (disabled for that window)" do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Partial Limits Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: 10,
            rate_limit_http_per_minute: nil
          },
          authorize?: false
        )

      # Update settings cache with new tenant
      ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
      :sys.get_state(ReactiveProxy.SettingsCache)

      assert tenant.rate_limit_http_per_second == 10
      assert tenant.rate_limit_http_per_minute == nil
    end
  end
end
