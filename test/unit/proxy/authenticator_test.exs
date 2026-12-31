defmodule Alternera.Proxy.AuthenticatorTest do
  @moduledoc """
  Unit tests for the Authenticator module.
  Tests authentication logic, caching, and the unified auth model
  (auth_methods + auth_match, Phase 3.5b amendment of feature 029).
  """

  use Alternera.DataCase, async: true
  import Alternera.TestHelpers
  import Ash.Query

  alias Alternera.Accounts.ProxyIpAddress
  alias Alternera.Proxy.Authenticator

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
      # The tables already exist, created by the setup's isolated instance.
      # `:ets.info/2`, not `:ets.whereis/1`: an async test's tables are
      # unnamed, so what the accessors return is a reference, not an atom.
      assert :ets.info(Authenticator.auth_table_name(), :size) != :undefined
      assert :ets.info(Authenticator.ip_table_name(), :size) != :undefined
    end

    test "handles multiple calls gracefully" do
      # Should not crash on multiple init calls
      assert :ok = Authenticator.init_cache()
      assert :ok = Authenticator.init_cache()
    end
  end

  describe "authenticate/2 with Basic auth" do
    test "authenticates valid Basic auth credentials", %{tenant: tenant} do
      # Create client with basic auth
      client =
        create_client(tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          display_name: "Test User"
        })

      # Get the plaintext password from metadata
      password = client.__metadata__[:plaintext_password]

      # Build auth header
      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      # Authenticate
      assert {:ok, user_id, auth_info} = Authenticator.authenticate(headers)
      assert user_id == client.id
      assert auth_info.method == "basic"
      assert auth_info.tenant_id == tenant.id
      assert auth_info.display_name == "Test User"
    end

    test "rejects invalid password", %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:password], auth_match: :any})

      # Wrong password
      credentials = Base.encode64("#{client.username}:wrongpassword")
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

    test "rejects disabled client", %{tenant: tenant} do
      client =
        create_client(tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          active: false
        })

      password = client.__metadata__[:plaintext_password]
      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)
    end
  end

  # IP auth tests - cache is automatically refreshed from DB on first lookup
  describe "authenticate/2 with IP auth" do
    test "authenticates requests from allowed IP", %{tenant: tenant} do
      client =
        create_client(tenant, %{
          auth_methods: [:ip],
          auth_match: :any,
          display_name: "IP User"
        })

      # Add allowed IP - cache will be refreshed on authenticate call
      _ip = create_proxy_ip(client, tenant, "192.168.1.100")

      # Authenticate with IP only - triggers cache refresh from DB
      assert {:ok, user_id, auth_info} = Authenticator.authenticate(%{}, "192.168.1.100")
      assert user_id == client.id
      assert auth_info.method == "ip"
      assert auth_info.ip == "192.168.1.100"
      assert auth_info.tenant_id == tenant.id
      assert auth_info.display_name == "IP User"
    end

    test "rejects requests from non-allowed IP", %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})

      # Add different IP
      _ip = create_proxy_ip(client, tenant, "192.168.1.100")

      # Try to authenticate from different IP - should fail
      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "192.168.1.200")
    end

    test "handles multiple IPs for same user", %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})

      # Add multiple allowed IPs
      _ip = create_proxy_ip(client, tenant, "192.168.1.100")
      _ip = create_proxy_ip(client, tenant, "192.168.1.101")

      # Both IPs should authenticate
      assert {:ok, user_id1, _} = Authenticator.authenticate(%{}, "192.168.1.100")
      assert {:ok, user_id2, _} = Authenticator.authenticate(%{}, "192.168.1.101")
      assert user_id1 == client.id
      assert user_id2 == client.id
    end

    test "rejects inactive IP addresses", %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})

      # Add inactive IP
      _ip = create_proxy_ip(client, tenant, "192.168.1.100", %{active: false})

      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "192.168.1.100")
    end
  end

  # Combined auth tests - require both IP and Basic auth
  describe "authenticate/2 with auth_match :all over [password, ip]" do
    test "requires both IP and Basic auth under :all", %{tenant: tenant} do
      client =
        create_client(tenant, %{
          auth_methods: [:password, :ip],
          auth_match: :all,
          display_name: "Combined User"
        })

      password = client.__metadata__[:plaintext_password]

      # Add allowed IP
      _ip = create_proxy_ip(client, tenant, "192.168.1.100")

      # Build auth header
      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      # Should succeed with both IP and password
      assert {:ok, user_id, auth_info} = Authenticator.authenticate(headers, "192.168.1.100")
      assert user_id == client.id
      assert auth_info.method == "both"
      assert auth_info.ip == "192.168.1.100"
      assert auth_info.display_name == "Combined User"
    end

    test "rejects when only IP matches under :all", %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:password, :ip], auth_match: :all})

      # Add allowed IP
      _ip = create_proxy_ip(client, tenant, "192.168.1.100")

      # No auth header, only IP
      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "192.168.1.100")
    end

    test "rejects when only password matches under :all", %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:password, :ip], auth_match: :all})

      password = client.__metadata__[:plaintext_password]

      # Add allowed IP (different from what we'll use)
      _ip = create_proxy_ip(client, tenant, "192.168.1.100")

      # Auth header but wrong IP
      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      # Try from different IP
      assert {:error, :ip_auth_required} = Authenticator.authenticate(headers, "192.168.1.200")
    end
  end

  # An address is ambient evidence: every client behind it presents it,
  # whoever registered it. A `Proxy-Authorization` header is a statement of
  # who the client is, so it is evaluated first and the address counts only
  # as evidence for the user the credential names.
  describe "authenticate/2 with a credential from another user's address" do
    setup %{tenant: tenant} do
      address_user = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(address_user, tenant, "192.168.9.10")

      %{address_user: address_user, other_tenant: create_tenant()}
    end

    test "the credential's user is served, not the address's", ctx do
      user = create_client(ctx.other_tenant, %{auth_methods: [:password], auth_match: :any})

      assert {:ok, user_id, auth_info} =
               Authenticator.authenticate(credential_headers(user), "192.168.9.10")

      assert user_id == user.id
      assert auth_info.method == "basic"
      assert auth_info.tenant_id == ctx.other_tenant.id
    end

    test "a credential that does not verify is refused; the address does not stand in", ctx do
      user = create_client(ctx.other_tenant, %{auth_methods: [:password], auth_match: :any})
      headers = credential_headers(user.username, "not-the-password")

      assert {:error, :authentication_failed} =
               Authenticator.authenticate(headers, "192.168.9.10")
    end

    test "a header in a scheme the proxy does not verify is refused as well" do
      headers = %{"proxy-authorization" => "Bearer some-token"}

      assert {:error, :authentication_failed} =
               Authenticator.authenticate(headers, "192.168.9.10")
    end

    test ":all over [password, ip] is not satisfied by another user's address", ctx do
      user =
        create_client(ctx.other_tenant, %{auth_methods: [:password, :ip], auth_match: :all})

      _ip = create_proxy_ip(user, ctx.other_tenant, "192.168.9.20")

      assert {:error, :ip_auth_required} =
               Authenticator.authenticate(credential_headers(user), "192.168.9.10")
    end

    test "without a header the address authenticates its own user as before", ctx do
      assert {:ok, user_id, %{method: "ip"}} = Authenticator.authenticate(%{}, "192.168.9.10")
      assert user_id == ctx.address_user.id
    end

    test "a user's own credential from that user's own address is unchanged", ctx do
      user =
        create_client(ctx.other_tenant, %{auth_methods: [:password, :ip], auth_match: :any})

      _ip = create_proxy_ip(user, ctx.other_tenant, "192.168.9.30")

      assert {:ok, user_id, %{method: "ip", ip: "192.168.9.30"}} =
               Authenticator.authenticate(credential_headers(user), "192.168.9.30")

      assert user_id == user.id
    end

    defp credential_headers(client),
      do: credential_headers(client.username, client.__metadata__[:plaintext_password])

    defp credential_headers(username, password),
      do: %{"proxy-authorization" => "Basic " <> Base.encode64("#{username}:#{password}")}
  end

  # Caching behavior tests
  describe "caching behavior" do
    test "caches valid credentials for repeated requests", %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:password], auth_match: :any})
      password = client.__metadata__[:plaintext_password]

      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      # First auth should hit database
      assert {:ok, user_id1, _} = Authenticator.authenticate(headers)

      # Second auth with same credentials should succeed (from cache or db)
      assert {:ok, user_id2, _} = Authenticator.authenticate(headers)
      assert user_id1 == user_id2
    end

    test "caches IP addresses", %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})

      _ip = create_proxy_ip(client, tenant, "192.168.1.100")

      # First auth loads from database and caches
      assert {:ok, _, _} = Authenticator.authenticate(%{}, "192.168.1.100")

      # Assert the caching directly rather than by deleting the row and
      # expecting auth to survive — that is revocation lag, not caching, and
      # ProxyIpAddress now invalidates on write (see the test below).
      assert Authenticator.ip_table_name()
             |> :ets.tab2list()
             |> Enum.any?(&(is_tuple(&1) and tuple_size(&1) == 8 and elem(&1, 1) == client.id))

      assert {:ok, _, _} = Authenticator.authenticate(%{}, "192.168.1.100")
    end

    test "deactivating a client revokes cached basic credentials immediately", %{
      tenant: tenant
    } do
      # The cache holds the Bcrypt verification, never the right to
      # authenticate: a cache hit must still confirm the user is active.
      # Otherwise a user disabled on one node keeps authenticating on every
      # other node for the cache TTL (5 min) — there is no clustering, so
      # the write-hook invalidation is node-local.
      client = create_client(tenant, %{auth_methods: [:password], auth_match: :any})
      password = client.__metadata__[:plaintext_password]

      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:ok, _user_id, _} = Authenticator.authenticate(headers)

      # Deactivate the way ANOTHER node's write looks from here: the row
      # changes, this node's ETS entry does not. Going through Ash would
      # fire the local invalidation hook and mask the bug entirely.
      {1, _} =
        Alternera.Repo.update_all(
          from(u in "clients", where: u.id == type(^client.id, :binary_id)),
          set: [active: false]
        )

      assert Authenticator.auth_table_name() |> :ets.info(:size) > 0,
             "precondition: the credentials are still cached on this node"

      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)
    end

    test "a database outage serves the cached credential instead of refusing it", %{
      tenant: tenant
    } do
      # The revocation re-check above must not turn a DB blip into an outage
      # of its own: "the user is gone" and "we could not ask" are different
      # facts. Collapsing them meant every cached credential in the
      # installation was refused for the duration — and the miss path cannot
      # reach the DB either, so nothing else could have authenticated.
      client = create_client(tenant, %{auth_methods: [:password], auth_match: :any})
      password = client.__metadata__[:plaintext_password]

      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:ok, user_id, _} = Authenticator.authenticate(headers)

      assert Authenticator.auth_table_name() |> :ets.info(:size) > 0,
             "precondition: the credentials are cached on this node"

      # Take the database away, without disturbing the case's own connection:
      # authenticate from a process that shares this test's ETS cache tables
      # but has NO sandbox ownership, so every query it makes fails exactly
      # the way an unreachable Postgres does. The Ecto ownership error it logs
      # on the way through is the point, not noise.
      assert {:ok, ^user_id, _} = authenticate_without_database(headers),
             "a cache hit must survive a database outage — that is what the cache is for"

      assert Authenticator.auth_table_name() |> :ets.info(:size) > 0,
             "the entry must NOT be evicted: re-running Bcrypt for every client " <>
               "the moment the database returns is a thundering herd"
    end

    test "deleting an allowlisted IP revokes access immediately", %{tenant: tenant} do
      # Previously this authenticated for up to auth_cache_ttl_ms (5 minutes)
      # after the row was gone.
      client = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(client, tenant, "192.168.1.101")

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
      client = create_client(tenant, %{auth_methods: [:password], auth_match: :any})
      password = client.__metadata__[:plaintext_password]

      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:ok, _, _} = Authenticator.authenticate(headers)
    end

    test "handles nil client IP gracefully" do
      # Should not crash with nil IP
      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, nil)
    end

    test "handles multiple users with different IPs in different tenants", %{tenant: tenant1} do
      tenant2 = create_tenant()

      # Create users in different tenants with different IPs
      user1 = create_client(tenant1, %{auth_methods: [:ip], auth_match: :any})
      user2 = create_client(tenant2, %{auth_methods: [:ip], auth_match: :any})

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

  describe "unified auth model boundaries" do
    test "a user without the :password method cannot authenticate with any password", %{
      tenant: tenant
    } do
      # Previously auth_mode :ip users skipped Bcrypt verification entirely
      # ("not_used" hash + any password passed the first gate); the unified
      # model refuses at credential verification.
      client = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})

      for password <- ["not_used", "", "guess"] do
        credentials = Base.encode64("#{client.username}:#{password}")
        headers = %{"proxy-authorization" => "Basic #{credentials}"}

        assert {:error, :authentication_failed} = Authenticator.authenticate(headers),
               "password #{inspect(password)} must not authenticate an ip-only user"
      end
    end

    test "an allowlisted IP does not authenticate a user without the :ip method", %{
      tenant: tenant
    } do
      # The IP cache load excludes such rows entirely, so the IP is a miss —
      # but the user's password still works (auth_match :any).
      client =
        create_client(tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          display_name: "No IP method"
        })

      password = client.__metadata__[:plaintext_password]
      _ip = create_proxy_ip(client, tenant, "192.168.7.100")

      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "192.168.7.100")

      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:ok, user_id, %{method: "basic"}} =
               Authenticator.authenticate(headers, "192.168.7.100")

      assert user_id == client.id
    end

    test ":all including :client_cert never authenticates on the plain path", %{tenant: tenant} do
      # The plain authenticator cannot see certificates, so a policy that
      # requires one is unsatisfiable here even with valid password AND IP.
      client =
        create_client(tenant, %{
          auth_methods: [:password, :ip, :client_cert],
          auth_match: :all
        })

      password = client.__metadata__[:plaintext_password]
      _ip = create_proxy_ip(client, tenant, "192.168.7.101")

      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:error, :authentication_failed} =
               Authenticator.authenticate(headers, "192.168.7.101")
    end

    test ":any over [password, ip]: either method authenticates alone", %{tenant: tenant} do
      client =
        create_client(tenant, %{auth_methods: [:password, :ip], auth_match: :any})

      password = client.__metadata__[:plaintext_password]
      _ip = create_proxy_ip(client, tenant, "192.168.7.102")

      # IP alone (no header) authenticates...
      assert {:ok, user_id, %{method: "ip"}} = Authenticator.authenticate(%{}, "192.168.7.102")
      assert user_id == client.id

      # ...and password alone from an unlisted IP authenticates too.
      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:ok, ^user_id, %{method: "basic"}} =
               Authenticator.authenticate(headers, "203.0.113.99")
    end

    test "resolve_password_credentials/2 resolves identity without policy evaluation", %{
      tenant: tenant
    } do
      # The cert-leg extras check uses this to satisfy the :password member
      # of an :all set — full authenticate/2 would wrongly re-fail the
      # already-satisfied :client_cert method.
      client =
        create_client(tenant, %{
          auth_methods: [:password, :client_cert],
          auth_match: :all
        })

      password = client.__metadata__[:plaintext_password]
      credentials = Base.encode64("#{client.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      # Full policy fails on the plain path (no cert)...
      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)

      # ...but bare credential resolution succeeds.
      assert {:ok, user_id} = Authenticator.resolve_password_credentials(headers, "203.0.113.99")
      assert user_id == client.id

      assert {:error, _} = Authenticator.resolve_password_credentials(%{}, "203.0.113.99")
    end

    test "ip_matches_user?/2 checks the allowlist for exactly that user", %{tenant: tenant} do
      user_a = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})
      user_b = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(user_a, tenant, "192.168.7.103")

      assert Authenticator.ip_matches_user?("192.168.7.103", user_a.id)
      refute Authenticator.ip_matches_user?("192.168.7.103", user_b.id)
      refute Authenticator.ip_matches_user?("192.168.7.104", user_a.id)
    end
  end

  describe "internal token auth" do
    alias Alternera.Proxy.InternalAuth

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

    test "carries redact_credentials, off unless the token asks for it" do
      token = InternalAuth.issue("tenant-from-token", redact_credentials: true)
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{redact_credentials: true}} =
               Authenticator.authenticate(headers, "127.0.0.1")

      token = InternalAuth.issue("tenant-from-token")
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{redact_credentials: false}} =
               Authenticator.authenticate(headers, "127.0.0.1")
    end

    test "from another machine only a run's login signs in, from its load nodes" do
      token = InternalAuth.issue("tenant-from-token")
      headers = %{"proxy-authorization" => "Internal " <> token}

      refute match?(
               {:ok, nil, %{method: "internal"}},
               Authenticator.authenticate(headers, "10.0.0.9")
             )

      # Refused there, it is still good on a loopback connection.
      assert {:ok, nil, %{method: "internal"}} = Authenticator.authenticate(headers, "127.0.0.1")

      remote =
        InternalAuth.issue("tenant-from-token",
          remote: [{10, 0, 0, 9}],
          run_id: "run-1",
          reusable: true
        )

      headers = %{"proxy-authorization" => "Internal " <> remote}

      assert {:ok, nil, %{method: "internal", tenant_id: tenant_id, run_login: "run-1"}} =
               Authenticator.authenticate(headers, "10.0.0.9")

      assert tenant_id == "tenant-from-token"

      refute match?(
               {:ok, nil, %{method: "internal"}},
               Authenticator.authenticate(headers, "10.0.0.8")
             )

      :ok = InternalAuth.revoke(remote)

      refute match?(
               {:ok, nil, %{method: "internal"}},
               Authenticator.authenticate(headers, "10.0.0.9")
             )
    end

    test "carries the token's trace into auth_info" do
      trace_id = Uniq.UUID.uuid7()
      token = InternalAuth.issue("tenant-from-token", trace_id: trace_id)
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{trace_id: ^trace_id}} =
               Authenticator.authenticate(headers, "127.0.0.1")

      token = InternalAuth.issue("tenant-from-token")
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{trace_id: nil}} = Authenticator.authenticate(headers, "127.0.0.1")
    end

    test "carries the token fetch a token request is into auth_info" do
      fetch = %{profile_id: "profile-1", environment_id: nil}
      token = InternalAuth.issue("tenant-from-token", token_fetch: fetch)
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{token_fetch: ^fetch}} =
               Authenticator.authenticate(headers, "127.0.0.1")

      token = InternalAuth.issue("tenant-from-token")
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{token_fetch: nil}} = Authenticator.authenticate(headers, "127.0.0.1")
    end

    test "carries the environment a replay chose into auth_info" do
      environment_id = Ecto.UUID.generate()
      token = InternalAuth.issue("tenant-from-token", environment: environment_id)
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{chosen_environment: %{id: ^environment_id}}} =
               Authenticator.authenticate(headers, "127.0.0.1")

      token = InternalAuth.issue("tenant-from-token", environment: nil)
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{chosen_environment: %{id: nil}}} =
               Authenticator.authenticate(headers, "127.0.0.1")

      token = InternalAuth.issue("tenant-from-token")
      headers = %{"proxy-authorization" => "Internal " <> token}

      assert {:ok, nil, %{chosen_environment: nil}} =
               Authenticator.authenticate(headers, "127.0.0.1")
    end

    test "the token wins over loopback IP attribution", %{tenant: tenant} do
      # Map 127.0.0.1 to a real tenant via IP auth; the token must still take
      # precedence and name its own tenant, not the IP-mapped one.
      client = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(client, tenant, "127.0.0.1")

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
    alias Alternera.Proxy.InternalAuth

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
        # it), so a legitimate loopback client can still use it.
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

  describe "tenant disabled" do
    defp disable_tenant!(tenant) do
      Ash.update!(tenant, %{disabled: true}, action: :update, authorize?: false)
    end

    defp basic_headers(client, password) do
      credentials = Base.encode64("#{client.username}:#{password}")
      %{"proxy-authorization" => "Basic #{credentials}"}
    end

    test "basic auth is refused for a user of a disabled tenant (uncached)" do
      tenant = create_tenant(%{disabled: true})
      client = create_client(tenant, %{auth_methods: [:password], auth_match: :any})
      password = client.__metadata__[:plaintext_password]

      assert {:error, :authentication_failed} =
               Authenticator.authenticate(basic_headers(client, password))
    end

    test "disabling a tenant revokes an already-cached basic auth entry", %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:password], auth_match: :any})
      password = client.__metadata__[:plaintext_password]
      headers = basic_headers(client, password)

      assert {:ok, _, _} = Authenticator.authenticate(headers)
      disable_tenant!(tenant)
      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)
    end

    test "a cached basic auth entry is refused even when the write-hook never ran",
         %{tenant: tenant} do
      # Simulates a disable committed by ANOTHER node: the flip lands in the
      # database without this node's after_transaction hook firing, so the
      # cached entry survives — the per-request active re-check must catch it.
      client = create_client(tenant, %{auth_methods: [:password], auth_match: :any})
      password = client.__metadata__[:plaintext_password]
      headers = basic_headers(client, password)

      assert {:ok, _, _} = Authenticator.authenticate(headers)

      import Ecto.Query

      {1, _} =
        Alternera.Repo.update_all(
          from(t in "tenants", where: t.id == type(^tenant.id, Ecto.UUID)),
          set: [disabled: true]
        )

      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)
    end

    test "IP auth is refused for a user of a disabled tenant (uncached)" do
      tenant = create_tenant(%{disabled: true})
      client = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(client, tenant, "192.168.9.100")

      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "192.168.9.100")
    end

    test "disabling a tenant drops its cached IP entries immediately", %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(client, tenant, "192.168.9.101")

      assert {:ok, _, _} = Authenticator.authenticate(%{}, "192.168.9.101")
      disable_tenant!(tenant)
      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "192.168.9.101")
    end

    test "re-enabling a tenant restores its IP entries without waiting for the TTL",
         %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(client, tenant, "192.168.9.102")

      assert {:ok, _, _} = Authenticator.authenticate(%{}, "192.168.9.102")
      disabled = disable_tenant!(tenant)
      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "192.168.9.102")

      Ash.update!(disabled, %{disabled: false}, action: :update, authorize?: false)
      assert {:ok, user_id, _} = Authenticator.authenticate(%{}, "192.168.9.102")
      assert user_id == client.id
    end

    test "other tenants' cached entries survive a tenant's invalidation", %{tenant: tenant} do
      other_tenant = create_tenant()
      other_user = create_client(other_tenant, %{auth_methods: [:ip], auth_match: :any})
      _other_ip = create_proxy_ip(other_user, other_tenant, "192.168.9.103")

      victim_user = create_client(tenant, %{auth_methods: [:ip], auth_match: :any})
      _victim_ip = create_proxy_ip(victim_user, tenant, "192.168.9.104")

      assert {:ok, _, _} = Authenticator.authenticate(%{}, "192.168.9.103")
      assert {:ok, _, _} = Authenticator.authenticate(%{}, "192.168.9.104")

      disable_tenant!(tenant)

      assert {:ok, other_id, _} = Authenticator.authenticate(%{}, "192.168.9.103")
      assert other_id == other_user.id
      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "192.168.9.104")
    end
  end

  # Runs `authenticate/2` with this test's ETS cache tables but no database.
  #
  # The table names live in the process dictionary (`start_test_instance/1`),
  # so they are copied across; the tables themselves are `:public`. `$callers`
  # and `$ancestors` are deliberately NOT copied — Ecto's sandbox walks
  # `$callers` to find an owning process, which would hand the child the very
  # connection this helper exists to withhold. Plain `spawn` for the same
  # reason: `Task.async/1` sets `$callers` itself.
  defp authenticate_without_database(headers) do
    inherited =
      Enum.reject(Process.get(), fn {key, _} -> key in [:"$callers", :"$ancestors"] end)

    parent = self()
    ref = make_ref()

    spawn(fn ->
      Enum.each(inherited, fn {key, value} -> Process.put(key, value) end)
      send(parent, {ref, Authenticator.authenticate(headers)})
    end)

    receive do
      {^ref, result} -> result
    after
      5_000 -> flunk("authenticate/2 did not return with the database unavailable")
    end
  end
end
