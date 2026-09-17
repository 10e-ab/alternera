defmodule ReactiveProxyWeb.TestIdentitiesTest do
  @moduledoc """
  Tests for the 027 portable-identity minting endpoint (FR-050):
  POST /api/test/tenants/:id/test-identities — creates/rotates basic-auth
  proxy users and returns plaintext credentials once.
  """
  use ReactiveProxyWeb.ConnCase, async: false
  import ReactiveProxy.TestHelpers

  require Ash.Query

  alias ReactiveProxy.Accounts.ProxyUser

  alias Ecto.Adapters.SQL.Sandbox
  alias ReactiveProxy.TrafficRepo

  setup do
    # ConnCase only sandboxes the main Repo; exchange creation/queries hit TrafficRepo
    traffic_pid = Sandbox.start_owner!(TrafficRepo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(traffic_pid) end)

    tenant = create_tenant()
    user = create_user()
    # The key's role is capped by its user's role in the tenant on every call.
    create_membership(user, tenant, :tenant_admin)

    api_key =
      ReactiveProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        user_id: user.id,
        name: "Identities Test Key",
        role: :tenant_admin,
        expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    %{tenant: tenant, raw_key: api_key.__metadata__.plaintext_api_key}
  end

  defp mint(conn, tenant, raw_key, body \\ %{}) do
    conn
    |> put_req_header("authorization", "Bearer #{raw_key}")
    |> post("/api/test/tenants/#{tenant.id}/test-identities", body)
  end

  defp record_exchange!(tenant, proxy_user) do
    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      proxy_user_id: proxy_user.id,
      method: "GET",
      url: "https://example.com/minted",
      status_code: 200,
      client_ip: "203.0.113.9",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp reload_by_username(tenant, username) do
    ProxyUser
    |> Ash.Query.filter(username == ^username)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp minted_users(tenant) do
    ProxyUser
    |> Ash.Query.filter(contains(display_name, "Minted Test Identity"))
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.filter(&(&1.tenant_id == tenant.id))
  end

  describe "minting" do
    test "creates basic-auth identities and returns credentials once", %{
      conn: conn,
      tenant: tenant,
      raw_key: raw_key
    } do
      response = mint(conn, tenant, raw_key, %{"count" => 2})
      assert %{"identities" => identities, "count" => 2} = json_response(response, 200)
      assert length(identities) == 2

      for %{"username" => username, "password" => password} <- identities do
        assert is_binary(username) and username != ""
        assert is_binary(password) and password != ""

        [proxy_user] =
          ProxyUser
          |> Ash.Query.filter(username == ^username)
          |> Ash.read!(authorize?: false, tenant: tenant.id)

        assert :password in proxy_user.auth_methods
        assert proxy_user.active == true
        assert proxy_user.tenant_id == tenant.id
        assert Bcrypt.verify_pass(password, proxy_user.password_hash)
      end
    end

    test "defaults to one identity", %{conn: conn, tenant: tenant, raw_key: raw_key} do
      assert %{"identities" => [_], "count" => 1} =
               mint(conn, tenant, raw_key) |> json_response(200)
    end

    test "re-minting rotates: previous minted identities are removed", %{
      conn: conn,
      tenant: tenant,
      raw_key: raw_key
    } do
      %{"identities" => [%{"username" => first_username}]} =
        mint(conn, tenant, raw_key) |> json_response(200)

      %{"identities" => [%{"username" => second_username}]} =
        mint(conn, tenant, raw_key) |> json_response(200)

      assert first_username != second_username
      usernames = minted_users(tenant) |> Enum.map(& &1.username)
      assert usernames == [second_username]
    end

    test "a USED previous identity is deactivated, not destroyed (audit rule)", %{
      conn: conn,
      tenant: tenant,
      raw_key: raw_key
    } do
      %{"identities" => [%{"username" => used_username}]} =
        mint(conn, tenant, raw_key) |> json_response(200)

      [used] =
        ProxyUser
        |> Ash.Query.filter(username == ^used_username)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      # Simulate recorded traffic — ProxyUser destroy refuses once exchanges
      # reference the user ("preserve audit trail")
      record_exchange!(tenant, used)

      assert %{"identities" => [_new]} = mint(conn, tenant, raw_key) |> json_response(200)

      [reloaded] = reload_by_username(tenant, used_username)

      assert reloaded.active == false
    end

    test "an already-deactivated identity is left alone by later mints", %{
      conn: conn,
      tenant: tenant,
      raw_key: raw_key
    } do
      # Rotation only considers ACTIVE identities. A deactivated one has been
      # revoked already and its destroy is refused forever, so re-examining it
      # every mint buys nothing and costs an existence probe against the
      # partitioned traffic table each time — that is what grew this endpoint
      # to 30s on the load-test tenant and timed out the download runner.
      %{"identities" => [%{"username" => used_username}]} =
        mint(conn, tenant, raw_key) |> json_response(200)

      [used] =
        ProxyUser
        |> Ash.Query.filter(username == ^used_username)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      record_exchange!(tenant, used)

      # Deactivates `used` (destroy refused: it served traffic)
      mint(conn, tenant, raw_key) |> json_response(200)
      [deactivated] = reload_by_username(tenant, used_username)
      assert deactivated.active == false

      # A third mint must not touch it again — same row, still there, still
      # revoked, and NOT resurrected by the rotation.
      mint(conn, tenant, raw_key) |> json_response(200)

      [untouched] = reload_by_username(tenant, used_username)
      assert untouched.id == deactivated.id
      assert untouched.active == false
      assert untouched.updated_at == deactivated.updated_at
    end

    test "count is bounded", %{conn: conn, tenant: tenant, raw_key: raw_key} do
      assert %{"error" => _} = mint(conn, tenant, raw_key, %{"count" => 9}) |> json_response(422)
      assert %{"error" => _} = mint(conn, tenant, raw_key, %{"count" => 0}) |> json_response(422)
    end
  end

  describe "exchange queries (regression: current_tenant was never assigned)" do
    test "GET /api/test/exchanges returns 200 for a tenant-scoped key", %{
      conn: conn,
      raw_key: raw_key
    } do
      # 500ed for its entire life with KeyError :current_tenant — the
      # moduledoc claimed a pipeline assign that never existed
      response =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/test/exchanges")

      assert %{"exchanges" => _} = json_response(response, 200)
    end
  end

  describe "authorization" do
    test "another tenant's key is refused", %{conn: conn, raw_key: raw_key} do
      other_tenant = create_tenant()
      response = mint(conn, other_tenant, raw_key)
      assert response.status == 403
    end

    test "refused when test mode is disabled", %{conn: conn, tenant: tenant, raw_key: raw_key} do
      original = Application.get_env(:reactive_proxy, :test_mode_enabled)
      Application.put_env(:reactive_proxy, :test_mode_enabled, false)
      on_exit(fn -> Application.put_env(:reactive_proxy, :test_mode_enabled, original) end)

      assert mint(conn, tenant, raw_key).status == 403
    end
  end
end
