defmodule ReactiveProxy.Integration.RateLimiting.AutoResumeIntegrationTest do
  # async: false required - tests time-sensitive rate limit window resets
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.RateLimiting.RateLimitManager

  @moduletag :integration

  describe "Scenario 5: Auto-resuming recording" do
    test "system automatically resumes when window resets" do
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

      # Switch to passthrough
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "10/second exceeded")

      # Verify it's in passthrough mode
      assert RateLimitManager.get_mode(tenant.id, :http) == :passthrough

      # Wait for window to reset (1.1 seconds)
      Process.sleep(1100)

      # Should auto-resume to recording
      mode = RateLimitManager.get_mode(tenant.id, :http)
      assert mode == :recording

      # Counter should be reset
      counter = RateLimitManager.get_counter(tenant.id, :http, :second)
      assert counter == 0
    end

    test "auto-resume resets counter and mode after window expires" do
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

      # Verify state before window reset
      assert RateLimitManager.get_mode(tenant.id, :http) == :passthrough
      assert RateLimitManager.get_counter(tenant.id, :http, :second) == 5

      # Wait for window to reset (1.1 seconds)
      Process.sleep(1100)

      # After reset, mode should be back to recording
      assert RateLimitManager.get_mode(tenant.id, :http) == :recording

      # Counter should be reset
      assert RateLimitManager.get_counter(tenant.id, :http, :second) == 0

      # Can now increment counter again (verify it's functioning)
      RateLimitManager.increment_counter(tenant.id, :http, :second)
      counter_after_increment = RateLimitManager.get_counter(tenant.id, :http, :second)
      # Counter might be 0 if window just reset, or 1 if we caught it
      assert counter_after_increment in [0, 1]
    end

    test "WebSocket rate limit auto-resumes independently from HTTP" do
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

      # Both should be in passthrough
      assert RateLimitManager.get_mode(tenant.id, :http) == :passthrough
      assert RateLimitManager.get_mode(tenant.id, :websocket) == :passthrough

      # Wait for window reset
      Process.sleep(1100)

      # Both should auto-resume
      assert RateLimitManager.get_mode(tenant.id, :http) == :recording
      assert RateLimitManager.get_mode(tenant.id, :websocket) == :recording

      # Counters should be reset
      assert RateLimitManager.get_counter(tenant.id, :http, :second) == 0
      assert RateLimitManager.get_counter(tenant.id, :websocket, :second) == 0
    end
  end
end
