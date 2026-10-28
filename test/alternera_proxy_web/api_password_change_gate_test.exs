defmodule AlterneraProxyWeb.ApiPasswordChangeGateTest do
  @moduledoc """
  A bootstrap, console-reset or admin-set password has to be replaced before
  the account is used (`User.must_change_password`). The browser pipelines and
  `LiveUserAuth` held to that; the JSON:API, MCP and tenant-API pipelines did
  not, so the session token read out of the cookie, or an API key, used the
  account without the password ever being changed.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: conn, tenant: tenant, user: user}
  end

  defp require_change!(user), do: Ash.Seed.update!(user, %{must_change_password: true})

  defp key_conn(conn, user, tenant) do
    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          tenant_id: tenant.id,
          name: "gate key #{System.unique_integer([:positive])}",
          role: :tenant_admin,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    conn
    |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  defp paths(tenant) do
    [
      {:get, "/api/json/tenants/#{tenant.id}/proxy-users"},
      {:get, "/api/tenants/#{tenant.id}/settings/export"},
      {:post, "/mcp"}
    ]
  end

  test "each API pipeline refuses an account whose password must be changed", ctx do
    conn = key_conn(ctx.conn, ctx.user, ctx.tenant)
    require_change!(ctx.user)

    for {method, path} <- paths(ctx.tenant) do
      response = dispatch(conn, @endpoint, method, path, %{})
      assert response.status == 403, "#{method} #{path}: expected 403, got #{response.status}"
    end
  end

  test "the same key works once no change is pending", ctx do
    conn = key_conn(ctx.conn, ctx.user, ctx.tenant)

    for {method, path} <- paths(ctx.tenant) do
      response = dispatch(conn, @endpoint, method, path, %{})
      refute response.status in [401, 403], "#{method} #{path}: got #{response.status}"
    end
  end
end
