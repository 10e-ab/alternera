defmodule ReactiveProxyWeb.TestControllerTest do
  @moduledoc """
  Security tests for the TestController endpoints.

  Verifies that:
  1. All endpoints return 403 when test_mode_enabled is false (default)
  2. All endpoints return 401 when no API key / invalid API key is provided
  3. Endpoints work correctly when both test mode is enabled AND a valid API key is used
  """
  use ReactiveProxyWeb.ConnCase, async: false
  import ReactiveProxy.TestHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.TrafficRepo

  # All test API routes grouped by HTTP method
  @post_routes [
    {"/api/test/tenants/:id/configure", %{"protocol" => "http"}},
    {"/api/test/tenants/:id/reset", %{}},
    {"/api/test/tenants/:id/passthrough", %{"hosts" => ["example.com"]}},
    {"/api/test/tenants/:id/passthrough/clear", %{}},
    {"/api/test/tenants/:id/test-identities", %{}},
    {"/api/test/metrics/enable", %{}},
    {"/api/test/metrics/disable", %{}},
    {"/api/test/routing-rules/compile-and-activate", %{"tenant_id" => "fake"}},
    {"/api/test/routing-rules/deactivate-compiled", %{"tenant_id" => "fake"}},
    {"/api/test/auth/clear-rate-limit", %{"ip" => "127.0.0.1"}},
    {"/api/test/auth/invalidate-proxy-user-cache", %{}},
    {"/api/test/auth/force-refresh-ip-cache", %{}},
    {"/api/test/rate-limiting/pause", %{"tenant_id" => "fake", "traffic_type" => "http"}},
    {"/api/test/rate-limiting/resume", %{"tenant_id" => "fake", "traffic_type" => "http"}},
    {"/api/test/passthrough-stats/flush", %{}}
  ]

  @get_routes [
    "/api/test/metrics/report",
    "/api/test/exchanges",
    "/api/test/exchanges/00000000-0000-0000-0000-000000000000",
    "/api/test/routing-rules/evaluation-mode?tenant_id=fake",
    "/api/test/routing-rules/compilation-status?tenant_id=fake",
    "/api/test/routing-rules/engine-stats",
    "/api/test/rate-limiting/stats?tenant_id=fake&traffic_type=http",
    "/api/test/rule-executions?tenant_id=fake",
    "/api/test/tenants/00000000-0000-0000-0000-000000000000/ca"
  ]

  setup do
    tenant = create_tenant()
    user = create_user()
    # The key's role is capped by its user's role in the tenant on every call.
    create_membership(user, tenant, :tenant_admin)

    api_key =
      ReactiveProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        user_id: user.id,
        name: "Test Controller Security Key",
        role: :tenant_admin,
        expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    raw_key = api_key.__metadata__.plaintext_api_key

    %{tenant: tenant, api_key: api_key, raw_key: raw_key}
  end

  describe "test_mode_enabled=false blocks all endpoints" do
    setup do
      # test.exs sets test_mode_enabled: true, so we must explicitly disable it
      original = Application.get_env(:reactive_proxy, :test_mode_enabled)
      Application.put_env(:reactive_proxy, :test_mode_enabled, false)

      on_exit(fn ->
        Application.put_env(:reactive_proxy, :test_mode_enabled, original)
      end)

      :ok
    end

    test "POST endpoints return 403", %{conn: conn, raw_key: raw_key, tenant: tenant} do
      for {path, body} <- @post_routes do
        path = String.replace(path, ":id", tenant.id)

        response =
          conn
          |> put_req_header("authorization", "Bearer #{raw_key}")
          |> put_req_header("content-type", "application/json")
          |> post(path, body)

        assert response.status == 403,
               "Expected 403 for POST #{path}, got #{response.status}"

        assert Jason.decode!(response.resp_body)["error"] == "Test mode not enabled"
      end
    end

    test "GET endpoints return 403", %{conn: conn, raw_key: raw_key} do
      for path <- @get_routes do
        response =
          conn
          |> put_req_header("authorization", "Bearer #{raw_key}")
          |> get(path)

        assert response.status == 403,
               "Expected 403 for GET #{path}, got #{response.status}"

        assert Jason.decode!(response.resp_body)["error"] == "Test mode not enabled"
      end
    end
  end

  describe "missing API key returns 401" do
    # test_mode_enabled is already true in config/test.exs

    test "POST endpoints return 401 without API key", %{conn: conn, tenant: tenant} do
      for {path, body} <- @post_routes do
        path = String.replace(path, ":id", tenant.id)

        response =
          conn
          |> put_req_header("content-type", "application/json")
          |> post(path, body)

        assert response.status == 401,
               "Expected 401 for POST #{path} without API key, got #{response.status}"
      end
    end

    test "GET endpoints return 401 without API key", %{conn: conn} do
      for path <- @get_routes do
        response =
          conn
          |> get(path)

        assert response.status == 401,
               "Expected 401 for GET #{path} without API key, got #{response.status}"
      end
    end

    test "invalid API key returns 401", %{conn: conn} do
      response =
        conn
        |> put_req_header("authorization", "Bearer apikey_invalid_key_12345")
        |> get("/api/test/metrics/report")

      assert response.status == 401
    end
  end

  describe "authenticated requests with test mode enabled" do
    # test_mode_enabled is already true in config/test.exs

    test "GET tenant ca returns the tenant's active interception CA", %{
      conn: conn,
      raw_key: raw_key,
      tenant: tenant
    } do
      # A containerised test client must trust this CA or every TLS request
      # through the proxy dies with certificate_unknown (037).
      pem = "-----BEGIN CERTIFICATE-----\nMIIBfakeCA\n-----END CERTIFICATE-----\n"

      cert =
        ReactiveProxy.SSL.TenantCertificate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "CA for #{tenant.id}",
            ca_cert_pem: pem,
            organization: "Test",
            common_name: "Test CA"
          },
          tenant: tenant.id,
          actor: ReactiveProxy.SystemActor.new()
        )
        |> Ash.create!()
        |> Ash.Changeset.for_update(:activate, %{},
          tenant: tenant.id,
          actor: ReactiveProxy.SystemActor.new()
        )
        |> Ash.update!()

      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/test/tenants/#{tenant.id}/ca")

      assert response.status == 200
      body = Jason.decode!(response.resp_body)
      assert body["certificate"] =~ "BEGIN CERTIFICATE"
      assert body["certificate"] == cert.ca_cert_pem
      # Public PEM only: the CA private key is never served.
      refute body["certificate"] =~ "PRIVATE KEY"
      refute Map.has_key?(body, "private_key")
    end

    test "GET tenant ca answers null when the tenant has no active CA", %{
      conn: conn,
      raw_key: raw_key,
      tenant: tenant
    } do
      # Not an error: an un-intercepted tenant needs no extra trust, and the
      # runner has to be able to tell that apart from a failure.
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/test/tenants/#{tenant.id}/ca")

      assert response.status == 200, "got #{response.status}: #{response.resp_body}"
      assert Jason.decode!(response.resp_body)["certificate"] == nil
    end

    test "GET engine-stats returns 200 with valid API key", %{conn: conn, raw_key: raw_key} do
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/test/routing-rules/engine-stats")

      assert response.status == 200
      body = Jason.decode!(response.resp_body)
      assert body["success"] == true
      assert is_map(body["stats"])
    end

    test "GET evaluation-mode returns 200 with valid tenant_id", %{
      conn: conn,
      raw_key: raw_key,
      tenant: tenant
    } do
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/test/routing-rules/evaluation-mode?tenant_id=#{tenant.id}")

      assert response.status == 200
      body = Jason.decode!(response.resp_body)
      assert body["success"] == true
      assert body["mode"] == "interpreted"
    end

    test "POST clear-auth-rate-limit returns 200", %{conn: conn, raw_key: raw_key} do
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/test/auth/clear-rate-limit", %{"ip" => "127.0.0.99"})

      assert response.status == 200
      body = Jason.decode!(response.resp_body)
      assert body["success"] == true
    end

    test "POST invalidate-proxy-user-cache returns 200", %{conn: conn, raw_key: raw_key} do
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/test/auth/invalidate-proxy-user-cache", %{})

      assert response.status == 200
      body = Jason.decode!(response.resp_body)
      assert body["success"] == true
    end

    test "POST deactivate-compiled returns 200", %{conn: conn, raw_key: raw_key, tenant: tenant} do
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/test/routing-rules/deactivate-compiled", %{"tenant_id" => tenant.id})

      assert response.status == 200
      body = Jason.decode!(response.resp_body)
      assert body["success"] == true
      assert body["mode"] == "interpreted"
    end

    test "GET rule-executions returns 200", %{conn: conn, raw_key: raw_key, tenant: tenant} do
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/test/rule-executions?tenant_id=#{tenant.id}")

      assert response.status == 200
      body = Jason.decode!(response.resp_body)
      assert body["success"] == true
      assert is_list(body["executions"])
    end

    test "GET rate-limiting stats returns 200", %{conn: conn, raw_key: raw_key, tenant: tenant} do
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/test/rate-limiting/stats?tenant_id=#{tenant.id}&traffic_type=http")

      assert response.status == 200
      body = Jason.decode!(response.resp_body)
      assert body["success"] == true
    end

    test "tenant access verification blocks cross-tenant configure", %{
      conn: conn,
      raw_key: raw_key
    } do
      other_tenant = create_tenant()

      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/test/tenants/#{other_tenant.id}/configure", %{"protocol" => "http"})

      assert response.status == 403
      body = Jason.decode!(response.resp_body)
      assert body["error"] == "Tenant access denied"
    end

    test "missing required parameters return 400", %{conn: conn, raw_key: raw_key} do
      # POST compile-and-activate without tenant_id
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/test/routing-rules/compile-and-activate", %{})

      assert response.status == 400

      # POST clear-rate-limit without ip
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/test/auth/clear-rate-limit", %{})

      assert response.status == 400

      # GET evaluation-mode without tenant_id
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/test/routing-rules/evaluation-mode")

      assert response.status == 400
    end

    test "invalid traffic_type returns 400", %{conn: conn, raw_key: raw_key, tenant: tenant} do
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/test/rate-limiting/pause", %{
          "tenant_id" => tenant.id,
          "traffic_type" => "invalid"
        })

      assert response.status == 400
      assert Jason.decode!(response.resp_body)["error"] =~ "Invalid traffic_type"
    end
  end

  describe "tenant and role (OperationalApiAccess)" do
    setup do
      # Exchange reads hit TrafficRepo, which ConnCase does not sandbox.
      traffic_pid = Sandbox.start_owner!(TrafficRepo, shared: true)
      on_exit(fn -> Sandbox.stop_owner(traffic_pid) end)
      %{other_tenant: create_tenant()}
    end

    test "a key reads another tenant's exchanges only where its user holds a role", %{
      conn: conn,
      tenant: tenant,
      other_tenant: other_tenant
    } do
      {conn, user} = member_key(conn, tenant, :log_viewer)
      path = "/api/test/exchanges?tenant_id=#{other_tenant.id}"

      refused = get(conn, path)
      create_membership(user, other_tenant, :log_viewer)
      allowed = get(conn, path)

      assert {refused.status, allowed.status} == {403, 200}
    end

    test "endpoints naming a tenant refuse one the key's user has no role in", %{
      conn: conn,
      raw_key: raw_key,
      other_tenant: other_tenant
    } do
      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")

      id = other_tenant.id

      gets =
        for path <- [
              "/api/test/exchanges?tenant_id=#{id}",
              "/api/test/rule-executions?tenant_id=#{id}",
              "/api/test/routing-rules/evaluation-mode?tenant_id=#{id}",
              "/api/test/routing-rules/compilation-status?tenant_id=#{id}",
              "/api/test/rate-limiting/stats?tenant_id=#{id}&traffic_type=http",
              "/api/test/tenants/#{id}/ca"
            ],
            do: {path, get(conn, path).status}

      body = %{"tenant_id" => id, "traffic_type" => "http"}

      posts =
        for path <- [
              "/api/test/routing-rules/compile-and-activate",
              "/api/test/routing-rules/deactivate-compiled",
              "/api/test/rate-limiting/pause",
              "/api/test/rate-limiting/resume",
              "/api/test/auth/force-refresh-ip-cache",
              "/api/test/tenants/#{id}/passthrough/clear",
              "/api/test/tenants/#{id}/test-identities"
            ],
            do: {path, post(conn, path, body).status}

      assert Enum.reject(gets ++ posts, &match?({_, 403}, &1)) == []
    end

    test "a key reaches another tenant where its user is tenant_admin", %{
      conn: conn,
      tenant: tenant,
      other_tenant: other_tenant
    } do
      {conn, user} = member_key(conn, tenant, :tenant_admin)
      create_membership(user, other_tenant, :tenant_admin)

      response = post(conn, "/api/test/tenants/#{other_tenant.id}/passthrough/clear", %{})

      assert response.status == 200, response.resp_body
    end

    test "a test_admin key mints identities but cannot change tenant settings", %{
      conn: conn,
      tenant: tenant
    } do
      {conn, _user} = member_key(conn, tenant, :test_admin)

      settings = post(conn, "/api/test/tenants/#{tenant.id}/passthrough/clear", %{})
      mint = post(conn, "/api/test/tenants/#{tenant.id}/test-identities", %{})

      assert {settings.status, mint.status} == {403, 200}
      assert Jason.decode!(settings.resp_body)["error"] == "Insufficient role"
    end

    test "a tenant_admin key whose user was demoted cannot compile rules", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_user()
      membership = create_membership(user, tenant, :tenant_admin)
      key = create_api_key(user, tenant, %{role: :tenant_admin})
      Ash.update!(membership, %{role: :test_admin}, authorize?: false)

      response =
        conn
        |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
        |> post("/api/test/routing-rules/deactivate-compiled", %{"tenant_id" => tenant.id})

      assert response.status == 403
    end
  end

  # A member of `tenant` holding `role`, with a key bound to `tenant` of the
  # same role.
  defp member_key(conn, tenant, role) do
    user = create_user()
    create_membership(user, tenant, role)
    key = create_api_key(user, tenant, %{role: role})

    {put_req_header(conn, "authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}"),
     user}
  end

  describe "POST /api/test/auth/force-refresh-ip-cache" do
    # These run against the application-wide `:proxy_ip_cache` (the controller
    # reads the same table `Authenticator` does), so they leave it empty rather
    # than populated from rows this test's sandbox rolled back.
    setup do
      on_exit(fn ->
        if :ets.whereis(:proxy_ip_cache) != :undefined do
          :ets.delete_all_objects(:proxy_ip_cache)
        end
      end)

      :ok
    end

    test "a seeded address authenticates with the proxy user the database names",
         %{conn: conn, raw_key: raw_key, tenant: tenant} do
      proxy_user =
        create_proxy_user(tenant, %{
          auth_methods: [:ip],
          auth_match: :any,
          display_name: "Seeded IP User",
          rule_version: 3
        })

      _ip = create_proxy_ip(proxy_user, tenant, "198.51.100.7")

      response =
        force_refresh_ip_cache(conn, raw_key, %{
          "ip_address" => "198.51.100.7",
          "proxy_user_id" => proxy_user.id,
          "tenant_id" => tenant.id
        })

      assert response.status == 200

      assert {:ok, user_id, auth_info} = Authenticator.authenticate(%{}, "198.51.100.7")
      assert user_id == proxy_user.id
      assert auth_info.method == "ip"
      assert auth_info.tenant_id == tenant.id
      assert auth_info.display_name == "Seeded IP User"
      assert auth_info.rule_version == 3
    end

    test "the reset drops cached entries so the next lookup reloads from the database",
         %{conn: conn, raw_key: raw_key, tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(proxy_user, tenant, "198.51.100.8")

      assert {:ok, _user_id, _auth_info} = Authenticator.authenticate(%{}, "198.51.100.8")

      # Delete behind Ash's back: the resource's own write hook would clear the
      # cache for us, and the endpoint is what this test is about.
      ReactiveProxy.Repo.query!("DELETE FROM proxy_ip_addresses WHERE ip_address = $1", [
        "198.51.100.8"
      ])

      response = force_refresh_ip_cache(conn, raw_key, %{})
      assert response.status == 200

      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "198.51.100.8")
    end

    test "seeding an address with no active allowlist row is refused",
         %{conn: conn, raw_key: raw_key, tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})

      response =
        force_refresh_ip_cache(conn, raw_key, %{
          "ip_address" => "198.51.100.9",
          "proxy_user_id" => proxy_user.id,
          "tenant_id" => tenant.id
        })

      assert response.status == 422
      assert Jason.decode!(response.resp_body)["error"] =~ "198.51.100.9"

      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "198.51.100.9")
    end

    test "seeding an address allowlisted for another proxy user is refused",
         %{conn: conn, raw_key: raw_key, tenant: tenant} do
      owner = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      other = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(owner, tenant, "198.51.100.10")

      response =
        force_refresh_ip_cache(conn, raw_key, %{
          "ip_address" => "198.51.100.10",
          "proxy_user_id" => other.id,
          "tenant_id" => tenant.id
        })

      assert response.status == 422

      # The address still resolves to the user the database names.
      assert {:ok, user_id, _auth_info} = Authenticator.authenticate(%{}, "198.51.100.10")
      assert user_id == owner.id
    end
  end

  defp force_refresh_ip_cache(conn, raw_key, body) do
    conn
    |> put_req_header("authorization", "Bearer #{raw_key}")
    |> put_req_header("content-type", "application/json")
    |> post("/api/test/auth/force-refresh-ip-cache", body)
  end
end
