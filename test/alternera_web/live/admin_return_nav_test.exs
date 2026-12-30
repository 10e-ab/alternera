defmodule AlterneraWeb.AdminReturnNavTest do
  @moduledoc """
  End-to-end coverage for the navbar "Admin" link remembering the detail page a
  super admin was last on (`admin_tenant` / `admin_user`), rather than always
  dropping them on the list. Drives the real pages so the layout, the three
  `build_*_uri/1,2` stamping sites, and the "← Back to Tenants" / "← Back to
  Users" links are all exercised together.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  # The navbar Admin entry is the only link bound to the "G A" shortcut.
  @admin_nav ~s(a[data-shortcut="G A"])

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    super_admin =
      create_user(%{
        email: "admin-return-#{unique_id}@test.com",
        name: "Admin Return #{unique_id}",
        is_super_admin: true
      })

    other =
      create_user(%{
        email: "admin-return-other-#{unique_id}@test.com",
        name: "Other User #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, super_admin: super_admin, other: other}
  end

  defp nav_points_at?(view, path), do: has_element?(view, @admin_nav <> ~s([href^="#{path}"]))
  defp nav_carries?(view, param), do: has_element?(view, @admin_nav <> ~s([href*="#{param}"]))

  describe "tenant page" do
    test "the navbar Admin link points back at the tenant being viewed", %{
      conn: conn,
      super_admin: super_admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, super_admin)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}")
      render_async(view, 5_000)

      assert nav_points_at?(view, "/tenants/#{tenant.id}")
      assert nav_carries?(view, "admin_tenant=#{tenant.id}")
    end

    test "the memory survives a trip to another page", %{
      conn: conn,
      super_admin: super_admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, super_admin)

      # The tenant page hands this query to every nav link, so arriving at
      # /monitor with it is exactly what a click on "Monitor" produces.
      {:ok, view, _html} = live(conn, "/monitor?admin_tenant=#{tenant.id}")
      render_async(view, 5_000)

      assert nav_points_at?(view, "/tenants/#{tenant.id}")
    end

    test "the memory rides along across tenant tab switches", %{
      conn: conn,
      super_admin: super_admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, super_admin)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}")
      render_async(view, 5_000)

      render_click(view, "switch_tab", %{"tab" => "clients"})
      assert_patch(view)

      assert nav_points_at?(view, "/tenants/#{tenant.id}")
      assert nav_carries?(view, "tenants_tab=clients")
    end

    test "the Tenants crumb forgets the tenant and lands on the tenants list", %{
      conn: conn,
      super_admin: super_admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, super_admin)
      # Deep link: no admin_tab, so /admin would otherwise default to users.
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}")
      render_async(view, 5_000)

      assert has_element?(view, "#tenant-crumb-0", "Tenants")
      assert has_element?(view, ~s(#tenant-crumb-0[href^="/admin"]))
      assert has_element?(view, ~s(#tenant-crumb-0[href*="admin_tab=tenants"]))
      refute has_element?(view, ~s(#tenant-crumb-0[href*="admin_tenant"]))
    end

    test "the sidebar leads back to the list, under the sections and the main menu", %{
      conn: conn,
      super_admin: super_admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, super_admin)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}")
      render_async(view, 5_000)

      for row <- ["#page-sections #sidebar-back", "#main-nav-links #sidebar-menu-back"] do
        assert has_element?(view, ~s(#{row}[href*="admin_tab=tenants"]), "Back to Tenants")
        refute has_element?(view, ~s(#{row}[href*="admin_tenant"]))
      end
    end
  end

  describe "user page" do
    test "the navbar Admin link points back at the user being viewed", %{
      conn: conn,
      super_admin: super_admin,
      other: other
    } do
      conn = log_in_user(conn, super_admin)
      {:ok, view, _html} = live(conn, "/users/#{other.id}")
      render_async(view, 5_000)

      assert nav_points_at?(view, "/users/#{other.id}")
      assert nav_carries?(view, "admin_user=#{other.id}")
    end

    test "the sidebar leads back to the list of users", %{
      conn: conn,
      super_admin: super_admin,
      other: other
    } do
      conn = log_in_user(conn, super_admin)
      {:ok, view, _html} = live(conn, "/users/#{other.id}")
      render_async(view, 5_000)

      row = "#main-nav-links #sidebar-menu-back"
      assert has_element?(view, ~s(#{row}[href*="admin_tab=users"]), "Back to Users")
    end

    test "opening a user forgets a remembered tenant (and vice versa)", %{
      conn: conn,
      super_admin: super_admin,
      tenant: tenant,
      other: other
    } do
      conn = log_in_user(conn, super_admin)

      {:ok, user_view, _html} = live(conn, "/users/#{other.id}?admin_tenant=#{tenant.id}")
      render_async(user_view, 5_000)

      assert nav_points_at?(user_view, "/users/#{other.id}")
      refute nav_carries?(user_view, "admin_tenant")

      {:ok, tenant_view, _html} = live(conn, "/tenants/#{tenant.id}?admin_user=#{other.id}")
      render_async(tenant_view, 5_000)

      assert nav_points_at?(tenant_view, "/tenants/#{tenant.id}")
      refute nav_carries?(tenant_view, "admin_user")
    end

    test "the Users crumb forgets the user and lands on the users list", %{
      conn: conn,
      super_admin: super_admin,
      other: other
    } do
      conn = log_in_user(conn, super_admin)
      {:ok, view, _html} = live(conn, "/users/#{other.id}?admin_tab=tenants")
      render_async(view, 5_000)

      assert has_element?(view, "#user-crumb-0", "Users")
      assert has_element?(view, ~s(#user-crumb-0[href="/admin?admin_tab=users"]))
    end
  end

  describe "admin list" do
    test "landing on /admin clears the memory, so Admin stays the list", %{
      conn: conn,
      super_admin: super_admin,
      tenant: tenant
    } do
      conn = log_in_user(conn, super_admin)
      {:ok, view, _html} = live(conn, "/admin?admin_tab=tenants&admin_tenant=#{tenant.id}")
      render_async(view, 5_000)

      assert nav_points_at?(view, "/admin")
      assert nav_carries?(view, "admin_tab=tenants")
      refute nav_carries?(view, "admin_tenant")
    end
  end

  describe "hardening" do
    test "a non-UUID param is ignored rather than routed to", %{
      conn: conn,
      super_admin: super_admin
    } do
      conn = log_in_user(conn, super_admin)
      {:ok, view, _html} = live(conn, "/monitor?admin_tenant=not-a-uuid")
      render_async(view, 5_000)

      assert nav_points_at?(view, "/admin")
    end

    test "a tenant that no longer exists redirects to the list without the memory", %{
      conn: conn,
      super_admin: super_admin
    } do
      conn = log_in_user(conn, super_admin)
      missing = Ecto.UUID.generate()

      assert {:error, {:redirect, %{to: "/admin"}}} = live(conn, "/tenants/#{missing}")
    end
  end
end
