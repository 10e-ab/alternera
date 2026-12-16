defmodule AlterneraWeb.Plugs.McpSessionDeleteTest do
  @moduledoc """
  `DELETE /mcp` ends an MCP session; the tenant the session had switched to
  must not outlive it in `Alternera.Mcp.SessionStore`.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Mcp.SessionStore

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{})
    create_membership(user, tenant)
    key = create_api_key(user, tenant)

    conn =
      put_req_header(conn, "authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")

    %{conn: conn, tenant: tenant, user: user}
  end

  test "terminating a session removes its entry", %{conn: conn, tenant: tenant, user: user} do
    session_id = Ecto.UUID.generate()
    :ok = SessionStore.set_tenant(session_id, user.id, tenant.id)

    conn =
      conn
      |> put_req_header("mcp-session-id", session_id)
      |> delete("/mcp")

    assert conn.status == 200
    assert {:error, :not_found} = SessionStore.get_tenant(session_id, user.id)
  end

  # The id alone names no session: another user's key that learned it ends
  # nothing, and the victim's session keeps its tenant.
  test "a session of another user is left as it is", %{conn: conn, tenant: tenant} do
    victim = create_user(%{is_super_admin: true})
    session_id = Ecto.UUID.generate()
    :ok = SessionStore.set_tenant(session_id, victim.id, tenant.id)

    conn =
      conn
      |> put_req_header("mcp-session-id", session_id)
      |> delete("/mcp")

    assert conn.status == 200
    tenant_id = tenant.id
    assert {:ok, ^tenant_id} = SessionStore.get_tenant(session_id, victim.id)
  end

  test "a DELETE without a session id is refused and removes nothing", %{
    conn: conn,
    tenant: tenant,
    user: user
  } do
    other_session = Ecto.UUID.generate()
    :ok = SessionStore.set_tenant(other_session, user.id, tenant.id)

    conn = delete(conn, "/mcp")

    assert conn.status == 400
    assert {:ok, _} = SessionStore.get_tenant(other_session, user.id)
  end
end
