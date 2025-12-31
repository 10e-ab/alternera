defmodule ReactiveProxy.Integration.RateLimiting.MultiTenantIsolationIntegrationTest do
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.RateLimiting.RateLimitManager

  # These tests require the RateLimitManager GenServer to be running
  # Run with: MIX_ENV=test mix test --include requires_app
  @moduletag :requires_app

  describe "Scenario 6: Multi-tenant isolation" do
    test "one tenant's limit doesn't affect another tenant" do
      tenant_a =
        create_tenant(%{
          name: "Tenant A #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_day: 10
        })

      tenant_b =
        create_tenant(%{
          name: "Tenant B #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_day: 10_000
        })

      # Exceed Tenant A's limit
      for _ <- 1..11 do
        RateLimitManager.increment_counter(tenant_a.id, :http, :day)
      end

      RateLimitManager.set_mode(tenant_a.id, :http, :passthrough, "limit exceeded")

      # Verify Tenant A is in passthrough
      assert RateLimitManager.get_mode(tenant_a.id, :http) == :passthrough

      # Tenant B should still be recording
      assert RateLimitManager.get_mode(tenant_b.id, :http) == :recording

      # Tenant B can still increment counters
      RateLimitManager.increment_counter(tenant_b.id, :http, :day)
      counter_b = RateLimitManager.get_counter(tenant_b.id, :http, :day)
      assert counter_b == 1
    end

    test "counters are tracked independently per tenant" do
      tenant_a =
        create_tenant(%{
          name: "Counter Test A #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_second: 100
        })

      tenant_b =
        create_tenant(%{
          name: "Counter Test B #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_second: 100
        })

      # Increment different amounts for each tenant
      for _ <- 1..5 do
        RateLimitManager.increment_counter(tenant_a.id, :http, :second)
      end

      for _ <- 1..15 do
        RateLimitManager.increment_counter(tenant_b.id, :http, :second)
      end

      # Counters should be independent
      assert RateLimitManager.get_counter(tenant_a.id, :http, :second) == 5
      assert RateLimitManager.get_counter(tenant_b.id, :http, :second) == 15
    end
  end
end
