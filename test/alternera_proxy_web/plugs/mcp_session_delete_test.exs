defmodule AlterneraProxyWeb.Plugs.McpSessionDeleteTest do
  @moduledoc """
  `DELETE /mcp` ends an MCP session; the tenant the session had switched to
  must not outlive it in `AlterneraProxy.Mcp.SessionStore`.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Mcp.SessionStore

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{})
    create_membership(user, tenant)
    key = create_api_key(user, tenant)

    conn =
      put_req_header(conn, "authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")

    %{conn: conn, tenant: tenant}
  end

  test "terminating a session removes its entry", %{conn: conn, tenant: tenant} do
    session_id = Ecto.UUID.generate()
    :ok = SessionStore.set_tenant(session_id, tenant.id)

    conn =
      conn
      |> put_req_header("mcp-session-id", session_id)
      |> delete("/mcp")

    assert conn.status == 200
    assert {:error, :not_found} = SessionStore.get_tenant(session_id)
  end

  test "a DELETE without a session id is refused and removes nothing", %{
    conn: conn,
    tenant: tenant
  } do
    other_session = Ecto.UUID.generate()
    :ok = SessionStore.set_tenant(other_session, tenant.id)

    conn = delete(conn, "/mcp")

    assert conn.status == 400
    assert {:ok, _} = SessionStore.get_tenant(other_session)
  end
end
