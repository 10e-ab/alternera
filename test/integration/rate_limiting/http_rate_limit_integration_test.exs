defmodule ReactiveProxy.Integration.RateLimiting.HttpRateLimitIntegrationTest do
  use ReactiveProxy.DataCase, async: false

  require Ash.Query

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.HttpExchange

  @moduletag :integration
  @proxy_port 8888

  setup do
    # Create tenant with rate limits
    {:ok, tenant} =
      Tenant.create(%{
        name: "HTTP Rate Limit Tenant #{System.unique_integer([:positive])}",
        rate_limit_enabled: true,
        rate_limit_http_per_second: 10,
        rate_limit_http_per_minute: 100,
        rate_limit_http_per_day: 1000
      })

    # Set tenant as current scope (assuming proxy uses this)
    # This will need to be adjusted based on how your proxy identifies tenants
    %{tenant: tenant}
  end

  describe "Scenario 1: Normal operation within limits" do
    @tag :skip
    test "records all requests when under limit", %{tenant: tenant} do
      # Get initial count
      initial_count = count_http_exchanges(tenant.id)

      # Send 50 requests (well below 10/sec limit if spread out)
      for i <- 1..50 do
        send_http_request("https://httpbin.dev/get?test=#{i}")
        Process.sleep(150)
      end

      # Wait for async recording
      Process.sleep(500)

      # All 50 should be recorded
      final_count = count_http_exchanges(tenant.id)
      assert final_count - initial_count == 50
    end
  end

  describe "Scenario 2: Threshold exceeded - automatic passthrough" do
    @tag :skip
    test "stops recording after threshold exceeded", %{tenant: tenant} do
      initial_count = count_http_exchanges(tenant.id)

      # Send 11 requests rapidly (exceeds 10/sec limit)
      for i <- 1..11 do
        send_http_request("https://httpbin.dev/get?rapid=#{i}")
      end

      # Wait for recording
      Process.sleep(500)

      # Only first 10 should be recorded
      final_count = count_http_exchanges(tenant.id)
      recorded = final_count - initial_count

      assert recorded <= 10, "Expected at most 10 recorded, got #{recorded}"
    end

    @tag :skip
    test "all requests are still proxied successfully", %{tenant: _tenant} do
      # Send 15 requests rapidly
      results =
        for i <- 1..15 do
          case send_http_request("https://httpbin.dev/status/200?test=#{i}") do
            {:ok, 200} -> :success
            _ -> :failure
          end
        end

      # All should be proxied successfully
      assert Enum.count(results, &(&1 == :success)) == 15
    end
  end

  describe "Scenario 3: Multiple time windows" do
    @tag :skip
    test "switches to passthrough when minute limit hit", %{tenant: tenant} do
      # Update tenant to have low minute limit
      {:ok, _tenant} =
        Tenant.update(tenant, %{
          rate_limit_http_per_second: 100,
          rate_limit_http_per_minute: 50
        })

      initial_count = count_http_exchanges(tenant.id)

      # Send 60 requests spread over 2 seconds (30/sec, well under per-second limit)
      for i <- 1..60 do
        send_http_request("https://httpbin.dev/get?batch=#{i}")

        if rem(i, 30) == 0 do
          Process.sleep(1000)
        end
      end

      Process.sleep(500)

      # Should record ~50, then stop due to minute limit
      final_count = count_http_exchanges(tenant.id)
      recorded = final_count - initial_count

      assert recorded >= 45 and recorded <= 55,
             "Expected ~50 recorded, got #{recorded}"
    end
  end

  # Helper functions
  defp send_http_request(url) do
    case :httpc.request(
           :get,
           {String.to_charlist(url), []},
           [proxy: {{~c"localhost", @proxy_port}}],
           []
         ) do
      {:ok, {{_, status, _}, _headers, _body}} -> {:ok, status}
      {:error, reason} -> {:error, reason}
    end
  end

  defp count_http_exchanges(tenant_id) do
    HttpExchange
    |> Ash.Query.filter(tenant_id: tenant_id)
    |> Ash.read!()
    |> Enum.count()
  end
end
