defmodule AlterneraProxyWeb.TestControllerTest do
  @moduledoc """
  Security tests for the TestController endpoints.

  Verifies that:
  1. All endpoints return 403 when test_mode_enabled is false (default)
  2. All endpoints return 401 when no API key / invalid API key is provided
  3. Endpoints work correctly when both test mode is enabled AND a valid API key is used
  """
  use AlterneraProxyWeb.ConnCase, async: false
  import Ecto.Query, only: [from: 2]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Proxy.AuthRateLimiter
  alias AlterneraProxy.Proxy.HttpExchangeRecorder
  alias AlterneraProxy.Proxy.RecordingRetry
  alias AlterneraProxy.TrafficRepo
  alias Ecto.Adapters.SQL.Sandbox

  # All test API routes grouped by HTTP method
  @post_routes [
    {"/api/test/tenants/:id/configure", %{"protocol" => "http"}},
    {"/api/test/tenants/:id/reset", %{}},
    {"/api/test/tenants/:id/passthrough", %{"hosts" => ["example.com"]}},
    {"/api/test/tenants/:id/passthrough/clear", %{}},
    {"/api/test/tenants/:id/test-identities", %{}},
    {"/api/test/metrics/enable", %{}},
    {"/api/test/metrics/disable", %{}},
    {"/api/test/pipelines/compile-and-activate", %{"tenant_id" => "fake"}},
    {"/api/test/pipelines/deactivate-compiled", %{"tenant_id" => "fake"}},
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
    "/api/test/pipelines/evaluation-mode?tenant_id=fake",
    "/api/test/pipelines/compilation-status?tenant_id=fake",
    "/api/test/pipelines/engine-stats",
    "/api/test/rate-limiting/stats?tenant_id=fake&traffic_type=http",
    "/api/test/pipeline-executions?tenant_id=fake",
    "/api/test/tenants/00000000-0000-0000-0000-000000000000/ca"
  ]

  setup do
    tenant = create_tenant()
    user = create_user()
    # The key's role is capped by its user's role in the tenant on every call.
    create_membership(user, tenant, :tenant_admin)

    api_key =
      AlterneraProxy.Accounts.ApiKey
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
      original = Application.get_env(:alternera_proxy, :test_mode_enabled)
      Application.put_env(:alternera_proxy, :test_mode_enabled, false)

      on_exit(fn ->
        Application.put_env(:alternera_proxy, :test_mode_enabled, original)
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
        AlterneraProxy.SSL.TenantCertificate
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
          actor: AlterneraProxy.SystemActor.new()
        )
        |> Ash.create!()
        |> Ash.Changeset.for_update(:activate, %{},
          tenant: tenant.id,
          actor: AlterneraProxy.SystemActor.new()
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
        |> get("/api/test/pipelines/engine-stats")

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
        |> get("/api/test/pipelines/evaluation-mode?tenant_id=#{tenant.id}")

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
        |> post("/api/test/pipelines/deactivate-compiled", %{"tenant_id" => tenant.id})

      assert response.status == 200
      body = Jason.decode!(response.resp_body)
      assert body["success"] == true
      assert body["mode"] == "interpreted"
    end

    test "GET pipeline-executions returns 200", %{conn: conn, raw_key: raw_key, tenant: tenant} do
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/test/pipeline-executions?tenant_id=#{tenant.id}")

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
        |> post("/api/test/pipelines/compile-and-activate", %{})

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
        |> get("/api/test/pipelines/evaluation-mode")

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

  # Spec 054: the trace (`Proxy.TraceContext`) on the exchange JSON and as a
  # filter.
  describe "GET /api/test/exchanges and the trace" do
    setup %{tenant: tenant} do
      traffic_pid = Sandbox.start_owner!(TrafficRepo, shared: true)
      on_exit(fn -> Sandbox.stop_owner(traffic_pid) end)

      now = DateTime.utc_now()
      root = Uniq.UUID.uuid7()
      call = Uniq.UUID.uuid7()
      untraced = Uniq.UUID.uuid7()

      row = fn id, extra ->
        HttpExchangeRecorder.attrs_to_db_record(
          Map.merge(
            %{
              tenant_id: tenant.id,
              method: "GET",
              url: "https://trace.test/#{id}",
              status_code: 200,
              requested_at: now
            },
            extra
          ),
          id,
          now
        )
      end

      rows = [
        row.(root, %{}),
        row.(call, %{trace_id: root, parent_exchange_id: root}),
        row.(untraced, %{})
      ]

      {:ok, 3} =
        RecordingRetry.insert_classified("http_exchanges", rows, repo: TrafficRepo)

      %{root: root, call: call, untraced: untraced}
    end

    defp exchanges(conn, raw_key, tenant, query) do
      conn
      |> put_req_header("authorization", "Bearer #{raw_key}")
      |> get("/api/test/exchanges?tenant_id=#{tenant.id}&" <> query)
      |> json_response(200)
      |> Map.fetch!("exchanges")
    end

    test "trace_id finds the trace's members; each row carries its trace", ctx do
      hex = String.replace(ctx.root, "-", "")
      found = exchanges(ctx.conn, ctx.raw_key, ctx.tenant, "trace_id=#{hex}")

      assert found |> Enum.map(& &1["id"]) |> Enum.sort() == Enum.sort([ctx.root, ctx.call])
      assert Enum.all?(found, &(&1["effective_trace_id"] == hex))

      by_id = Map.new(found, &{&1["id"], &1})
      assert by_id[ctx.root]["trace_id"] == nil
      assert by_id[ctx.call]["trace_id"] == ctx.root
    end

    test "an invalid trace_id finds nothing", ctx do
      assert exchanges(ctx.conn, ctx.raw_key, ctx.tenant, "trace_id=nope") == []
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
              "/api/test/pipeline-executions?tenant_id=#{id}",
              "/api/test/pipelines/evaluation-mode?tenant_id=#{id}",
              "/api/test/pipelines/compilation-status?tenant_id=#{id}",
              "/api/test/rate-limiting/stats?tenant_id=#{id}&traffic_type=http",
              "/api/test/tenants/#{id}/ca"
            ],
            do: {path, get(conn, path).status}

      body = %{"tenant_id" => id, "traffic_type" => "http"}

      posts =
        for path <- [
              "/api/test/pipelines/compile-and-activate",
              "/api/test/pipelines/deactivate-compiled",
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

    test "a low-role key cannot reset the IP cache for the whole installation", %{
      conn: conn,
      tenant: tenant,
      raw_key: raw_key
    } do
      # No tenant_id, so nothing names a tenant to be judged in — but
      # `Authenticator.clear_ip_cache/0` empties every tenant's entries and the
      # per-IP auth rate limits with them. The call is judged installation-wide
      # instead of waved through, so the key's own tenant has to trust it with
      # `tenant_admin`.
      {viewer_conn, _user} = member_key(conn, tenant, :log_viewer)

      refused = post(viewer_conn, "/api/test/auth/force-refresh-ip-cache", %{})

      assert refused.status == 403
      assert Jason.decode!(refused.resp_body)["error"] == "Insufficient role"

      # The same call from a tenant_admin key still goes through: the gate is a
      # role bar, not a ban on the reset.
      allowed =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/test/auth/force-refresh-ip-cache", %{})

      assert allowed.status == 200, allowed.resp_body
    end

    test "a low-role key cannot lift an address's failed-authentication block", %{
      conn: conn,
      tenant: tenant,
      raw_key: raw_key
    } do
      # `AuthRateLimiter` is keyed on client address, so the block is not the
      # caller's tenant's to lift — the same reason `reset-rate-limits` will
      # not touch the table at all. Judged installation-wide, at the bar
      # `force-refresh-ip-cache` uses.
      {viewer_conn, _user} = member_key(conn, tenant, :log_viewer)
      body = %{"ip" => "203.0.113.64"}

      refused = post(viewer_conn, "/api/test/auth/clear-rate-limit", body)

      assert refused.status == 403
      assert Jason.decode!(refused.resp_body)["error"] == "Insufficient role"

      allowed =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/test/auth/clear-rate-limit", body)

      assert allowed.status == 200, allowed.resp_body
    end

    test "a low-role key cannot switch the installation's metrics collection", %{
      conn: conn,
      tenant: tenant,
      raw_key: raw_key
    } do
      # One switch for every tenant: `disable` detaches the telemetry handlers
      # all of them feed and writes the off state to `:persistent_term`, so it
      # outlives the call, and nothing in the UI turns it back on. `enable` is
      # no gentler — it resets the metrics, discarding the running window.
      {viewer_conn, _user} = member_key(conn, tenant, :log_viewer)

      for path <- ["/api/test/metrics/enable", "/api/test/metrics/disable"] do
        response = post(viewer_conn, path, %{})

        assert response.status == 403, "#{path} let a log_viewer key through"
        assert Jason.decode!(response.resp_body)["error"] == "Insufficient role"
      end

      # A tenant_admin key still gets through: the gate is a role bar, not a
      # ban. `disable` rather than `enable` on purpose — disabled is the
      # suite's baseline, since collection left on keeps the queue sampler
      # calling into whatever holds the AcceptWorkerSupervisor name for the
      # rest of the run. This lands where it started.
      allowed =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/test/metrics/disable", %{})

      assert allowed.status == 200, allowed.resp_body
    end

    test "a tenant_admin key whose user was demoted cannot deactivate compiled pipelines", %{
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
        |> post("/api/test/pipelines/deactivate-compiled", %{"tenant_id" => tenant.id})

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

  describe "POST /api/test/auth/invalidate-proxy-user-cache" do
    setup do
      # Isolated cache tables for this test process. The action runs inline in
      # the test process, so it reaches them through `Authenticator`'s
      # accessors — an endpoint that named `:proxy_ip_cache` literally would
      # act on the global table instead and none of these assertions would
      # hold.
      Authenticator.start_test_instance(self())
      :ok
    end

    test "without proxy_user_id drops every cached basic-auth decision", %{
      conn: conn,
      raw_key: raw_key,
      tenant: tenant
    } do
      proxy_user = create_proxy_user(tenant, %{auth_methods: [:password], auth_match: :any})
      password = proxy_user.__metadata__[:plaintext_password]
      credentials = Base.encode64("#{proxy_user.username}:#{password}")
      headers = %{"proxy-authorization" => "Basic #{credentials}"}

      assert {:ok, _user_id, _info} = Authenticator.authenticate(headers)

      assert :ets.info(Authenticator.auth_table_name(), :size) > 0,
             "precondition: the verification is cached"

      response = post_invalidate(conn, raw_key, %{})

      assert response.status == 200, "got #{response.status}: #{response.resp_body}"
      assert Jason.decode!(response.resp_body)["success"] == true

      assert :ets.info(Authenticator.auth_table_name(), :size) == 0,
             "the basic-auth cache is what \"invalidates all\" has to empty"
    end

    test "without proxy_user_id reloads the IP cache instead of emptying it", %{
      conn: conn,
      raw_key: raw_key,
      tenant: tenant
    } do
      revoked = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      kept = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      revoked_ip = create_proxy_ip(revoked, tenant, "203.0.113.10")
      _kept_ip = create_proxy_ip(kept, tenant, "203.0.113.11")

      assert {:ok, _, _} = Authenticator.authenticate(%{}, "203.0.113.10")
      assert {:ok, _, _} = Authenticator.authenticate(%{}, "203.0.113.11")

      # Deactivate the way another node's write looks from here: the row
      # changes, this node's ETS entry does not. Going through Ash would fire
      # the local invalidation hook and mask what this endpoint is for.
      {1, _} =
        AlterneraProxy.Repo.update_all(
          from(ip in "proxy_ip_addresses", where: ip.id == type(^revoked_ip.id, :binary_id)),
          set: [active: false]
        )

      assert {:ok, _, _} = Authenticator.authenticate(%{}, "203.0.113.10"),
             "precondition: the revoked IP is still served from the stale cache"

      assert post_invalidate(conn, raw_key, %{}).status == 200

      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "203.0.113.10")

      # Reloaded, not emptied: an emptied table refuses every IP-authenticated
      # client until the TTL expires, because the miss path will not reload
      # while `:last_refresh` is fresh.
      assert {:ok, _, _} = Authenticator.authenticate(%{}, "203.0.113.11"),
             "an untouched user must keep authenticating across the invalidation"
    end

    test "without proxy_user_id keeps the refresh marker, so the next refresh is not a cold start",
         %{conn: conn, raw_key: raw_key, tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(proxy_user, tenant, "203.0.113.20")

      # One miss forces the first full load, which is what writes
      # `:last_refresh`; the per-user reload the create hook runs does not.
      assert {:error, _} = Authenticator.authenticate(%{}, "203.0.113.99")

      assert [{:last_refresh, _}] = :ets.lookup(Authenticator.ip_table_name(), :last_refresh),
             "precondition: the cache is warm"

      on_exit(fn -> AuthRateLimiter.clear("203.0.113.20") end)
      AuthRateLimiter.clear("203.0.113.20")
      AuthRateLimiter.record_failure("203.0.113.20")

      assert AuthRateLimiter.get_failure_count("203.0.113.20") == 1,
             "precondition: the rate limiter is running and counting"

      assert post_invalidate(conn, raw_key, %{}).status == 200

      assert [{:last_refresh, _}] = :ets.lookup(Authenticator.ip_table_name(), :last_refresh),
             "dropping the marker would make the next refresh a false cold start"

      # Provoke that next refresh. With the marker intact it is a no-op; with
      # the marker gone it reloads the whole table and clears the rate-limit
      # counter of every cached IP.
      assert {:error, _} = Authenticator.authenticate(%{}, "203.0.113.98")

      assert AuthRateLimiter.get_failure_count("203.0.113.20") == 1,
             "a cold start would have cleared this legitimate rate-limit counter"
    end

    test "with proxy_user_id re-resolves only that user's IP entries", %{
      conn: conn,
      raw_key: raw_key,
      tenant: tenant
    } do
      revoked = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      kept = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      revoked_ip = create_proxy_ip(revoked, tenant, "203.0.113.30")
      _kept_ip = create_proxy_ip(kept, tenant, "203.0.113.31")

      assert {:error, _} = Authenticator.authenticate(%{}, "203.0.113.99")
      assert {:ok, _, _} = Authenticator.authenticate(%{}, "203.0.113.30")
      assert {:ok, _, _} = Authenticator.authenticate(%{}, "203.0.113.31")

      {1, _} =
        AlterneraProxy.Repo.update_all(
          from(ip in "proxy_ip_addresses", where: ip.id == type(^revoked_ip.id, :binary_id)),
          set: [active: false]
        )

      assert post_invalidate(conn, raw_key, %{"proxy_user_id" => revoked.id}).status == 200

      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "203.0.113.30")
      assert {:ok, _, _} = Authenticator.authenticate(%{}, "203.0.113.31")

      assert [{:last_refresh, _}] = :ets.lookup(Authenticator.ip_table_name(), :last_refresh),
             "the targeted branch has no business touching the refresh marker either"
    end

    test "leaves the application-wide tables alone while a test instance is active", %{
      conn: conn,
      raw_key: raw_key
    } do
      # The action must go through `Authenticator`'s table accessors. Naming
      # `:proxy_ip_cache` literally reached past this process's isolated tables
      # and mutated the global one — invisible to the caller, and destructive
      # to whatever was actually serving traffic.
      global = :proxy_ip_cache
      assert :ets.whereis(global) != :undefined, "precondition: the global table exists"

      previous = :ets.lookup(global, :last_refresh)

      on_exit(fn ->
        :ets.delete(global, :last_refresh)
        Enum.each(previous, &:ets.insert(global, &1))
      end)

      marker = System.monotonic_time(:millisecond)
      :ets.insert(global, {:last_refresh, marker})

      assert post_invalidate(conn, raw_key, %{}).status == 200

      assert :ets.lookup(global, :last_refresh) == [{:last_refresh, marker}]
    end

    test "answers 503 when there are no cache tables to invalidate", %{
      conn: conn,
      raw_key: raw_key
    } do
      # Unreachable while the application is up — init_cache/0 creates the
      # tables at boot — but reporting success for an invalidation that never
      # happened is the failure mode this whole endpoint was fixed for.
      # Deleting this process's isolated tables leaves the accessors pointing
      # at references that no longer resolve, which is what a missing table
      # looks like from inside.
      :ets.delete(Authenticator.auth_table_name())
      :ets.delete(Authenticator.ip_table_name())

      response = post_invalidate(conn, raw_key, %{})

      assert response.status == 503
      assert Jason.decode!(response.resp_body)["error"] =~ "not available"
    end

    test "rejects a proxy_user_id that is not a string", %{conn: conn, raw_key: raw_key} do
      response = post_invalidate(conn, raw_key, %{"proxy_user_id" => 42})

      assert response.status == 400
      assert Jason.decode!(response.resp_body)["error"] =~ "proxy_user_id"
    end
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
          compiled_pipelines_version: 3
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
      assert auth_info.compiled_pipelines_version == 3
    end

    test "the reset drops cached entries so the next lookup reloads from the database",
         %{conn: conn, raw_key: raw_key, tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(proxy_user, tenant, "198.51.100.8")

      assert {:ok, _user_id, _auth_info} = Authenticator.authenticate(%{}, "198.51.100.8")

      # Delete behind Ash's back: the resource's own write hook would clear the
      # cache for us, and the endpoint is what this test is about.
      AlterneraProxy.Repo.query!("DELETE FROM proxy_ip_addresses WHERE ip_address = $1", [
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

  describe "POST /api/test/auth/force-refresh-ip-cache (isolated cache tables)" do
    setup do
      # Isolated cache tables for this test process. The action runs inline in
      # the test process, so it reaches them through `Authenticator`'s
      # accessors — an endpoint that named `:proxy_ip_cache` literally would
      # act on the global table instead and none of these assertions would
      # hold.
      Authenticator.start_test_instance(self())
      :ok
    end

    test "the reset drops an entry whose row was deactivated behind the cache's back",
         %{conn: conn, raw_key: raw_key, tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(proxy_user, tenant, "203.0.113.40")

      assert {:ok, _, _} = Authenticator.authenticate(%{}, "203.0.113.40")

      # Deactivate the way another node's write looks from here: the row
      # changes, this node's ETS entry does not. Going through Ash would fire
      # the local invalidation hook and mask what this endpoint is for.
      set_ip_active("203.0.113.40", false)

      # match?/2, not `assert pattern = value, "message"`: the custom-message
      # form of assert/2 does not rewrite the pattern the way assert/1 does, so
      # a failed match raises a bare MatchError and this diagnostic is never
      # reached. Same reasoning as TestHelpers.assert_eventually/2.
      assert match?({:ok, _, _}, Authenticator.authenticate(%{}, "203.0.113.40")),
             "precondition: the revoked IP is still served from the stale cache"

      assert force_refresh_ip_cache(conn, raw_key, %{}).status == 200

      assert {:error, :authentication_failed} = Authenticator.authenticate(%{}, "203.0.113.40")
    end

    test "the reset alone picks up a row activated behind the cache's back",
         %{conn: conn, raw_key: raw_key, tenant: tenant} do
      proxy_user =
        create_proxy_user(tenant, %{
          auth_methods: [:ip],
          auth_match: :any,
          mock_version: 4,
          spy_version: 5,
          compiled_pipelines_version: 6
        })

      _ip = create_proxy_ip(proxy_user, tenant, "203.0.113.41", %{active: false})

      # One miss forces the first full load, which is what writes
      # `:last_refresh` — and with it the staleness this endpoint exists to
      # break. The per-user reload the create hook runs does not write it.
      assert {:error, _} = Authenticator.authenticate(%{}, "203.0.113.99")

      set_ip_active("203.0.113.41", true)

      assert match?(
               {:error, :authentication_failed},
               Authenticator.authenticate(%{}, "203.0.113.41")
             ),
             "precondition: the miss path will not reload while `:last_refresh` is fresh"

      # No `ip_address` in the body: the reset on its own has to be enough.
      assert force_refresh_ip_cache(conn, raw_key, %{}).status == 200

      # The entry has to carry everything a lookup reads, not just the three
      # fields the old hand-written tuple had: `authenticate/2` matches a
      # nine-element tuple and resolves the user's methods and match policy
      # out of it.
      assert {:ok, user_id, info} = Authenticator.authenticate(%{}, "203.0.113.41")
      assert user_id == proxy_user.id
      assert info.method == "ip"
      assert info.tenant_id == tenant.id
      assert info.display_name == proxy_user.display_name

      # The version pins decide which compiled mocks, spies and pipelines the
      # exchange is served against, so an entry that reloaded without them
      # authenticates and then behaves as a different proxy user.
      assert info.mock_version == 4
      assert info.spy_version == 5
      assert info.compiled_pipelines_version == 6
    end

    test "a seeded reload writes to the isolated table, not the application-wide one",
         %{conn: conn, raw_key: raw_key, tenant: tenant} do
      # The reset goes through `clear_ip_cache/0`; seeding goes through
      # `reload_ip_entry/1`, which resolves the table separately. Only an empty
      # body was posted here before, so nothing pinned that second accessor.
      proxy_user = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(proxy_user, tenant, "203.0.113.45")

      response =
        force_refresh_ip_cache(conn, raw_key, %{
          "ip_address" => "203.0.113.45",
          "proxy_user_id" => proxy_user.id,
          "tenant_id" => tenant.id
        })

      assert response.status == 200, "got #{response.status}: #{response.resp_body}"

      assert {:ok, user_id, _info} = Authenticator.authenticate(%{}, "203.0.113.45")
      assert user_id == proxy_user.id

      assert :ets.lookup(:proxy_ip_cache, "203.0.113.45") == [],
             "the seeded entry belongs in this process's table, not the global one"
    end

    test "a seeded address allowlisted for another proxy user is refused",
         %{conn: conn, raw_key: raw_key, tenant: tenant} do
      owner = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      other = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(owner, tenant, "203.0.113.46")

      response =
        force_refresh_ip_cache(conn, raw_key, %{
          "ip_address" => "203.0.113.46",
          "proxy_user_id" => other.id,
          "tenant_id" => tenant.id
        })

      assert response.status == 422

      # The refusal must not cost the address its real entry.
      assert {:ok, user_id, _info} = Authenticator.authenticate(%{}, "203.0.113.46")
      assert user_id == owner.id
    end

    test "an untouched user keeps authenticating across the reset",
         %{conn: conn, raw_key: raw_key, tenant: tenant} do
      proxy_user = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})
      _ip = create_proxy_ip(proxy_user, tenant, "203.0.113.42")

      assert {:ok, _, _} = Authenticator.authenticate(%{}, "203.0.113.42")

      assert force_refresh_ip_cache(conn, raw_key, %{}).status == 200

      # The reset empties the table, so this only holds because it drops the
      # refresh markers with it and the next lookup reloads. Emptying the
      # entries while leaving `:last_refresh` fresh would refuse this client —
      # and rate-limit block it after 10 such misses — until the TTL expired.
      assert {:ok, _, _} = Authenticator.authenticate(%{}, "203.0.113.42")
    end

    test "leaves the application-wide tables alone while a test instance is active",
         %{conn: conn, raw_key: raw_key} do
      # The action must go through `Authenticator`'s table accessors. Naming
      # `:proxy_ip_cache` literally reached past this process's isolated tables
      # and emptied the global one — invisible to the caller, and destructive
      # to whatever was actually serving traffic.
      global = :proxy_ip_cache
      assert :ets.whereis(global) != :undefined, "precondition: the global table exists"

      # A private two-element sentinel rather than a snapshot of `:last_refresh`.
      # The endpoint's reset empties the table wholesale, so it would take the
      # sentinel with everything else; a legitimate refresh of the global cache
      # would not, because it match_deletes nine-element entries and rewrites
      # only `:last_refresh`. That keeps the assertion about this endpoint
      # rather than about nothing else in the run touching shared state.
      key = {:isolation_probe, make_ref()}
      :ets.insert(global, {key, :untouched})
      on_exit(fn -> :ets.delete(global, key) end)

      assert force_refresh_ip_cache(conn, raw_key, %{}).status == 200

      assert :ets.lookup(global, key) == [{key, :untouched}]
    end
  end

  defp post_invalidate(conn, raw_key, body) do
    conn
    |> put_req_header("authorization", "Bearer #{raw_key}")
    |> put_req_header("content-type", "application/json")
    |> post("/api/test/auth/invalidate-proxy-user-cache", body)
  end

  defp force_refresh_ip_cache(conn, raw_key, body) do
    conn
    |> put_req_header("authorization", "Bearer #{raw_key}")
    |> put_req_header("content-type", "application/json")
    |> post("/api/test/auth/force-refresh-ip-cache", body)
  end

  defp set_ip_active(ip_address, active?) do
    AlterneraProxy.Repo.query!(
      "UPDATE proxy_ip_addresses SET active = $1 WHERE ip_address = $2",
      [active?, ip_address]
    )

    :ok
  end
end
