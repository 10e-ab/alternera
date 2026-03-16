defmodule ReactiveProxy.Integration.RateLimiting.WebsocketRateLimitIntegrationTest do
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.RateLimiting.RateLimitManager

  @moduletag :integration

  describe "Scenario 4: WebSocket vs HTTP separate limits" do
    test "HTTP limited but WebSocket continues" do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "WS Separate Limits #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: 10,
            rate_limit_websocket_per_second: 50
          },
          authorize?: false
        )

      # Both start in recording mode
      assert RateLimitManager.get_mode(tenant.id, :http) == :recording
      assert RateLimitManager.get_mode(tenant.id, :websocket) == :recording

      # Set HTTP to passthrough mode (simulating rate limit exceeded)
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "10/second exceeded")

      # Verify HTTP is rate limited
      assert RateLimitManager.get_mode(tenant.id, :http) == :passthrough

      # WebSocket should still be in recording mode (independent)
      assert RateLimitManager.get_mode(tenant.id, :websocket) == :recording
    end

    test "WebSocket limited but HTTP continues" do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "HTTP Continues #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_second: 50,
            rate_limit_websocket_per_second: 5
          },
          authorize?: false
        )

      # Both start in recording mode
      assert RateLimitManager.get_mode(tenant.id, :http) == :recording
      assert RateLimitManager.get_mode(tenant.id, :websocket) == :recording

      # Set WebSocket to passthrough mode (simulating rate limit exceeded)
      RateLimitManager.set_mode(tenant.id, :websocket, :passthrough, "5/second exceeded")

      # WebSocket is limited
      assert RateLimitManager.get_mode(tenant.id, :websocket) == :passthrough

      # HTTP should still be recording (independent)
      assert RateLimitManager.get_mode(tenant.id, :http) == :recording
    end

    test "counters tracked independently using minute windows" do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Multi Window Test #{System.unique_integer([:positive])}",
            rate_limit_enabled: true,
            rate_limit_http_per_minute: 100,
            rate_limit_websocket_per_minute: 200
          },
          authorize?: false
        )

      # Increment HTTP counters (using minute windows for stability)
      for _ <- 1..5 do
        RateLimitManager.increment_counter(tenant.id, :http, :minute)
      end

      # Increment WebSocket counters
      for _ <- 1..3 do
        RateLimitManager.increment_counter(tenant.id, :websocket, :minute)
      end

      # Flush pending casts before reading counters
      :sys.get_state(RateLimitManager.server_name())

      # Verify counters are tracked independently
      assert RateLimitManager.get_counter(tenant.id, :http, :minute) == 5
      assert RateLimitManager.get_counter(tenant.id, :websocket, :minute) == 3

      # Setting one mode doesn't affect others
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "http limit exceeded")

      assert RateLimitManager.get_mode(tenant.id, :http) == :passthrough
      assert RateLimitManager.get_mode(tenant.id, :websocket) == :recording
    end
  end
end
