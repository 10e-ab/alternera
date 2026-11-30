defmodule AlterneraProxyWeb.SignOutTest do
  @moduledoc """
  ash_authentication_phoenix 2.17.4 turned `GET /sign-out` into a
  confirmation page (logout CSRF); only `DELETE /sign-out` signs out. The
  navbar link used `navigate=`, which ignores `method="delete"`, so it would
  have landed on that page instead of signing out.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Token
  alias AshAuthentication.TokenResource

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    %{conn: log_in_user(conn, user), user: user}
  end

  test "the navbar sign-out link sends a DELETE", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/settings")

    assert has_element?(view, "a[href='/sign-out'][data-method='delete'][data-csrf]")
    refute has_element?(view, "a[href='/sign-out'][data-phx-link]")
  end

  test "DELETE /sign-out clears the session and redirects", %{conn: conn} do
    conn = delete(conn, "/sign-out")

    assert redirected_to(conn) == "/monitor"
    refute get_session(conn, "user_token")
  end

  # Clearing the cookie used to be all sign-out did: the token stayed valid,
  # so a copy of the session cookie taken earlier kept working.
  test "DELETE /sign-out revokes the session token", %{conn: conn} do
    token = get_session(conn, "user_token")
    assert {:ok, _view, _html} = live(session_with(token), "/settings")

    delete(conn, "/sign-out")

    assert TokenResource.Actions.token_revoked?(Token, token)
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(session_with(token), "/settings")
  end

  # A LiveView already connected checked the session when it mounted; the
  # sockets of the session are closed so that each reconnects and finds none.
  test "DELETE /sign-out disconnects the session's LiveView sockets", %{conn: conn} do
    conn = put_session(conn, :live_socket_id, "users_sessions:test")
    AlterneraProxyWeb.Endpoint.subscribe("users_sessions:test")

    delete(conn, "/sign-out")

    assert_receive %Phoenix.Socket.Broadcast{topic: "users_sessions:test", event: "disconnect"}
  end

  test "DELETE /sign-out without a session still signs out" do
    conn = build_conn() |> init_test_session(%{}) |> delete("/sign-out")

    assert redirected_to(conn) == "/monitor"
  end

  defp session_with(token) do
    build_conn() |> init_test_session(%{}) |> put_session("user_token", token)
  end
end
