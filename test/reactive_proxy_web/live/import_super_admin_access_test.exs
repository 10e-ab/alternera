defmodule ReactiveProxyWeb.ImportSuperAdminAccessTest do
  @moduledoc """
  The tenant page shows its Import button to a super admin with the
  super_admin_bypass gate, but the import page itself demanded a membership
  and sent that super admin away. It now applies the tenant page's rule.
  """
  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  defp put_bypass(enabled) do
    global = Application.get_env(:reactive_proxy, :features, %{})

    ReactiveProxy.Licensing.put_test_override(
      :features,
      Map.put(global, :super_admin_bypass, enabled)
    )
  end

  setup %{conn: conn} do
    home = create_tenant()
    other = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    %{conn: log_in_user(conn, admin), other: other}
  end

  test "a super admin with the gate opens the page for a tenant they are not in", %{
    conn: conn,
    other: other
  } do
    put_bypass(true)
    {:ok, view, _html} = live(conn, "/import?tenant_id=#{other.id}")
    assert render(view) =~ other.name
  end

  test "without the gate the page still refuses", %{conn: conn, other: other} do
    put_bypass(false)

    assert {:error, {:live_redirect, %{to: "/tests", flash: flash}}} =
             live(conn, "/import?tenant_id=#{other.id}")

    assert flash["error"] =~ "You do not have access to this tenant"
  end
end
