defmodule AlterneraProxyWeb.TenantShow.DisableTenantConfirmTest do
  @moduledoc """
  Disable Tenant applied on one click and its tooltip still promised a
  cascade "and all its resources" that was removed. It now asks first and
  says what it does: refuse traffic and move parked members, a move Enable
  Tenant does not undo.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures, only: [enable_super_admin_bypass!: 0]

  @button "button[phx-click='toggle_tenant_disabled']"

  test "disabling asks for confirmation, enabling does not", %{conn: conn} do
    enable_super_admin_bypass!()
    home = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    tenant = create_tenant()

    {:ok, view, _html} = live(log_in_user(conn, admin), "/tenants/#{tenant.id}")

    button = view |> element(@button) |> render()
    assert button =~ ~s(data-confirm="Disable this tenant?)
    refute button =~ "all its resources"

    view |> element(@button) |> render_click()

    refute view |> element(@button) |> render() =~ "data-confirm"
  end
end
