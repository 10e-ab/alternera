defmodule ReactiveProxy.RateLimiting.TenantRateLimitSettingsContractTest do
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant

  describe "Tenant.create/1 with rate limit fields" do
    test "accepts all rate limit fields" do
      {:ok, tenant} =
        Tenant.create(%{
          name: "Full Limits Tenant #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_second: 100,
          rate_limit_http_per_minute: 1000,
          rate_limit_http_per_hour: 10_000,
          rate_limit_http_per_day: 100_000,
          rate_limit_http_per_week: 500_000,
          rate_limit_http_per_month: 2_000_000
        })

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
        Tenant.create(%{
          name: "Separate Limits Tenant #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_second: 10,
          rate_limit_websocket_per_second: 50
        })

      assert tenant.rate_limit_http_per_second == 10
      assert tenant.rate_limit_websocket_per_second == 50
    end

    test "defaults rate_limit_enabled to false" do
      {:ok, tenant} =
        Tenant.create(%{
          name: "Default Tenant #{System.unique_integer([:positive])}"
        })

      assert tenant.rate_limit_enabled == false
    end

    test "accepts persistence configuration" do
      {:ok, tenant} =
        Tenant.create(%{
          name: "Persistence Tenant #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_day: 10_000,
          rate_limit_persist_second: false,
          rate_limit_persist_minute: false,
          rate_limit_persist_hour: true,
          rate_limit_persist_day: true,
          rate_limit_persist_week: true,
          rate_limit_persist_month: true
        })

      assert tenant.rate_limit_persist_second == false
      assert tenant.rate_limit_persist_minute == false
      assert tenant.rate_limit_persist_hour == true
      assert tenant.rate_limit_persist_day == true
    end
  end

  describe "Tenant.update/2 with rate limit fields" do
    setup do
      {:ok, tenant} =
        Tenant.create(%{
          name: "Update Test Tenant #{System.unique_integer([:positive])}",
          rate_limit_enabled: false
        })

      %{tenant: tenant}
    end

    test "can enable rate limiting with limits", %{tenant: tenant} do
      {:ok, updated} =
        Tenant.update(tenant, %{
          rate_limit_enabled: true,
          rate_limit_http_per_second: 50
        })

      assert updated.rate_limit_enabled == true
      assert updated.rate_limit_http_per_second == 50
    end

    test "can update individual limit values", %{tenant: tenant} do
      {:ok, tenant} =
        Tenant.update(tenant, %{
          rate_limit_enabled: true,
          rate_limit_http_per_second: 10
        })

      {:ok, updated} =
        Tenant.update(tenant, %{
          rate_limit_http_per_second: 20
        })

      assert updated.rate_limit_http_per_second == 20
    end

    test "can disable rate limiting", %{tenant: tenant} do
      {:ok, tenant} =
        Tenant.update(tenant, %{
          rate_limit_enabled: true,
          rate_limit_http_per_second: 10
        })

      {:ok, updated} = Tenant.update(tenant, %{rate_limit_enabled: false})

      assert updated.rate_limit_enabled == false
    end
  end

  describe "validation rules" do
    test "requires at least one limit when enabled=true" do
      result =
        Tenant.create(%{
          name: "No Limits Tenant #{System.unique_integer([:positive])}",
          rate_limit_enabled: true
          # No limits specified
        })

      # Should require at least one limit
      assert {:error, %Ash.Error.Invalid{}} = result
    end

    test "prevents negative limits" do
      result =
        Tenant.create(%{
          name: "Negative Limit Tenant #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_second: -10
        })

      assert {:error, %Ash.Error.Invalid{}} = result
    end

    test "allows null limits (disabled for that window)" do
      {:ok, tenant} =
        Tenant.create(%{
          name: "Partial Limits Tenant #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_second: 10,
          rate_limit_http_per_minute: nil
        })

      assert tenant.rate_limit_http_per_second == 10
      assert tenant.rate_limit_http_per_minute == nil
    end
  end
end
