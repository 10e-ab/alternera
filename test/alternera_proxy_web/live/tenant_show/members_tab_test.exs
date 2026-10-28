defmodule AlterneraProxyWeb.TenantShow.MembersTabTest do
  @moduledoc """
  Pagination of the Tenant Members tab.

  The control used to be gated in the template on a hardcoded
  `total_count > 10`. It is now driven by the page count that
  `AlterneraProxyWeb.Live.Shared.Pagination` computes, so a table that exactly
  fills one page shows no control and one row more opens a second page.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    # create_user(current_tenant_id:) also creates the tenant_admin membership,
    # so the admin is itself the first member row.
    admin =
      create_user(%{
        email: "members-admin-#{unique_id}@test.com",
        name: "Members Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, admin: admin, unique_id: unique_id}
  end

  defp add_members(tenant, unique_id, count) do
    Enum.map(1..count, fn n ->
      email = "member-#{unique_id}-#{n}@test.com"
      user = create_user(%{email: email})
      create_membership(user, tenant, "log_viewer")
      email
    end)
  end

  # `user.email` is an Ash.CiString, not a binary — String.contains?/2 needs the string.
  defp emails_shown(html, emails),
    do: Enum.filter(emails, &String.contains?(html, to_string(&1)))

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=members"

  describe "member list pagination" do
    test "a table that exactly fills one page renders no pagination control", %{
      conn: conn,
      tenant: tenant,
      admin: admin,
      unique_id: unique_id
    } do
      # 9 + the admin's own membership = 10, one full page.
      emails = [to_string(admin.email) | add_members(tenant, unique_id, 9)]

      conn = log_in_user(conn, admin)
      {:ok, view, html} = live(conn, tab_path(tenant))

      assert length(emails_shown(html, emails)) == 10
      refute has_element?(view, "button[phx-click='members_page']")
    end

    test "one row past a full page opens a second page holding it", %{
      conn: conn,
      tenant: tenant,
      admin: admin,
      unique_id: unique_id
    } do
      emails = [to_string(admin.email) | add_members(tenant, unique_id, 10)]

      conn = log_in_user(conn, admin)
      {:ok, view, html} = live(conn, tab_path(tenant))

      first_page = emails_shown(html, emails)
      assert length(first_page) == 10

      assert has_element?(view, "button[phx-click='members_page'][phx-value-page='2']")

      second_page =
        view
        |> element("button[phx-click='members_page'][phx-value-page='2']")
        |> render_click()
        |> emails_shown(emails)

      # The one member the first page could not hold, and no other.
      assert length(second_page) == 1
      assert MapSet.new(first_page ++ second_page) == MapSet.new(emails)
    end
  end
end
