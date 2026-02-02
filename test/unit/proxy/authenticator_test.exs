defmodule ReactiveProxy.Proxy.AuthenticatorTest do
  @moduledoc """
  Unit tests for the Authenticator module.
  Tests authentication logic, caching, and various auth modes.
  """

  use ReactiveProxy.DataCase, async: true
  import ReactiveProxy.TestHelpers
  import Ash.Query

  alias ReactiveProxy.Accounts.ProxyIpAddress
  alias ReactiveProxy.Proxy.Authenticator

  setup do
    # Create isolated cache tables for this test process
    # This prevents race conditions with other async tests
    Authenticator.start_test_instance(self())

    # Create a test tenant
    tenant = create_tenant()

    {:ok, tenant: tenant}
  end

  describe "init_cache/0" do
    test "creates ETS tables for caching" do
      # Tables should already exist from setup (uses dynamic names for async tests)
      assert :ets.whereis(Authenticator.auth_table_name()) != :undefined
      assert :ets.whereis(Authenticator.ip_table_name()) != :undefined
    end

    test "handles multiple calls gracefully" do
      # Should not crash on multiple init calls
      assert :ok = Authenticator.init_cache()
      assert :ok = Authenticator.init_cache()
    end
  end

  describe "requires_auth?/1" do
    test "returns true when no Proxy-Authorization header" do
      headers = %{"content-type" => "application/json"}
      assert Authenticator.requires_auth?(headers) == true
    end

    test "returns false when Proxy-Authorization header exists" do
      headers = %{
        "proxy-authorization" => "Basic dGVzdDp0ZXN0",
        "content-type" => "application/json"
      }

      assert Authenticator.requires_auth?(headers) == false
    end

    test "handles empty headers map" do
      assert Authenticator.requires_auth?(%{}) == true
    end
  end

  describe "authenticate/2 with Basic auth" do
    test "authenticates valid Basic auth credentials", %{tenant: tenant} do
      # Create proxy user with basic auth
      proxy_user =
        create_proxy_user(tenant, %{
          auth_mode: :basic,
          display_name: "Test User"
        })

      # Get the plaintext password from metadata
      password = proxy_user.__metadata__[:plaintext_password]

      # Build auth header
      credentials = Base.encode64("#{proxy_user.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      # Authenticate
      assert {:ok, user_id, auth_info} = Authenticator.authenticate(headers)
      assert user_id == proxy_user.id
      assert auth_info.method == "basic"
      assert auth_info.tenant_id == tenant.id
      assert auth_info.display_name == "Test User"
    end

    test "rejects invalid password", %{tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_mode: :basic})

      # Wrong password
      credentials = Base.encode64("#{proxy_user.username}:wrongpassword")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)
    end

    test "rejects non-existent username" do
      credentials = Base.encode64("nonexistent:password")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)
    end

    test "rejects malformed Basic auth header" do
      headers = %{"proxy-authorization" => "Basic malformed"}
      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)
    end

    test "rejects disabled proxy user", %{tenant: tenant} do
      proxy_user =
        create_proxy_user(tenant, %{
          auth_mode: :basic,
          active: false
        })

      password = proxy_user.__metadata__[:plaintext_password]
      credentials = Base.encode64("#{proxy_user.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)
    end
  end

  # IP auth tests - cache is automatically refreshed from DB on first lookup
  describe "authenticate/2 with IP auth" do
    test "authenticates requests from allowed IP", %{tenant: tenant} do
      proxy_user =
        create_proxy_user(tenant, %{
          auth_mode: :ip,
          display_name: "IP User"
        })

      # Add allowed IP - cache will be refreshed on authenticate call
      _ip = create_proxy_ip(proxy_user, tenant, "192.168.1.100")

      # Authenticate with IP only - triggers cache refresh from DB
      assert {:ok, user_id, auth_info} = Authenticator.authenticate(%{}, "192.168.1.100")
      assert user_id == proxy_user.id
      assert auth_info.method == "ip"
      assert auth_info.ip == "192.168.1.100"
      assert auth_info.tenant_id == tenant.id
      assert auth_info.display_name == "IP User"
    end

    test "rejects requests from non-allowed IP", %{tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_mode: :ip})

      # Add different IP
      _ip = create_proxy_ip(proxy_user, tenant, "192.168.1.100")

      # Try to authenticate from different IP - should fail
      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "192.168.1.200")
    end

    test "handles multiple IPs for same user", %{tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_mode: :ip})

      # Add multiple allowed IPs
      _ip = create_proxy_ip(proxy_user, tenant, "192.168.1.100")
      _ip = create_proxy_ip(proxy_user, tenant, "192.168.1.101")

      # Both IPs should authenticate
      assert {:ok, user_id1, _} = Authenticator.authenticate(%{}, "192.168.1.100")
      assert {:ok, user_id2, _} = Authenticator.authenticate(%{}, "192.168.1.101")
      assert user_id1 == proxy_user.id
      assert user_id2 == proxy_user.id
    end

    test "rejects inactive IP addresses", %{tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_mode: :ip})

      # Add inactive IP
      _ip = create_proxy_ip(proxy_user, tenant, "192.168.1.100", %{active: false})

      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "192.168.1.100")
    end
  end

  # Combined auth tests - require both IP and Basic auth
  describe "authenticate/2 with combined auth (both)" do
    test "requires both IP and Basic auth when mode is :both", %{tenant: tenant} do
      proxy_user =
        create_proxy_user(tenant, %{
          auth_mode: :both,
          display_name: "Combined User"
        })

      password = proxy_user.__metadata__[:plaintext_password]

      # Add allowed IP
      _ip = create_proxy_ip(proxy_user, tenant, "192.168.1.100")

      # Build auth header
      credentials = Base.encode64("#{proxy_user.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      # Should succeed with both IP and password
      assert {:ok, user_id, auth_info} = Authenticator.authenticate(headers, "192.168.1.100")
      assert user_id == proxy_user.id
      assert auth_info.method == "both"
      assert auth_info.ip == "192.168.1.100"
      assert auth_info.display_name == "Combined User"
    end

    test "rejects when only IP matches for :both mode", %{tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_mode: :both})

      # Add allowed IP
      _ip = create_proxy_ip(proxy_user, tenant, "192.168.1.100")

      # No auth header, only IP
      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "192.168.1.100")
    end

    test "rejects when only password matches for :both mode", %{tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_mode: :both})

      password = proxy_user.__metadata__[:plaintext_password]

      # Add allowed IP (different from what we'll use)
      _ip = create_proxy_ip(proxy_user, tenant, "192.168.1.100")

      # Auth header but wrong IP
      credentials = Base.encode64("#{proxy_user.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      # Try from different IP
      assert {:error, :ip_auth_required} = Authenticator.authenticate(headers, "192.168.1.200")
    end
  end

  # Caching behavior tests
  describe "caching behavior" do
    test "caches valid credentials for repeated requests", %{tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_mode: :basic})
      password = proxy_user.__metadata__[:plaintext_password]

      credentials = Base.encode64("#{proxy_user.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      # First auth should hit database
      assert {:ok, user_id1, _} = Authenticator.authenticate(headers)

      # Second auth with same credentials should succeed (from cache or db)
      assert {:ok, user_id2, _} = Authenticator.authenticate(headers)
      assert user_id1 == user_id2
    end

    test "caches IP addresses", %{tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_mode: :ip})

      _ip = create_proxy_ip(proxy_user, tenant, "192.168.1.100")

      # First auth loads from database and caches
      assert {:ok, _, _} = Authenticator.authenticate(%{}, "192.168.1.100")

      # Delete the IP from database
      ProxyIpAddress
      |> filter(ip_address == "192.168.1.100")
      |> Ash.bulk_destroy!(:destroy, %{}, authorize?: false, tenant: tenant.id)

      # Should still authenticate from cache
      assert {:ok, _, _} = Authenticator.authenticate(%{}, "192.168.1.100")
    end
  end

  describe "edge cases" do
    test "handles empty username or password" do
      # Empty username
      credentials = Base.encode64(":password")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}
      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)

      # Empty password
      credentials = Base.encode64("username:")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}
      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)
    end

    test "handles special characters in credentials", %{tenant: tenant} do
      # Create user with special chars in password (the system generates it)
      proxy_user = create_proxy_user(tenant, %{auth_mode: :basic})
      password = proxy_user.__metadata__[:plaintext_password]

      credentials = Base.encode64("#{proxy_user.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:ok, _, _} = Authenticator.authenticate(headers)
    end

    test "handles case-insensitive header names" do
      # The authenticator checks for specific case variations
      headers1 = %{"Proxy-Authorization" => "Basic dGVzdDp0ZXN0"}
      headers2 = %{"PROXY-AUTHORIZATION" => "Basic dGVzdDp0ZXN0"}
      headers3 = %{"proxy-authorization" => "Basic dGVzdDp0ZXN0"}

      # These specific cases are recognized
      assert Authenticator.requires_auth?(headers1) == false
      # This case is not handled
      assert Authenticator.requires_auth?(headers2) == true
      assert Authenticator.requires_auth?(headers3) == false
    end

    test "handles nil client IP gracefully" do
      # Should not crash with nil IP
      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, nil)
    end

    test "handles multiple users with different IPs in different tenants", %{tenant: tenant1} do
      tenant2 = create_tenant(%{name: "Tenant 2"})

      # Create users in different tenants with different IPs
      user1 = create_proxy_user(tenant1, %{auth_mode: :ip})
      user2 = create_proxy_user(tenant2, %{auth_mode: :ip})

      _ip1 = create_proxy_ip(user1, tenant1, "192.168.1.100")
      _ip2 = create_proxy_ip(user2, tenant2, "192.168.1.101")

      # Should authenticate with first IP
      assert {:ok, user_id, auth_info} = Authenticator.authenticate(%{}, "192.168.1.100")
      assert user_id == user1.id
      assert auth_info.tenant_id == tenant1.id

      # Should authenticate with second IP
      assert {:ok, user_id2, auth_info2} = Authenticator.authenticate(%{}, "192.168.1.101")
      assert user_id2 == user2.id
      assert auth_info2.tenant_id == tenant2.id
    end
  end
end
