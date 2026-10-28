defmodule AlterneraProxyWeb.ImportSuperAdminAccessTest do
  @moduledoc """
  The tenant page shows its Import button to a super admin with the
  super_admin_bypass gate, but the import page itself demanded a membership
  and sent that super admin away. It now applies the tenant page's rule.

  The bypass admits any tenant id, so the page also demands a tenant that
  exists and is enabled, as the import API does; before that, a super admin
  could preview and apply into no tenant at all or into a disabled one.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  defp put_bypass(enabled) do
    global = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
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

  describe "with the gate, the tenant must exist and be enabled" do
    setup do
      put_bypass(true)
      :ok
    end

    test "a disabled tenant is refused", %{conn: conn, other: other} do
      Ash.update!(other, %{disabled: true}, action: :update, authorize?: false)

      assert {:error, {:live_redirect, %{to: "/tests", flash: flash}}} =
               live(conn, "/import?tenant_id=#{other.id}")

      assert flash["error"] =~ "This tenant is disabled"
    end

    test "an id that names no tenant is refused", %{conn: conn} do
      for tenant_id <- [Ecto.UUID.generate(), "not-a-uuid"] do
        assert {:error, {:live_redirect, %{to: "/tests", flash: flash}}} =
                 live(conn, "/import?tenant_id=#{tenant_id}")

        assert flash["error"] =~ "Tenant not found"
      end
    end

    test "no tenant at all is refused", %{conn: conn} do
      admin = create_user(%{is_super_admin: true})

      assert {:error, {:live_redirect, %{to: "/tests", flash: flash}}} =
               conn |> recycle() |> log_in_user(admin) |> live("/import")

      assert flash["error"] =~ "No tenant selected"
    end
  end

  test "a member is refused their own tenant once it is disabled", %{conn: conn, other: other} do
    # create_user/1 adds the membership for the current tenant it is given.
    member = create_user(%{current_tenant_id: other.id})
    Ash.update!(other, %{disabled: true}, action: :update, authorize?: false)

    assert {:error, {:live_redirect, %{to: "/tests", flash: flash}}} =
             conn |> recycle() |> log_in_user(member) |> live("/import?tenant_id=#{other.id}")

    assert flash["error"] =~ "This tenant is disabled"
  end
end
