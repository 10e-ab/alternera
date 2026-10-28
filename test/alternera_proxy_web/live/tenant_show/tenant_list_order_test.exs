defmodule AlterneraProxyWeb.TenantShow.TenantListOrderTest do
  @moduledoc """
  The Tenant Members and Proxy Users lists issued no `sort`, so a paginated
  member or proxy user could change page between two visits. Members now come
  oldest first, proxy users by display name.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "list-order-admin-#{unique_id}@test.com",
        name: "List Order Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, admin: admin, unique_id: unique_id}
  end

  defp positions(html, needles) do
    Enum.map(needles, fn needle ->
      {pos, _} = :binary.match(html, needle)
      pos
    end)
  end

  test "members are listed in the order they joined", %{
    conn: conn,
    tenant: tenant,
    admin: admin,
    unique_id: unique_id
  } do
    # Names sort against the join order on purpose: "zed" joins before "amy".
    emails =
      for n <- ["zed", "mid", "amy"] do
        email = "#{n}-#{unique_id}@test.com"
        user = create_user(%{email: email})
        create_membership(user, tenant, "log_viewer")
        email
      end

    conn = log_in_user(conn, admin)
    {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=members")

    assert positions(html, emails) == Enum.sort(positions(html, emails))
  end

  test "proxy users are listed by display name", %{conn: conn, tenant: tenant, admin: admin} do
    names =
      for n <- ["Zulu client", "Alpha client", "Mike client"],
          do: "#{n} #{System.unique_integer([:positive])}"

    Enum.each(names, &create_proxy_user(tenant, %{display_name: &1}))

    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=proxy")

    assert_eventually(fn ->
      html = render(view)
      assert Enum.all?(names, &String.contains?(html, &1))
      assert positions(html, Enum.sort(names)) == Enum.sort(positions(html, names))
    end)
  end
end
