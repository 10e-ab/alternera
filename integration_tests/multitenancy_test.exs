defmodule ReactiveProxy.Integration.MultitenancyTest do
  @moduledoc """
  Integration tests for multi-tenant isolation.
  Verifies that data, settings, and authentication are properly
  isolated between different tenants.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :integration

  alias ReactiveProxy.Test.IntegrationTestHelper
  alias ReactiveProxy.DataMasker

  setup_all do
    # Start the resource tracker (handle already started)
    case IntegrationTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Start echo server (handle already started)
    case IntegrationTestHelper.start_echo_server() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, :already_started} -> :ok
    end

    # Verify services
    {proxy_running, _phoenix_running} = IntegrationTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for integration tests"
    end

    :ok
  end

  setup do
    # Clean tracked resources after each test
    on_exit(fn ->
      IntegrationTestHelper.cleanup_all_tracked_resources()
    end)

    :ok
  end

  describe "Tenant data isolation" do
    test "exchanges are isolated between tenants" do
      # Create two tenants
      tenant_a = IntegrationTestHelper.create_test_tenant("tenant_a")
      tenant_b = IntegrationTestHelper.create_test_tenant("tenant_b")

      # Create proxy users for each tenant
      %{credentials: auth_a} =
        IntegrationTestHelper.create_test_proxy_user(tenant_a,
          auth_mode: :basic,
          display_name: "Tenant A User"
        )

      %{credentials: auth_b} =
        IntegrationTestHelper.create_test_proxy_user(tenant_b,
          auth_mode: :basic,
          display_name: "Tenant B User"
        )

      # Make requests from both tenants
      response_a =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_a,
          headers: [{"X-Tenant", "A"}]
        )

      response_b =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_b,
          headers: [{"X-Tenant", "B"}]
        )

      assert response_a.status == 200
      assert response_b.status == 200

      # Verify exchanges are isolated
      Process.sleep(100)

      tenant_a_exchanges = IntegrationTestHelper.get_tenant_exchanges(tenant_a.id)
      tenant_b_exchanges = IntegrationTestHelper.get_tenant_exchanges(tenant_b.id)

      # Each tenant should only see their own exchange
      assert length(tenant_a_exchanges) == 1
      assert length(tenant_b_exchanges) == 1

      # Verify the correct data is in each tenant's exchanges
      assert hd(tenant_a_exchanges).request_headers["x-tenant"] == "A"
      assert hd(tenant_b_exchanges).request_headers["x-tenant"] == "B"

      # Verify display names are correct
      assert hd(tenant_a_exchanges).proxy_user_display_name == "Tenant A User"
      assert hd(tenant_b_exchanges).proxy_user_display_name == "Tenant B User"
    end

    test "proxy users cannot access other tenant's resources" do
      # Create two tenants
      tenant_a = IntegrationTestHelper.create_test_tenant("isolated_a")
      tenant_b = IntegrationTestHelper.create_test_tenant("isolated_b")

      # Create proxy user for tenant A only
      %{credentials: auth_a} =
        IntegrationTestHelper.create_test_proxy_user(tenant_a, auth_mode: :basic)

      # Create proxy user for tenant B
      %{proxy_user: user_b} =
        IntegrationTestHelper.create_test_proxy_user(tenant_b, auth_mode: :basic)

      # Make request with tenant A credentials
      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_a
        )

      assert response.status == 200

      Process.sleep(100)

      # Verify exchange is only in tenant A
      tenant_a_exchanges = IntegrationTestHelper.get_tenant_exchanges(tenant_a.id)
      tenant_b_exchanges = IntegrationTestHelper.get_tenant_exchanges(tenant_b.id)

      assert length(tenant_a_exchanges) == 1
      assert length(tenant_b_exchanges) == 0

      # Verify tenant B's proxy user was not used
      exchange = hd(tenant_a_exchanges)
      assert exchange.proxy_user_id != user_b.id
    end
  end

  describe "Tenant settings isolation" do
    test "masking settings are isolated between tenants" do
      # Create two tenants with different masking settings
      tenant_a = IntegrationTestHelper.create_test_tenant("settings_a")
      tenant_b = IntegrationTestHelper.create_test_tenant("settings_b")

      # Tenant A masks X-API-Key
      IntegrationTestHelper.update_test_tenant_settings(tenant_a, %{
        mask_headers: ["x-api-key"],
        mask_query_params: [],
        mask_body_patterns: []
      })

      # Tenant B masks X-Secret instead
      IntegrationTestHelper.update_test_tenant_settings(tenant_b, %{
        mask_headers: ["x-secret"],
        mask_query_params: [],
        mask_body_patterns: []
      })

      # Create proxy users
      %{credentials: auth_a} =
        IntegrationTestHelper.create_test_proxy_user(tenant_a, auth_mode: :basic)

      %{credentials: auth_b} =
        IntegrationTestHelper.create_test_proxy_user(tenant_b, auth_mode: :basic)

      # Make requests with both sensitive headers
      headers = [
        {"X-API-Key", "api_key_value"},
        {"X-Secret", "secret_value"}
      ]

      response_a =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_a,
          headers: headers
        )

      response_b =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_b,
          headers: headers
        )

      assert response_a.status == 200
      assert response_b.status == 200

      Process.sleep(100)

      # Get exchanges
      exchange_a = IntegrationTestHelper.get_latest_exchange(tenant_a.id)
      exchange_b = IntegrationTestHelper.get_latest_exchange(tenant_b.id)

      # Apply tenant-specific masking
      masked_a = DataMasker.mask_headers(exchange_a.request_headers, tenant_a.id)
      masked_b = DataMasker.mask_headers(exchange_b.request_headers, tenant_b.id)

      # Tenant A should mask X-API-Key but not X-Secret
      assert masked_a["x-api-key"] == "**********"
      assert masked_a["x-secret"] == "secret_value"

      # Tenant B should mask X-Secret but not X-API-Key
      assert masked_b["x-api-key"] == "api_key_value"
      assert masked_b["x-secret"] == "**********"
    end

    test "redaction settings are isolated between tenants" do
      # Create two tenants
      tenant_enabled = IntegrationTestHelper.create_test_tenant("redact_enabled")
      tenant_disabled = IntegrationTestHelper.create_test_tenant("redact_disabled")

      # Enable redaction for first tenant only
      IntegrationTestHelper.update_test_tenant_settings(tenant_enabled, %{
        redaction_enabled: true,
        redact_headers: ["x-secret"],
        redact_query_params: [],
        redact_body_patterns: []
      })

      IntegrationTestHelper.update_test_tenant_settings(tenant_disabled, %{
        redaction_enabled: false,
        # Same config but disabled
        redact_headers: ["x-secret"],
        redact_query_params: [],
        redact_body_patterns: []
      })

      # Create proxy users
      %{credentials: auth_enabled} =
        IntegrationTestHelper.create_test_proxy_user(tenant_enabled, auth_mode: :basic)

      %{credentials: auth_disabled} =
        IntegrationTestHelper.create_test_proxy_user(tenant_disabled, auth_mode: :basic)

      # Make requests with sensitive header
      headers = [{"X-Secret", "sensitive_data"}]

      response_enabled =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_enabled,
          headers: headers
        )

      response_disabled =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_disabled,
          headers: headers
        )

      assert response_enabled.status == 200
      assert response_disabled.status == 200

      Process.sleep(200)

      # Get exchanges
      exchange_enabled = IntegrationTestHelper.get_latest_exchange(tenant_enabled.id)
      exchange_disabled = IntegrationTestHelper.get_latest_exchange(tenant_disabled.id)

      # First tenant should have redacted data
      assert exchange_enabled.request_headers["x-secret"] == "[REDACTED]"

      # Second tenant should have original data
      assert exchange_disabled.request_headers["x-secret"] == "sensitive_data"
    end
  end

  describe "Proxy user isolation" do
    test "proxy users with same username in different tenants are isolated" do
      # This shouldn't happen normally, but test isolation anyway
      tenant_a = IntegrationTestHelper.create_test_tenant("user_iso_a")
      tenant_b = IntegrationTestHelper.create_test_tenant("user_iso_b")

      # Create proxy users (they'll have different usernames automatically)
      %{proxy_user: user_a, credentials: auth_a} =
        IntegrationTestHelper.create_test_proxy_user(tenant_a,
          auth_mode: :basic,
          display_name: "User A"
        )

      %{proxy_user: user_b} =
        IntegrationTestHelper.create_test_proxy_user(tenant_b,
          auth_mode: :basic,
          display_name: "User B"
        )

      # User A's credentials should only work for tenant A
      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_a
        )

      assert response.status == 200

      Process.sleep(100)

      # Verify the exchange is associated with the correct tenant and user
      exchange = IntegrationTestHelper.get_latest_exchange(tenant_a.id)
      assert exchange.tenant_id == tenant_a.id
      assert exchange.proxy_user_id == user_a.id
      assert exchange.proxy_user_display_name == "User A"

      # Tenant B should have no exchanges
      tenant_b_exchanges = IntegrationTestHelper.get_tenant_exchanges(tenant_b.id)
      assert length(tenant_b_exchanges) == 0
    end

    test "IP addresses are isolated between tenants" do
      tenant_a = IntegrationTestHelper.create_test_tenant("ip_iso_a")
      tenant_b = IntegrationTestHelper.create_test_tenant("ip_iso_b")

      # Create IP-auth proxy users for both tenants
      %{proxy_user: user_a} =
        IntegrationTestHelper.create_test_proxy_user(tenant_a,
          auth_mode: :ip,
          display_name: "Tenant A IP User"
        )

      %{proxy_user: user_b} =
        IntegrationTestHelper.create_test_proxy_user(tenant_b,
          auth_mode: :ip,
          display_name: "Tenant B IP User"
        )

      # Add same IP to both tenants (this is valid - different tenants can authorize same IP)
      IntegrationTestHelper.add_test_ip_address(user_a, "127.0.0.1")
      IntegrationTestHelper.add_test_ip_address(user_b, "127.0.0.1")

      # Clear auth cache to ensure IPs are loaded
      ReactiveProxy.Proxy.Authenticator.clear_cache()
      Process.sleep(100)

      # Make request from the IP
      response = IntegrationTestHelper.make_proxy_request(to: "http://localhost:9999/echo")

      assert response.status == 200

      Process.sleep(100)

      # The request should be associated with one of the tenants
      # (implementation may choose which one, but it should be consistent)
      all_exchanges = []
      exchange_a = IntegrationTestHelper.get_latest_exchange(tenant_a.id)
      exchange_b = IntegrationTestHelper.get_latest_exchange(tenant_b.id)

      if exchange_a, do: all_exchanges = [exchange_a | all_exchanges]
      if exchange_b, do: all_exchanges = [exchange_b | all_exchanges]

      # At least one tenant should have recorded the exchange
      assert length(all_exchanges) > 0

      # The exchange should be properly associated
      exchange = hd(all_exchanges)
      assert exchange.auth_method == "ip"
      assert exchange.client_ip == "127.0.0.1"
    end
  end

  describe "Concurrent multi-tenant operations" do
    test "handles concurrent requests from multiple tenants" do
      # Create multiple tenants
      tenants =
        for i <- 1..3 do
          tenant = IntegrationTestHelper.create_test_tenant("concurrent_#{i}")

          %{proxy_user: _user, credentials: auth} =
            IntegrationTestHelper.create_test_proxy_user(tenant,
              auth_mode: :basic,
              display_name: "Tenant #{i} User"
            )

          {tenant, auth}
        end

      # Make concurrent requests from all tenants
      tasks =
        Enum.flat_map(tenants, fn {tenant, auth} ->
          # 3 requests per tenant
          for j <- 1..3 do
            Task.async(fn ->
              response =
                IntegrationTestHelper.make_proxy_request(
                  to: "http://localhost:9999/echo",
                  auth: auth,
                  headers: [{"X-Request", "#{tenant.name}-#{j}"}]
                )

              {tenant.id, response}
            end)
          end
        end)

      # Wait for all requests
      results = Enum.map(tasks, &Task.await/1)

      # All should succeed
      assert Enum.all?(results, fn {_, response} -> response.status == 200 end)

      # Wait for recording
      Process.sleep(200)

      # Verify each tenant has exactly 3 exchanges
      for {tenant, _auth} <- tenants do
        exchanges = IntegrationTestHelper.get_tenant_exchanges(tenant.id)
        assert length(exchanges) == 3

        # All exchanges should belong to the correct tenant
        assert Enum.all?(exchanges, fn ex -> ex.tenant_id == tenant.id end)
      end
    end

    test "settings changes in one tenant don't affect others" do
      # Create two tenants
      tenant_a = IntegrationTestHelper.create_test_tenant("settings_change_a")
      tenant_b = IntegrationTestHelper.create_test_tenant("settings_change_b")

      # Initial settings - both mask nothing
      IntegrationTestHelper.update_test_tenant_settings(tenant_a, %{
        mask_headers: [],
        mask_query_params: [],
        mask_body_patterns: []
      })

      IntegrationTestHelper.update_test_tenant_settings(tenant_b, %{
        mask_headers: [],
        mask_query_params: [],
        mask_body_patterns: []
      })

      # Create proxy users
      %{credentials: auth_a} =
        IntegrationTestHelper.create_test_proxy_user(tenant_a, auth_mode: :basic)

      %{credentials: auth_b} =
        IntegrationTestHelper.create_test_proxy_user(tenant_b, auth_mode: :basic)

      # Make initial requests
      headers = [{"X-API-Key", "test_key"}]

      IntegrationTestHelper.make_proxy_request(
        to: "http://localhost:9999/echo",
        auth: auth_a,
        headers: headers
      )

      IntegrationTestHelper.make_proxy_request(
        to: "http://localhost:9999/echo",
        auth: auth_b,
        headers: headers
      )

      Process.sleep(100)

      # Both should have unmasked data initially
      exchange_a1 = IntegrationTestHelper.get_latest_exchange(tenant_a.id)
      exchange_b1 = IntegrationTestHelper.get_latest_exchange(tenant_b.id)

      masked_a1 = DataMasker.mask_headers(exchange_a1.request_headers, tenant_a.id)
      masked_b1 = DataMasker.mask_headers(exchange_b1.request_headers, tenant_b.id)

      assert masked_a1["x-api-key"] == "test_key"
      assert masked_b1["x-api-key"] == "test_key"

      # Now change settings for tenant A only
      IntegrationTestHelper.update_test_tenant_settings(tenant_a, %{
        mask_headers: ["x-api-key"],
        mask_query_params: [],
        mask_body_patterns: []
      })

      # Make new requests
      IntegrationTestHelper.make_proxy_request(
        to: "http://localhost:9999/echo/2",
        auth: auth_a,
        headers: headers
      )

      IntegrationTestHelper.make_proxy_request(
        to: "http://localhost:9999/echo/2",
        auth: auth_b,
        headers: headers
      )

      Process.sleep(100)

      # Get new exchanges
      exchange_a2 = IntegrationTestHelper.get_latest_exchange(tenant_a.id)
      exchange_b2 = IntegrationTestHelper.get_latest_exchange(tenant_b.id)

      masked_a2 = DataMasker.mask_headers(exchange_a2.request_headers, tenant_a.id)
      masked_b2 = DataMasker.mask_headers(exchange_b2.request_headers, tenant_b.id)

      # Tenant A should now mask the header
      assert masked_a2["x-api-key"] == "**********"

      # Tenant B should still not mask
      assert masked_b2["x-api-key"] == "test_key"
    end
  end
end
