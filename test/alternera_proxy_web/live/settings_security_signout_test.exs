defmodule AlterneraProxyWeb.SettingsSecuritySignoutTest do
  @moduledoc """
  Changing your password on Settings → Password revokes every session, this
  one included, yet the tab toasted "Password changed successfully" and stayed
  put. It now sends you to the sign-in page with a flash that says so.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  test "a successful change redirects to sign-in", %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, view, _html} = live(log_in_user(conn, user), "/settings?settings_tab=password")

    view
    |> form("form[phx-submit='change_password']", %{
      "password_form" => %{
        "current_password" => "password123",
        "password" => "another-secret-1",
        "password_confirmation" => "another-secret-1"
      }
    })
    |> render_submit()

    flash = assert_redirect(view, "/sign-in")
    assert flash["info"] =~ "sign in with your new password"
  end
end
