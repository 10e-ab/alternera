defmodule AlterneraWeb.SystemControllerTest do
  @moduledoc """
  `/api/system` runs in the `:tenant_api` pipeline, which only authenticates
  the API key, and its actions run with `authorize?: false`. Pinned here, the
  rule `OperationalApiAccess` puts in front of them: a key reaches its own
  tenant only (another one only in test mode, where its user holds the role),
  its effective role is capped by its user's current membership, and the one
  installation-wide read, every tenant's pools, stays with a tenant-less key
  whose user holds the licensed bypass.
  """
  use AlterneraWeb.ConnCase, async: false

  import Alternera.TestHelpers,
    only: [create_tenant: 0, create_user: 1, create_membership: 3, create_api_key: 3]

  alias Alternera.Accounts.{ApiKey, Tenant}
  alias Alternera.Licensing
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.Streaming.H1ConnectionPool
  alias Alternera.SettingsCache

  @tenant_id_endpoints [
    "/api/system/invalidate-pipelines-cache",
    "/api/system/invalidate-tests-cache",
    "/api/system/invalidate-all-caches",
    "/api/system/invalidate-settings-cache",
    "/api/system/reset-rate-limits",
    "/api/system/reset-connection-count"
  ]

  setup do
    %{tenant_a: create_tenant(), tenant_b: create_tenant()}
  end

  # A member of `tenant` holding `role`, with a key bound to `tenant` of the
  # same role. Returns {conn, user}.
  defp member_with_key(conn, tenant, role) do
    user = create_user(%{})
    membership = create_membership(user, tenant, role)
    key = create_api_key(user, tenant, %{role: role})
    {authenticated(conn, key), user, membership}
  end

  defp authenticated(conn, key) do
    conn
    |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
    |> put_req_header("content-type", "application/json")
  end

  defp with_key(conn, tenant, role) do
    {conn, _user, _membership} = member_with_key(conn, tenant, role)
    conn
  end

  defp with_test_mode(enabled) do
    original = Application.get_env(:alternera, :test_mode_enabled)
    Application.put_env(:alternera, :test_mode_enabled, enabled)
    on_exit(fn -> Application.put_env(:alternera, :test_mode_enabled, original) end)
  end

  # A tenant-less super_admin key for a super admin, with the licensed bypass.
  defp super_admin_conn(conn) do
    Licensing.put_test_override(:pro, true)
    Licensing.put_test_override(:features, %{super_admin_bypass: true})
    user = create_user(%{is_super_admin: true})

    key =
      ApiKey
      |> Ash.Changeset.for_create(:create, %{
        user_id: user.id,
        name: "Installation key #{System.unique_integer([:positive])}",
        role: :super_admin,
        expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
      })
      |> Ash.create!(authorize?: false)

    authenticated(conn, key)
  end

  defp reload(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  defp reset_mode(conn, tenant),
    do:
      post(conn, "/api/system/reset-rate-limits", %{
        "tenant_id" => tenant.id,
        "reset_mode" => true
      })

  defp patch_ignored_hosts(conn, tenant),
    do: patch(conn, "/api/system/tenants/#{tenant.id}", %{"ignored_hosts" => ["x.example.com"]})

  describe "PATCH /api/system/tenants/:id in the key's own tenant" do
    test "a tenant_admin key changes it", %{conn: conn, tenant_a: tenant_a} do
      conn = conn |> with_key(tenant_a, :tenant_admin) |> patch_ignored_hosts(tenant_a)

      assert {conn.status, reload(tenant_a).ignored_hosts} == {200, ["x.example.com"]}
    end

    test "a log_viewer key cannot", %{conn: conn, tenant_a: tenant_a} do
      conn = conn |> with_key(tenant_a, :log_viewer) |> patch_ignored_hosts(tenant_a)

      assert {conn.status, reload(tenant_a).ignored_hosts} == {403, tenant_a.ignored_hosts}
    end

    test "a tenant_admin key cannot once its user is demoted", %{conn: conn, tenant_a: tenant_a} do
      {conn, _user, membership} = member_with_key(conn, tenant_a, :tenant_admin)
      Ash.update!(membership, %{role: :log_viewer}, authorize?: false)

      conn = patch_ignored_hosts(conn, tenant_a)

      assert {conn.status, reload(tenant_a).ignored_hosts} == {403, tenant_a.ignored_hosts}
    end

    test "a tenant_admin key cannot once its user's membership is disabled", %{
      conn: conn,
      tenant_a: tenant_a
    } do
      {conn, _user, membership} = member_with_key(conn, tenant_a, :tenant_admin)
      Ash.update!(membership, %{disabled: true}, authorize?: false)

      assert patch_ignored_hosts(conn, tenant_a).status == 403
    end

    # A caller sends traffic on a 200, so it must not get one while the proxy
    # still runs on the old settings. The save itself stands.
    test "answers 503 when the settings cache does not take the change", %{
      conn: conn,
      tenant_a: tenant_a
    } do
      conn = with_key(conn, tenant_a, :tenant_admin)
      {gone, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^gone, _reason}

      # This process's cache server, as `SettingsCache.start_test_instance/2`
      # sets it, is one that is gone: every call to it exits at once.
      Process.put(:settings_cache_server, gone)
      response = patch_ignored_hosts(conn, tenant_a)
      Process.delete(:settings_cache_server)

      assert response.status == 503
      assert %{"status" => "error", "tenant_id" => id} = Jason.decode!(response.resp_body)
      assert id == tenant_a.id
      assert reload(tenant_a).ignored_hosts == ["x.example.com"]

      # Sent again once the cache answers, it goes through.
      assert patch_ignored_hosts(conn, tenant_a).status == 200
      assert SettingsCache.get_settings(tenant_a.id)[:ignored_hosts] == ["x.example.com"]
    end
  end

  describe "PATCH /api/system/tenants/:id in another tenant" do
    test "a log_viewer key of tenant A cannot disable tenant B", %{
      conn: conn,
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      conn =
        conn
        |> with_key(tenant_a, :log_viewer)
        |> patch("/api/system/tenants/#{tenant_b.id}", %{
          "disabled" => true,
          "ignored_hosts" => ["hijacked.example.com"]
        })

      after_b = reload(tenant_b)

      assert {conn.status, after_b.disabled, after_b.ignored_hosts} ==
               {403, tenant_b.disabled, tenant_b.ignored_hosts}
    end

    test "a tenant_admin key of tenant A cannot change tenant B it has no role in", %{
      conn: conn,
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      conn = conn |> with_key(tenant_a, :tenant_admin) |> patch_ignored_hosts(tenant_b)

      assert {conn.status, reload(tenant_b).ignored_hosts} == {403, tenant_b.ignored_hosts}
    end

    test "in test mode, it can when its user is tenant_admin of B", %{
      conn: conn,
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      with_test_mode(true)
      {conn, user, _membership} = member_with_key(conn, tenant_a, :tenant_admin)
      create_membership(user, tenant_b, :tenant_admin)

      conn = patch_ignored_hosts(conn, tenant_b)

      assert {conn.status, reload(tenant_b).ignored_hosts} == {200, ["x.example.com"]}
    end

    test "in test mode, it cannot when its user is only log_viewer of B", %{
      conn: conn,
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      with_test_mode(true)
      {conn, user, _membership} = member_with_key(conn, tenant_a, :tenant_admin)
      create_membership(user, tenant_b, :log_viewer)

      assert patch_ignored_hosts(conn, tenant_b).status == 403
    end

    test "in test mode, a super admin's key bound to A cannot reach B it has no membership in",
         %{conn: conn, tenant_a: tenant_a, tenant_b: tenant_b} do
      with_test_mode(true)
      Licensing.put_test_override(:pro, true)
      Licensing.put_test_override(:features, %{super_admin_bypass: true})
      user = create_user(%{is_super_admin: true})
      create_membership(user, tenant_a, :tenant_admin)
      key = create_api_key(user, tenant_a, %{role: :tenant_admin})

      conn = conn |> authenticated(key) |> patch_ignored_hosts(tenant_b)

      assert {conn.status, reload(tenant_b).ignored_hosts} == {403, tenant_b.ignored_hosts}
    end

    test "outside test mode, it cannot even when its user is tenant_admin of B", %{
      conn: conn,
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      with_test_mode(false)
      {conn, user, _membership} = member_with_key(conn, tenant_a, :tenant_admin)
      create_membership(user, tenant_b, :tenant_admin)

      conn = patch_ignored_hosts(conn, tenant_b)

      assert {conn.status, reload(tenant_b).ignored_hosts} == {403, tenant_b.ignored_hosts}
    end

    test "an installation super admin's key can", %{conn: conn, tenant_b: tenant_b} do
      with_test_mode(false)
      conn = conn |> super_admin_conn() |> patch_ignored_hosts(tenant_b)

      assert {conn.status, reload(tenant_b).ignored_hosts} == {200, ["x.example.com"]}
    end
  end

  describe "endpoints taking tenant_id" do
    test "a key of tenant A cannot act on tenant B", %{
      conn: conn,
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      conn = with_key(conn, tenant_a, :tenant_admin)
      body = %{"tenant_id" => tenant_b.id, "reset_mode" => true}

      statuses = for path <- @tenant_id_endpoints, do: {path, post(conn, path, body).status}

      assert Enum.reject(statuses, &match?({_, 403}, &1)) == []
    end

    test "a tenant_admin key acts on its own tenant", %{conn: conn, tenant_a: tenant_a} do
      conn = with_key(conn, tenant_a, :tenant_admin)
      body = %{"tenant_id" => tenant_a.id}

      statuses = for path <- @tenant_id_endpoints, do: {path, post(conn, path, body).status}

      assert Enum.reject(statuses, &match?({_, 200}, &1)) == []
    end

    test "a log_viewer key cannot act on its own tenant", %{conn: conn, tenant_a: tenant_a} do
      conn = with_key(conn, tenant_a, :log_viewer)
      body = %{"tenant_id" => tenant_a.id}

      statuses = for path <- @tenant_id_endpoints, do: {path, post(conn, path, body).status}

      assert Enum.reject(statuses, &match?({_, 403}, &1)) == []
    end

    test "a tenant_id that is not a UUID is 400, a missing one still 400", %{
      conn: conn,
      tenant_a: tenant_a
    } do
      conn = with_key(conn, tenant_a, :tenant_admin)

      assert post(conn, "/api/system/reset-connection-count", %{"tenant_id" => "nope"}).status ==
               400

      assert post(conn, "/api/system/reset-connection-count", %{}).status == 400
    end

    test "tenant-connection-stats reads the key's own tenant with any role, no other", %{
      conn: conn,
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      conn = with_key(conn, tenant_a, :log_viewer)

      assert get(conn, "/api/system/tenant-connection-stats/#{tenant_a.id}").status == 200
      assert get(conn, "/api/system/tenant-connection-stats/#{tenant_b.id}").status == 403
    end
  end

  describe "invalidate-all-caches" do
    test "reloads the named tenant and leaves another tenant's cached settings alone", %{
      conn: conn,
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      # This used to end in `SettingsCache.refresh/0`, which reloads every
      # tenant from the database — an installation-wide read any tenant's
      # `tenant_admin` key could set off. The reload is the named tenant's now.
      Ash.update!(tenant_a, %{ignored_hosts: ["a.example.com"]}, authorize?: false)

      # Put both tenants' caches out of step with the database. The resource's
      # own write hook has already cached A correctly, so without this the
      # assertion below would hold whether or not the endpoint reloaded
      # anything.
      stale(tenant_a)
      stale(tenant_b)

      response =
        conn
        |> with_key(tenant_a, :tenant_admin)
        |> post("/api/system/invalidate-all-caches", %{"tenant_id" => tenant_a.id})

      assert response.status == 200

      # Reloaded, not merely invalidated: `get_settings/1` answers `%{}` for a
      # tenant that is not cached rather than loading one, so dropping the
      # entry would leave the tenant on defaults until the periodic refresh.
      assert SettingsCache.get_settings(tenant_a.id)[:ignored_hosts] == ["a.example.com"]
      assert SettingsCache.get_settings(tenant_b.id)[:ignored_hosts] == ["stale.example.com"]
      # Synchronous, too: `refresh/0` was a cast, so a caller could not tell
      # when the settings it asked for were in the cache.
    end

    # Cache `tenant` with an ignored host the database does not have.
    defp stale(tenant) do
      SettingsCache.update_tenant_settings_sync(tenant.id, %{
        tenant
        | ignored_hosts: ["stale.example.com"]
      })
    end

    test "a tenant that cannot be read answers 404", %{conn: conn, tenant_a: tenant_a} do
      unknown = Ecto.UUID.generate()

      response =
        conn
        |> super_admin_conn()
        |> post("/api/system/invalidate-all-caches", %{"tenant_id" => unknown})

      assert response.status == 404
      assert Jason.decode!(response.resp_body)["message"] == "Tenant not found"

      # The caller's own tenant still works, so the 404 is about the named
      # tenant and not about the key.
      assert conn
             |> with_key(tenant_a, :tenant_admin)
             |> post("/api/system/invalidate-all-caches", %{"tenant_id" => tenant_a.id})
             |> Map.fetch!(:status) == 200
    end
  end

  describe "reset-rate-limits" do
    setup do
      AuthRateLimiter.clear_all()
      on_exit(fn -> AuthRateLimiter.clear_all() end)
      AuthRateLimiter.record_failure("203.0.113.77")
      :ok
    end

    test "resets the tenant's own state and leaves every client IP's auth block alone", %{
      conn: conn,
      tenant_a: tenant_a
    } do
      conn = conn |> with_key(tenant_a, :tenant_admin) |> reset_mode(tenant_a)

      # `AuthRateLimiter` is keyed on client IP, not tenant, so a per-tenant
      # reset must not touch it — whoever holds a tenant's key would otherwise
      # lift every client's failed-authentication block.
      assert {conn.status, AuthRateLimiter.get_failure_count("203.0.113.77")} == {200, 1}
    end
  end

  describe "installation-wide endpoints" do
    test "refresh-settings needs tenant_admin in the key's tenant", %{
      conn: conn,
      tenant_a: tenant_a
    } do
      log_viewer = conn |> with_key(tenant_a, :log_viewer) |> post("/api/system/refresh-settings")

      tenant_admin =
        conn |> with_key(tenant_a, :tenant_admin) |> post("/api/system/refresh-settings")

      assert {log_viewer.status, tenant_admin.status} == {403, 200}
    end

    test "refresh-settings reloads the caller's tenant only", %{
      conn: conn,
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      # The route names no tenant, so it used to reload every tenant for
      # whoever called it. It reaches as far as the caller does now — and
      # synchronously, where `SettingsCache.refresh/0` is a cast that returns
      # before the settings are in the cache.
      Ash.update!(tenant_a, %{ignored_hosts: ["a.example.com"]}, authorize?: false)
      stale(tenant_a)
      stale(tenant_b)

      response = conn |> with_key(tenant_a, :tenant_admin) |> post("/api/system/refresh-settings")

      assert response.status == 200
      assert SettingsCache.get_settings(tenant_a.id)[:ignored_hosts] == ["a.example.com"]
      assert SettingsCache.get_settings(tenant_b.id)[:ignored_hosts] == ["stale.example.com"]
    end

    test "an installation-wide key still refreshes every tenant", %{conn: conn} do
      # Its scope is `:all`, so it takes the whole-cache reload rather than the
      # single-tenant write — there is no tenant of its own to narrow to.
      assert conn
             |> super_admin_conn()
             |> post("/api/system/refresh-settings")
             |> Map.fetch!(:status) ==
               200
    end

    test "pool-stats shows the key's own tenant only; a super admin sees all", %{
      conn: conn,
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      host = "pool-stats-#{System.unique_integer([:positive])}.example.com"

      for tenant <- [tenant_a, tenant_b] do
        {:ok, _pid} = H1ConnectionPool.acquire(tenant.id, host, 80, :http, size: 1)
        on_exit(fn -> H1ConnectionPool.stop_tenant(tenant.id) end)
      end

      ours = fn conn ->
        conn
        |> get("/api/system/pool-stats")
        |> json_response(200)
        |> then(&(&1["pools"] ++ &1["streaming"]["h1_pools"]))
        |> Enum.filter(&(&1["host"] == host))
        |> Enum.map(& &1["tenant_id"])
        |> Enum.uniq()
        |> Enum.sort()
      end

      assert ours.(with_key(conn, tenant_a, :log_viewer)) == [tenant_a.id]
      assert ours.(super_admin_conn(conn)) == Enum.sort([tenant_a.id, tenant_b.id])

      # A tenant-less key of a licensed super admin whose own role is lower
      # than super_admin passes the endpoint's role gate, so it must be shown
      # the same inventory rather than an empty one.
      Licensing.put_test_override(:pro, true)
      Licensing.put_test_override(:features, %{super_admin_bypass: true})
      user = create_user(%{is_super_admin: true})

      key =
        ApiKey
        |> Ash.Changeset.for_create(:create, %{
          user_id: user.id,
          name: "Tenant-less admin key #{System.unique_integer([:positive])}",
          role: :tenant_admin,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        })
        |> Ash.create!(authorize?: false)

      assert ours.(authenticated(conn, key)) == Enum.sort([tenant_a.id, tenant_b.id])
    end
  end
end
