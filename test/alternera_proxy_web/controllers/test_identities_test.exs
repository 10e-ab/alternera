defmodule AlterneraProxyWeb.TestIdentitiesTest do
  @moduledoc """
  Tests for the 027 portable-identity minting endpoint (FR-050):
  POST /api/test/tenants/:id/test-identities — creates/rotates basic-auth
  proxy users and returns plaintext credentials once.
  """
  use AlterneraProxyWeb.ConnCase, async: false
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyUser

  alias AlterneraProxy.TrafficRepo
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    # ConnCase only sandboxes the main Repo; exchange creation/queries hit TrafficRepo
    traffic_pid = Sandbox.start_owner!(TrafficRepo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(traffic_pid) end)

    tenant = create_tenant()
    user = create_user()
    # The key's role is capped by its user's role in the tenant on every call.
    create_membership(user, tenant, :tenant_admin)

    api_key =
      AlterneraProxy.Accounts.ApiKey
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
    AlterneraProxy.Proxy.HttpExchange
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

    test "a USED previous identity is deleted too, and its traffic kept", %{
      conn: conn,
      tenant: tenant,
      raw_key: raw_key
    } do
      # Minted identities are fixtures: rotation deletes them through
      # `:destroy_minted_test_identity`, which skips the usage guard and reads
      # no traffic table. The recorded exchange is not touched.
      %{"identities" => [%{"username" => used_username}]} =
        mint(conn, tenant, raw_key) |> json_response(200)

      [used] = reload_by_username(tenant, used_username)
      exchange = record_exchange!(tenant, used)

      assert %{"identities" => [%{"username" => new_username}]} =
               mint(conn, tenant, raw_key) |> json_response(200)

      assert [] == reload_by_username(tenant, used_username)
      assert Enum.map(minted_users(tenant), & &1.username) == [new_username]

      assert {:ok, _} =
               Ash.get(AlterneraProxy.Proxy.HttpExchange, exchange.id,
                 authorize?: false,
                 tenant: tenant.id
               )
    end

    test "a deactivated leftover from an earlier rotation is deleted", %{
      conn: conn,
      tenant: tenant,
      raw_key: raw_key
    } do
      # Earlier rotations deactivated used identities instead of deleting
      # them, and skipped inactive rows from then on, so they piled up. The
      # rotation now clears them with the rest.
      %{"identities" => [%{"username" => leftover_username}]} =
        mint(conn, tenant, raw_key) |> json_response(200)

      [leftover] = reload_by_username(tenant, leftover_username)

      leftover
      |> Ash.Changeset.for_update(:update, %{active: false})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      mint(conn, tenant, raw_key) |> json_response(200)

      assert [] == reload_by_username(tenant, leftover_username)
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
      original = Application.get_env(:alternera_proxy, :test_mode_enabled)
      Application.put_env(:alternera_proxy, :test_mode_enabled, false)
      on_exit(fn -> Application.put_env(:alternera_proxy, :test_mode_enabled, original) end)

      assert mint(conn, tenant, raw_key).status == 403
    end
  end
end
