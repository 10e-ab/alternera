defmodule AlterneraProxyWeb.AdminTenantsMemberCountTest do
  @moduledoc """
  The Tenants tab counted every membership row, disabled ones included,
  while the tenant page and the resource aggregate count enabled members.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures, only: [enable_super_admin_bypass!: 0]

  alias AlterneraProxy.Accounts.UserTenantMembership

  test "disabled memberships are not counted", %{conn: conn} do
    enable_super_admin_bypass!()
    home = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})

    name = "Counted #{System.unique_integer([:positive])}"
    tenant = create_tenant(%{name: name})
    create_membership(create_user(), tenant, "log_viewer")
    parked = create_membership(create_user(), tenant, "log_viewer")
    UserTenantMembership.update!(parked, %{disabled: true}, authorize?: false)

    {:ok, view, _html} = live(log_in_user(conn, admin), "/admin?admin_tab=tenants&tenant=Counted")
    # The table is read on the socket after the first render.
    html = render(view)

    assert [_, count] =
             Regex.run(
               ~r/#{Regex.escape(name)}.{0,3000}?hidden sm:block w-28[^>]*>\s*(\d+)\s*</s,
               html
             )

    assert count == "1"
  end
end
