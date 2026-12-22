defmodule Alternera.RateLimiting.RateLimitCheckerContractTest do
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.Tenant
  alias Alternera.RateLimiting.{RateLimitChecker, RateLimitManager}

  describe "check_http_limit/1 - contract validation" do
    setup do
      # Get the current server name (will be the test instance for async tests)
      server = RateLimitManager.server_name()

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

      # Update settings cache with new tenant (synchronously)
      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      %{tenant: tenant, server: server}
    end

    test "returns {:ok, :record} when under limit", %{tenant: tenant} do
      # Should allow recording when under limit
      assert {:ok, :record} = RateLimitChecker.check_http_limit(tenant.id)
    end

    test "returns {:error, :rate_limited, reason} when exceeded", %{
      tenant: tenant,
      server: server
    } do
      # Exceed the per-second limit (10 requests) within one second.
      top_of_a_fresh_second()

      for _ <- 1..10 do
        assert {:ok, :record} = RateLimitChecker.check_http_limit(tenant.id)
      end

      # Synchronize - wait for cast to complete
      :sys.get_state(server)

      # 11th request should be rate limited
      assert {:error, :rate_limited, reason} = RateLimitChecker.check_http_limit(tenant.id)
      assert is_binary(reason)
      assert reason =~ "second"
    end

    test "respects minute window independently from second window", %{
      tenant: tenant,
      server: server
    } do
      # Fill up per-second limit
      for _ <- 1..10 do
        assert {:ok, :record} = RateLimitChecker.check_http_limit(tenant.id)
      end

      # Synchronize to ensure all increments are processed
      :sys.get_state(server)

      # Expire counters immediately and trigger reset check
      RateLimitManager.expire_counters_for_test(tenant.id)
      send(server, :check_window_resets)
      :sys.get_state(server)

      # Should be able to record again in new second window
      assert {:ok, :record} = RateLimitChecker.check_http_limit(tenant.id)
    end

    test "returns {:ok, :record} when rate limits disabled", %{tenant: tenant} do
      # Disable rate limiting
      {:ok, tenant} = Tenant.update(tenant, %{rate_limit_enabled: false}, authorize?: false)

      # Update settings cache with new tenant (synchronously)
      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      # Should always allow recording
      for _ <- 1..20 do
        assert {:ok, :record} = RateLimitChecker.check_http_limit(tenant.id)
      end
    end
  end

  describe "check_websocket_limit/1 - contract validation" do
    setup do
      # Get the current server name (will be the test instance for async tests)
      server = RateLimitManager.server_name()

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

      # Update settings cache with new tenant (synchronously)
      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      %{tenant: tenant, server: server}
    end

    test "tracks separately from HTTP limits", %{tenant: tenant, server: server} do
      # WebSocket limit is 20/sec, should allow all within one second.
      top_of_a_fresh_second()

      for _ <- 1..20 do
        assert {:ok, :record} = RateLimitChecker.check_websocket_limit(tenant.id)
      end

      # Synchronize - wait for cast to complete
      :sys.get_state(server)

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
      # Get the current server name (will be the test instance for async tests)
      server = RateLimitManager.server_name()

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

      # Update settings cache with new tenant (synchronously)
      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      %{tenant: tenant, server: server}
    end

    test "returns counter values for all configured windows", %{tenant: tenant, server: server} do
      top_of_a_fresh_second()

      # Make 5 requests (all within the same second)
      for _ <- 1..5 do
        RateLimitChecker.check_http_limit(tenant.id)
      end

      # Synchronize - wait for cast to complete
      :sys.get_state(server)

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

      # Update settings cache with new tenant (synchronously)
      Alternera.SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

      stats = RateLimitChecker.get_current_stats(updated_tenant.id, :http)

      assert stats == %{}
    end
  end

  # The per-second window is a wall-clock second, so a burst that must stay
  # in one window starts at the top of a fresh second. Guarding only the last
  # 100ms of a second was not enough under a loaded suite: the window rolled
  # over mid-burst (the counter came back 4, the 11th request went through).
  defp top_of_a_fresh_second do
    ms_into_second = rem(System.system_time(:millisecond), 1000)
    Process.sleep(1000 - ms_into_second + 5)
  end
end
