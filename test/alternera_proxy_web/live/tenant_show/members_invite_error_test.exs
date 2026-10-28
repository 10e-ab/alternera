defmodule AlterneraProxyWeb.TenantShow.MembersInviteErrorTest do
  @moduledoc """
  Inviting an address with no account creates the account, which the `User`
  create policy reserves for super admins. A tenant admin who is not one used
  to see the raw `inspect` of the Forbidden error in the Add Member dialog.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.User

  require Ash.Query

  test "a tenant admin inviting an unknown address sees a plain permission message", %{conn: conn} do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "invite-admin-#{unique_id}@test.com",
        name: "Invite Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    invitee = "invitee-#{unique_id}@test.com"
    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=members")

    view |> element("button[phx-click='show_add_member_modal']") |> render_click()

    view
    |> form("form[phx-submit='add_member']", %{"email" => invitee, "role" => "log_viewer"})
    |> render_submit()

    html = render(view)
    assert html =~ "Failed to create user: You don&#39;t have permission to perform this action"
    refute html =~ "%Ash.Error"

    assert User
           |> Ash.Query.filter(email == ^invitee)
           |> Ash.read!(authorize?: false) == []
  end
end
