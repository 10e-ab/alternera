defmodule AlterneraProxy.RateLimiting.RateLimitManagerResetTenantTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.RateLimiting.RateLimitManager

  setup do
    server = RateLimitManager.server_name()

    {:ok, tenant} =
      Tenant.create(
        %{
          name: "Reset Test Tenant #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_second: 100,
          rate_limit_http_per_minute: 1000
        },
        authorize?: false
      )

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    %{tenant: tenant, server: server}
  end

  describe "reset_tenant_counters/1" do
    test "clears all counters for tenant", %{tenant: tenant, server: server} do
      # Increment some counters
      RateLimitManager.increment_counter(tenant.id, :http, :second)
      RateLimitManager.increment_counter(tenant.id, :http, :minute)
      RateLimitManager.increment_counter(tenant.id, :websocket, :second)
      :sys.get_state(server)

      # Verify counters exist
      assert RateLimitManager.get_counter(tenant.id, :http, :second) == 1
      assert RateLimitManager.get_counter(tenant.id, :http, :minute) == 1
      assert RateLimitManager.get_counter(tenant.id, :websocket, :second) == 1

      # Reset counters
      :ok = RateLimitManager.reset_tenant_counters(tenant.id)

      # All counters should be 0
      assert RateLimitManager.get_counter(tenant.id, :http, :second) == 0
      assert RateLimitManager.get_counter(tenant.id, :http, :minute) == 0
      assert RateLimitManager.get_counter(tenant.id, :websocket, :second) == 0
    end

    test "preserves mode state", %{tenant: tenant, server: server} do
      # Increment counters and set mode
      RateLimitManager.increment_counter(tenant.id, :http, :second)
      :sys.get_state(server)
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "test limit")

      # Reset counters only
      :ok = RateLimitManager.reset_tenant_counters(tenant.id)

      # Mode should still be passthrough
      assert RateLimitManager.get_mode(tenant.id, :http) == :passthrough
    end

    test "does not affect other tenants", %{tenant: tenant, server: server} do
      # Create another tenant
      {:ok, other_tenant} =
        Tenant.create(
          %{
            name: "Other Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: 100
          },
          authorize?: false
        )

      AlterneraProxy.SettingsCache.update_tenant_settings_sync(other_tenant.id, other_tenant)

      # Increment counters for both
      # Use :minute window (not :second) to avoid flaky expiration on slow CI runners
      RateLimitManager.increment_counter(tenant.id, :http, :minute)
      RateLimitManager.increment_counter(other_tenant.id, :http, :minute)
      :sys.get_state(server)

      # Reset only first tenant
      :ok = RateLimitManager.reset_tenant_counters(tenant.id)

      # First tenant counters reset
      assert RateLimitManager.get_counter(tenant.id, :http, :minute) == 0

      # Other tenant counters preserved
      assert RateLimitManager.get_counter(other_tenant.id, :http, :minute) == 1
    end
  end

  describe "reset_tenant_all/1" do
    test "clears counters and resets mode to recording", %{tenant: tenant, server: server} do
      # Set up counters and passthrough mode
      # Use :minute window (not :second) to avoid flaky expiration on slow CI runners
      RateLimitManager.increment_counter(tenant.id, :http, :minute)
      :sys.get_state(server)
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "test limit")
      RateLimitManager.set_mode(tenant.id, :websocket, :passthrough, "ws limit")

      # Verify state
      assert RateLimitManager.get_counter(tenant.id, :http, :minute) == 1
      assert RateLimitManager.get_mode(tenant.id, :http) == :passthrough
      assert RateLimitManager.get_mode(tenant.id, :websocket) == :passthrough

      # Full reset
      :ok = RateLimitManager.reset_tenant_all(tenant.id)

      # Counters reset
      assert RateLimitManager.get_counter(tenant.id, :http, :minute) == 0

      # Modes reset to recording
      assert RateLimitManager.get_mode(tenant.id, :http) == :recording
      assert RateLimitManager.get_mode(tenant.id, :websocket) == :recording
    end

    test "handles tenant with no existing state", %{tenant: _tenant} do
      # Should not raise for tenant with no counters/modes
      new_tenant_id = Ecto.UUID.generate()
      :ok = RateLimitManager.reset_tenant_all(new_tenant_id)
    end
  end
end
