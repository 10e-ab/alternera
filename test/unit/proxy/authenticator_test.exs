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

      # Assert the caching directly rather than by deleting the row and
      # expecting auth to survive — that is revocation lag, not caching, and
      # ProxyIpAddress now invalidates on write (see the test below).
      assert Authenticator.ip_table_name()
             |> :ets.tab2list()
             |> Enum.any?(
               &(is_tuple(&1) and tuple_size(&1) == 9 and elem(&1, 1) == proxy_user.id)
             )

      assert {:ok, _, _} = Authenticator.authenticate(%{}, "192.168.1.100")
    end

    test "deleting an allowlisted IP revokes access immediately", %{tenant: tenant} do
      # Previously this authenticated for up to auth_cache_ttl_ms (5 minutes)
      # after the row was gone.
      proxy_user = create_proxy_user(tenant, %{auth_mode: :ip})
      _ip = create_proxy_ip(proxy_user, tenant, "192.168.1.101")

      assert {:ok, _, _} = Authenticator.authenticate(%{}, "192.168.1.101")

      ProxyIpAddress
      |> filter(ip_address == "192.168.1.101")
      |> Ash.bulk_destroy!(:destroy, %{}, authorize?: false, tenant: tenant.id)

      assert {:error, :authentication_failed} =
               Authenticator.authenticate(%{}, "192.168.1.101")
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
      tenant2 = create_tenant()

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

  describe "internal token auth" do
    alias ReactiveProxy.Proxy.InternalAuth

    test "a valid token on loopback authenticates to the token's tenant" do
      token = InternalAuth.issue("tenant-from-token", record_exchange: true)
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, info} = Authenticator.authenticate(headers, "127.0.0.1")
      assert info.method == "internal"
      assert info.tenant_id == "tenant-from-token"
      assert info.record_exchange == true
    end

    test "carries record_exchange: false" do
      token = InternalAuth.issue("tenant-from-token", record_exchange: false)
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{record_exchange: false}} =
               Authenticator.authenticate(headers, "127.0.0.1")
    end

    test "the token wins over loopback IP attribution", %{tenant: tenant} do
      # Map 127.0.0.1 to a real tenant via IP auth; the token must still take
      # precedence and name its own tenant, not the IP-mapped one.
      proxy_user = create_proxy_user(tenant, %{auth_mode: :ip})
      _ip = create_proxy_ip(proxy_user, tenant, "127.0.0.1")

      token = InternalAuth.issue("tenant-from-token")
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{method: "internal", tenant_id: "tenant-from-token"}} =
               Authenticator.authenticate(headers, "127.0.0.1")
    end

    test "a token from a non-loopback client is NOT honored (and stays unspent)" do
      token = InternalAuth.issue("tenant-from-token")
      headers = %{"proxy-authorization" => "Internal " <> token}

      # Non-loopback: token path is skipped, falls through to IP/basic auth,
      # which has no mapping for this IP -> error. Crucially NOT "internal".
      assert {:error, _} = Authenticator.authenticate(headers, "203.0.113.5")

      # The token was not consumed by the rejected attempt — it still works
      # on a subsequent loopback request.
      assert {:ok, nil, %{method: "internal"}} =
               Authenticator.authenticate(headers, "127.0.0.1")
    end

    test "an already-spent token on loopback falls through (single-use)" do
      token = InternalAuth.issue("tenant-from-token")
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{method: "internal"}} =
               Authenticator.authenticate(headers, "127.0.0.1")

      # Second use: token spent -> not internal. No loopback IP mapping here,
      # so it errors rather than returning an internal result.
      refute match?(
               {:ok, _, %{method: "internal"}},
               Authenticator.authenticate(headers, "127.0.0.1")
             )
    end
  end

  describe "internal token auth — security boundary" do
    alias ReactiveProxy.Proxy.InternalAuth

    @loopback_ips ["127.0.0.1", "127.0.0.5", "::1", "::ffff:127.0.0.1"]
    # Public/remote + IPs crafted to slip past a naive prefix check.
    @non_loopback_ips [
      "203.0.113.5",
      "10.0.0.3",
      "0.0.0.0",
      "unknown",
      # suffix-injection attempts — must NOT be treated as loopback
      "127.0.0.1.evil.com",
      "127.0.0.1 ",
      "127.0.0.1\t",
      "1270.0.0.1",
      # an attacker-controlled host header value can't make us loopback either
      "127.0.0.1;127.0.0.1"
    ]

    test "a valid token is honored from every loopback form" do
      for ip <- @loopback_ips do
        token = InternalAuth.issue("tenant-sec")
        headers = %{"proxy-authorization" => "Internal " <> token}

        assert {:ok, nil, %{method: "internal", tenant_id: "tenant-sec"}} =
                 Authenticator.authenticate(headers, ip),
               "expected #{ip} to be treated as loopback"
      end
    end

    test "a valid token is REJECTED and NOT consumed from non-loopback / spoofed IPs" do
      for ip <- @non_loopback_ips do
        token = InternalAuth.issue("tenant-sec")
        headers = %{"proxy-authorization" => "Internal " <> token}

        # Not honored as internal from a non-loopback peer...
        refute match?(
                 {:ok, _, %{method: "internal"}},
                 Authenticator.authenticate(headers, ip)
               ),
               "#{ip} must NOT be accepted as loopback"

        # ...and the token survives (the rejected remote attempt didn't spend
        # it), so a legitimate loopback caller can still use it.
        assert {:ok, nil, %{method: "internal"}} =
                 Authenticator.authenticate(headers, "127.0.0.1"),
               "#{ip} rejection must not consume the token"
      end
    end

    test "remote brute-force can't guess a token (random unknown tokens fail)" do
      for _ <- 1..50 do
        guess = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
        headers = %{"proxy-authorization" => "Internal " <> guess}

        # Even on loopback, an unissued token is rejected.
        refute match?(
                 {:ok, _, %{method: "internal"}},
                 Authenticator.authenticate(headers, "127.0.0.1")
               )
      end
    end

    test "a non-internal scheme is never treated as a token" do
      token = InternalAuth.issue("tenant-sec")

      for value <- ["Basic " <> token, "Bearer " <> token, token, "internalish " <> token] do
        headers = %{"proxy-authorization" => value}

        refute match?(
                 {:ok, _, %{method: "internal"}},
                 Authenticator.authenticate(headers, "127.0.0.1")
               ),
               "scheme in #{inspect(value)} must not authenticate as internal"
      end

      # The token was never consumed by those malformed attempts.
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{method: "internal"}} =
               Authenticator.authenticate(headers, "127.0.0.1")
    end
  end
end
