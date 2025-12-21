defmodule ReactiveProxy.RateLimiting.RateLimitCheckerContractTest do
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.RateLimiting.RateLimitChecker

  describe "check_http_limit/1 - contract validation" do
    setup do
      # Create tenant with rate limits enabled
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Test Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: 10,
            rate_limit_http_per_minute: 100
          },
          authorize?: false
        )

      # Update settings cache with new tenant
      ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
      :sys.get_state(ReactiveProxy.SettingsCache)

      %{tenant: tenant}
    end

    test "returns {:ok, :record} when under limit", %{tenant: tenant} do
      # Should allow recording when under limit
      assert {:ok, :record} = RateLimitChecker.check_http_limit(tenant.id)
    end

    test "returns {:error, :rate_limited, reason} when exceeded", %{tenant: tenant} do
      # Exceed the per-second limit (10 requests)
      for _ <- 1..10 do
        assert {:ok, :record} = RateLimitChecker.check_http_limit(tenant.id)
      end

      # Synchronize - wait for cast to complete
      :sys.get_state(ReactiveProxy.RateLimiting.RateLimitManager)

      # 11th request should be rate limited
      assert {:error, :rate_limited, reason} = RateLimitChecker.check_http_limit(tenant.id)
      assert is_binary(reason)
      assert reason =~ "second"
    end

    test "respects minute window independently from second window", %{tenant: tenant} do
      # Fill up per-second limit slowly (spread over 2 seconds)
      for _ <- 1..10 do
        assert {:ok, :record} = RateLimitChecker.check_http_limit(tenant.id)
      end

      # Wait for second window to reset
      Process.sleep(1100)

      # Should be able to record again in new second window
      assert {:ok, :record} = RateLimitChecker.check_http_limit(tenant.id)
    end

    test "returns {:ok, :record} when rate limits disabled", %{tenant: tenant} do
      # Disable rate limiting
      {:ok, tenant} = Tenant.update(tenant, %{rate_limit_enabled: false}, authorize?: false)

      # Update settings cache with new tenant
      ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
      :sys.get_state(ReactiveProxy.SettingsCache)

      # Should always allow recording
      for _ <- 1..20 do
        assert {:ok, :record} = RateLimitChecker.check_http_limit(tenant.id)
      end
    end
  end

  describe "check_websocket_limit/1 - contract validation" do
    setup do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "WS Test Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_websocket_per_second: 20,
            rate_limit_websocket_per_minute: 200
          },
          authorize?: false
        )

      # Update settings cache with new tenant
      ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
      :sys.get_state(ReactiveProxy.SettingsCache)

      %{tenant: tenant}
    end

    test "tracks separately from HTTP limits", %{tenant: tenant} do
      # WebSocket limit is 20/sec, should allow all
      for _ <- 1..20 do
        assert {:ok, :record} = RateLimitChecker.check_websocket_limit(tenant.id)
      end

      # Synchronize - wait for cast to complete
      :sys.get_state(ReactiveProxy.RateLimiting.RateLimitManager)

      # 21st should be rate limited
      assert {:error, :rate_limited, _reason} =
               RateLimitChecker.check_websocket_limit(tenant.id)
    end

    test "returns {:ok, :record} when under limit", %{tenant: tenant} do
      assert {:ok, :record} = RateLimitChecker.check_websocket_limit(tenant.id)
    end
  end

  describe "get_current_stats/2 - contract validation" do
    setup do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Stats Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: 10,
            rate_limit_http_per_minute: 100,
            rate_limit_http_per_day: 1000
          },
          authorize?: false
        )

      # Update settings cache with new tenant
      ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
      :sys.get_state(ReactiveProxy.SettingsCache)

      %{tenant: tenant}
    end

    test "returns counter values for all configured windows", %{tenant: tenant} do
      # Make 5 requests
      for _ <- 1..5 do
        RateLimitChecker.check_http_limit(tenant.id)
      end

      # Synchronize - wait for cast to complete
      :sys.get_state(ReactiveProxy.RateLimiting.RateLimitManager)

      stats = RateLimitChecker.get_current_stats(tenant.id, :http)

      assert is_map(stats)
      assert stats.second.count == 5
      assert stats.second.threshold == 10
      assert stats.minute.count == 5
      assert stats.minute.threshold == 100
      assert stats.day.count == 5
      assert stats.day.threshold == 1000
    end

    test "returns empty stats when rate limiting disabled", %{tenant: tenant} do
      {:ok, updated_tenant} =
        Tenant.update(tenant, %{rate_limit_enabled: false}, authorize?: false)

      # Update settings cache with new tenant
      ReactiveProxy.SettingsCache.update_tenant_settings(updated_tenant.id, updated_tenant)
      :sys.get_state(ReactiveProxy.SettingsCache)

      stats = RateLimitChecker.get_current_stats(updated_tenant.id, :http)

      assert stats == %{}
    end
  end
end
