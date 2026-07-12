defmodule ReactiveProxy.Integration.RateLimiting.AutoResumeIntegrationTest do
  # RateLimitManager resolves its server + ETS tables from the caller's process
  # dictionary, which DataCase's async setup isolates per test — so async is safe.
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.RateLimiting.RateLimitManager

  @moduletag :integration

  describe "Scenario 5: Auto-resuming recording" do
    test "system automatically resumes when window resets" do
      server = RateLimitManager.server_name()

      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Auto Resume Tenant #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: 10
          },
          authorize?: false
        )

      # Fill up counter
      for _ <- 1..10 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      # Flush pending casts before switching mode
      :sys.get_state(server)

      # Switch to passthrough
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "10/second exceeded")

      # Verify it's in passthrough mode
      assert RateLimitManager.get_mode(tenant.id, :http) == :passthrough

      # Expire counters immediately and trigger reset check
      RateLimitManager.expire_counters_for_test(tenant.id)
      send(server, :check_window_resets)
      :sys.get_state(server)

      # Should auto-resume to recording
      mode = RateLimitManager.get_mode(tenant.id, :http)
      assert mode == :recording

      # Counter should be reset
      counter = RateLimitManager.get_counter(tenant.id, :http, :second)
      assert counter == 0
    end

    test "auto-resume resets counter and mode after window expires" do
      server = RateLimitManager.server_name()

      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Auto Resume Counter Test #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: 5
          },
          authorize?: false
        )

      # Fill up counter to exceed limit
      for _ <- 1..5 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      # Manually set to passthrough (simulating rate limit trigger)
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "5/second exceeded")

      # Flush pending casts
      :sys.get_state(server)

      # Verify state before window reset
      assert RateLimitManager.get_mode(tenant.id, :http) == :passthrough
      assert RateLimitManager.get_counter(tenant.id, :http, :second) == 5

      # Expire counters immediately and trigger reset check
      RateLimitManager.expire_counters_for_test(tenant.id)
      send(server, :check_window_resets)
      :sys.get_state(server)

      # After reset, mode should be back to recording
      assert RateLimitManager.get_mode(tenant.id, :http) == :recording

      # Counter should be reset
      assert RateLimitManager.get_counter(tenant.id, :http, :second) == 0

      # Can now increment counter again (verify it's functioning)
      RateLimitManager.increment_counter(tenant.id, :http, :second)
      :sys.get_state(server)
      assert RateLimitManager.get_counter(tenant.id, :http, :second) == 1
    end

    test "WebSocket rate limit auto-resumes independently from HTTP" do
      server = RateLimitManager.server_name()

      {:ok, tenant} =
        Tenant.create(
          %{
            name: "WS Auto Resume Test #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: 10,
            rate_limit_websocket_per_second: 5
          },
          authorize?: false
        )

      # Exhaust HTTP limit
      for _ <- 1..10 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "10/second exceeded")

      # Exhaust WebSocket limit
      for _ <- 1..5 do
        RateLimitManager.increment_counter(tenant.id, :websocket, :second)
      end

      RateLimitManager.set_mode(tenant.id, :websocket, :passthrough, "5/second exceeded")

      # Flush pending casts
      :sys.get_state(server)

      # Both should be in passthrough
      assert RateLimitManager.get_mode(tenant.id, :http) == :passthrough
      assert RateLimitManager.get_mode(tenant.id, :websocket) == :passthrough

      # Expire counters immediately and trigger reset check
      RateLimitManager.expire_counters_for_test(tenant.id)
      send(server, :check_window_resets)
      :sys.get_state(server)

      # Both should auto-resume
      assert RateLimitManager.get_mode(tenant.id, :http) == :recording
      assert RateLimitManager.get_mode(tenant.id, :websocket) == :recording

      # Counters should be reset
      assert RateLimitManager.get_counter(tenant.id, :http, :second) == 0
      assert RateLimitManager.get_counter(tenant.id, :websocket, :second) == 0
    end
  end
end
