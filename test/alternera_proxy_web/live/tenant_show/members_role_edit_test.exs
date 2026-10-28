defmodule AlterneraProxyWeb.TenantShow.MembersRoleEditTest do
  @moduledoc """
  The inline role editor on the Tenant Members tab used to put `value=` on the
  `<select>`, which HTML ignores, so it always opened on the first option,
  Administrator, and saving it untouched promoted the member.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UserTenantMembership

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "role-edit-admin-#{unique_id}@test.com",
        name: "Role Edit Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    viewer = create_user(%{email: "role-edit-viewer-#{unique_id}@test.com"})
    membership = create_membership(viewer, tenant, "log_viewer")

    {:ok, tenant: tenant, admin: admin, membership: membership}
  end

  test "the inline select opens on the member's current role and an untouched save keeps it",
       %{conn: conn, tenant: tenant, admin: admin, membership: membership} do
    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=members")

    view
    |> element("button[phx-click='edit_member_role'][phx-value-member-id='#{membership.id}']")
    |> render_click()

    assert has_element?(
             view,
             "form[phx-submit='update_member_role'] option[value='log_viewer'][selected]"
           )

    refute has_element?(
             view,
             "form[phx-submit='update_member_role'] option[value='tenant_admin'][selected]"
           )

    view
    |> form("form[phx-submit='update_member_role']")
    |> render_submit()

    assert %{role: :log_viewer} =
             Ash.get!(UserTenantMembership, membership.id, authorize?: false)
  end
end
