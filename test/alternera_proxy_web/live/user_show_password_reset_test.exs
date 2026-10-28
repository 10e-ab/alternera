defmodule AlterneraProxyWeb.UserShowPasswordResetTest do
  @moduledoc """
  Send Password Reset on a user's admin page tells the truth in free mode.
  The gated action answers `:ok` without sending anything (the public
  forgot-password endpoint must not reveal whether an address exists), so the
  admin page checks the licence itself instead of toasting "email sent".
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures, only: [enable_super_admin_bypass!: 0]

  @button "button[phx-click='send_password_reset']"

  setup %{conn: conn} do
    enable_super_admin_bypass!()
    home = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    other = create_user(%{current_tenant_id: home.id})
    %{conn: log_in_user(conn, admin), other: other}
  end

  test "free mode reports that nothing was sent", %{conn: conn, other: other} do
    AlterneraProxy.Licensing.put_test_override(:pro, false)

    {:ok, view, _html} = live(conn, "/users/#{other.id}")
    view |> element(@button) |> render_click()

    assert_push_event(view, "notification", %{type: "error", message: message})
    assert message =~ "server console"
    refute message =~ "sent"
  end
end
