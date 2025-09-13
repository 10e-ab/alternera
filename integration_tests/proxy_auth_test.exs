defmodule ReactiveProxy.Integration.ProxyAuthTest do
  @moduledoc """
  Integration tests for proxy authentication mechanisms.
  Tests Basic auth, IP auth, combined auth, and authentication failures.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :integration

  alias ReactiveProxy.Test.IntegrationTestHelper
  alias ReactiveProxy.Proxy.Authenticator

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

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    # Clean tracked resources after each test
    on_exit(fn ->
      IntegrationTestHelper.cleanup_all_tracked_resources()
    end)

    :ok
  end

  describe "Basic authentication" do
    test "allows requests with valid Basic auth credentials" do
      # Create test tenant and proxy user
      tenant = IntegrationTestHelper.create_test_tenant("auth_basic")

      %{proxy_user: proxy_user, credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # Make authenticated request
      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_header
        )

      assert response.status == 200
      assert response.body["method"] == "GET"
      assert response.body["path"] == "/echo"

      # Verify exchange was recorded
      # Give recorder time to save
      Process.sleep(100)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)
      assert exchange != nil
      assert exchange.proxy_user_id == proxy_user.id
      assert exchange.auth_method == "basic"
    end

    test "rejects requests with invalid Basic auth credentials" do
      # Create test tenant and proxy user but use wrong password
      tenant = IntegrationTestHelper.create_test_tenant("auth_basic_invalid")

      %{username: username} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      wrong_auth = build_basic_auth_header(username, "wrong_password")

      # Make request with wrong credentials
      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: wrong_auth
        )

      assert response.status == 407
      assert response.body =~ "authentication required"
    end

    test "rejects requests without auth header when Basic auth is required" do
      # Create test tenant with Basic auth proxy user
      tenant = IntegrationTestHelper.create_test_tenant("auth_basic_missing")
      IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # Make request without auth
      response = IntegrationTestHelper.make_proxy_request(to: "http://localhost:9999/echo")

      assert response.status == 407
      assert response.headers["proxy-authenticate"] == ["Basic realm=\"ReactiveProxy\""]
    end

    test "caches valid credentials for performance" do
      # Create test tenant and proxy user
      tenant = IntegrationTestHelper.create_test_tenant("auth_cache")

      %{credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # First request - cache miss
      response1 =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_header
        )

      assert response1.status == 200

      # Second request - should hit cache
      response2 =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_header
        )

      assert response2.status == 200

      # Both requests should succeed
      Process.sleep(100)
      exchanges = IntegrationTestHelper.get_tenant_exchanges(tenant.id)
      assert length(exchanges) == 2
    end
  end

  describe "IP-based authentication" do
    test "allows requests from authorized IP addresses" do
      # Create tenant with IP-only proxy user
      tenant = IntegrationTestHelper.create_test_tenant("auth_ip")

      %{proxy_user: proxy_user} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :ip)

      # Add localhost IP
      IntegrationTestHelper.add_test_ip_address(proxy_user, "127.0.0.1")

      # Force cache refresh to pick up new IP
      Authenticator.clear_cache()
      Process.sleep(100)

      # Make request without auth header (IP auth only)
      response = IntegrationTestHelper.make_proxy_request(to: "http://localhost:9999/echo")

      assert response.status == 200

      # Verify exchange was recorded with IP auth
      Process.sleep(100)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)
      assert exchange != nil
      assert exchange.proxy_user_id == proxy_user.id
      assert exchange.auth_method == "ip"
      assert exchange.client_ip == "127.0.0.1"
    end

    test "rejects requests from unauthorized IP addresses" do
      # Create tenant with IP-only proxy user
      tenant = IntegrationTestHelper.create_test_tenant("auth_ip_unauthorized")

      %{proxy_user: proxy_user} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :ip)

      # Add different IP (not localhost)
      IntegrationTestHelper.add_test_ip_address(proxy_user, "192.168.1.100")

      # Force cache refresh
      Authenticator.clear_cache()
      Process.sleep(100)

      # Request from localhost should fail
      response = IntegrationTestHelper.make_proxy_request(to: "http://localhost:9999/echo")

      assert response.status == 407
    end
  end

  describe "Combined IP + Basic authentication" do
    test "requires both IP and password when auth_mode is :both" do
      # Create tenant with combined auth proxy user
      tenant = IntegrationTestHelper.create_test_tenant("auth_both")

      %{proxy_user: proxy_user, credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :both)

      # Add localhost IP
      IntegrationTestHelper.add_test_ip_address(proxy_user, "127.0.0.1")

      # Force cache refresh
      Authenticator.clear_cache()
      Process.sleep(100)

      # Request with both IP and Basic auth should succeed
      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_header
        )

      assert response.status == 200

      # Verify exchange shows combined auth
      Process.sleep(100)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)
      assert exchange != nil
      assert exchange.proxy_user_id == proxy_user.id
      assert exchange.auth_method == "both"
      assert exchange.client_ip == "127.0.0.1"
    end

    test "rejects when only IP matches but password is missing" do
      # Create tenant with combined auth proxy user
      tenant = IntegrationTestHelper.create_test_tenant("auth_both_no_password")

      %{proxy_user: proxy_user} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :both)

      # Add localhost IP
      IntegrationTestHelper.add_test_ip_address(proxy_user, "127.0.0.1")

      # Force cache refresh
      Authenticator.clear_cache()
      Process.sleep(100)

      # Request with only IP (no Basic auth) should fail
      response = IntegrationTestHelper.make_proxy_request(to: "http://localhost:9999/echo")

      assert response.status == 407
    end

    test "rejects when only password matches but IP is wrong" do
      # Create tenant with combined auth proxy user
      tenant = IntegrationTestHelper.create_test_tenant("auth_both_wrong_ip")

      %{proxy_user: proxy_user, credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :both)

      # Add different IP (not localhost)
      IntegrationTestHelper.add_test_ip_address(proxy_user, "192.168.1.100")

      # Force cache refresh
      Authenticator.clear_cache()
      Process.sleep(100)

      # Request with Basic auth but wrong IP should fail
      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_header
        )

      assert response.status == 407
    end
  end

  describe "Authentication with disabled users" do
    test "rejects requests from disabled proxy users" do
      # Create test tenant and proxy user
      tenant = IntegrationTestHelper.create_test_tenant("auth_disabled")

      %{proxy_user: proxy_user, credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # First request should succeed
      response1 =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_header
        )

      assert response1.status == 200

      # Disable the proxy user
      {:ok, _} =
        ProxyUser.update(proxy_user, %{active: false}, authorize?: false, tenant: tenant.id)

      # Clear cache to force re-authentication
      Authenticator.clear_cache()

      # Second request should fail
      response2 =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_header
        )

      assert response2.status == 407
    end
  end

  describe "Multiple concurrent authentications" do
    test "handles concurrent requests from different users" do
      # Create multiple tenants and users
      tenant1 = IntegrationTestHelper.create_test_tenant("concurrent_1")
      tenant2 = IntegrationTestHelper.create_test_tenant("concurrent_2")

      %{credentials: auth1} =
        IntegrationTestHelper.create_test_proxy_user(tenant1, auth_mode: :basic)

      %{credentials: auth2} =
        IntegrationTestHelper.create_test_proxy_user(tenant2, auth_mode: :basic)

      # Make concurrent requests
      tasks = [
        Task.async(fn ->
          IntegrationTestHelper.make_proxy_request(
            to: "http://localhost:9999/echo",
            auth: auth1
          )
        end),
        Task.async(fn ->
          IntegrationTestHelper.make_proxy_request(
            to: "http://localhost:9999/echo",
            auth: auth2
          )
        end),
        Task.async(fn ->
          IntegrationTestHelper.make_proxy_request(
            to: "http://localhost:9999/echo",
            auth: auth1
          )
        end),
        Task.async(fn ->
          IntegrationTestHelper.make_proxy_request(
            to: "http://localhost:9999/echo",
            auth: auth2
          )
        end)
      ]

      # Wait for all requests to complete
      responses = Enum.map(tasks, &Task.await/1)

      # All should succeed
      assert Enum.all?(responses, fn r -> r.status == 200 end)

      # Verify exchanges were recorded for both tenants
      Process.sleep(200)
      tenant1_exchanges = IntegrationTestHelper.get_tenant_exchanges(tenant1.id)
      tenant2_exchanges = IntegrationTestHelper.get_tenant_exchanges(tenant2.id)

      assert length(tenant1_exchanges) == 2
      assert length(tenant2_exchanges) == 2
    end
  end

  # Helper function
  defp build_basic_auth_header(username, password) do
    credentials = Base.encode64("#{username}:#{password}")
    "Basic #{credentials}"
  end
end
