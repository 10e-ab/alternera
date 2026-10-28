defmodule AlterneraProxyWeb.JsonApi.PinnedKeyTenantlessRoutesTest do
  @moduledoc """
  An API key pinned to a tenant reaches that tenant only
  (`AlterneraProxyWeb.TenantAccess`). The router applies that to every
  `/tenants/:tenant_id/...` route, but `GET /tenants` and `GET /users/search`
  carry no tenant in the path, so their policies decided alone: a key pinned
  to tenant A listed every tenant its user belongs to, with their settings,
  and every user who shares one of them.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    pinned = TestHelpers.create_tenant()
    other = TestHelpers.create_tenant()

    user = TestHelpers.create_user(%{current_tenant_id: pinned.id})
    TestHelpers.create_membership(user, other)

    colleague = TestHelpers.create_user(%{})
    TestHelpers.create_membership(colleague, other, "log_viewer")

    {:ok, conn: conn, pinned: pinned, other: other, user: user, colleague: colleague}
  end

  defp key_conn(conn, user, tenant_id) do
    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          tenant_id: tenant_id,
          name: "pinned #{System.unique_integer([:positive])}",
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

  defp ids(conn, path) do
    conn |> get(path) |> json_response(200) |> Map.fetch!("data") |> Enum.map(& &1["id"])
  end

  test "a pinned key lists only its own tenant", ctx do
    assert ids(key_conn(ctx.conn, ctx.user, ctx.pinned.id), "/api/json/tenants") == [
             ctx.pinned.id
           ]
  end

  test "a pinned key finds only users of its own tenant", ctx do
    found = ids(key_conn(ctx.conn, ctx.user, ctx.pinned.id), "/api/json/users/search")

    assert ctx.user.id in found
    refute ctx.colleague.id in found
  end

  test "an unpinned key still lists every tenant of its user", ctx do
    listed = ids(key_conn(ctx.conn, ctx.user, nil), "/api/json/tenants")
    assert Enum.sort(listed) == Enum.sort([ctx.pinned.id, ctx.other.id])
  end
end
