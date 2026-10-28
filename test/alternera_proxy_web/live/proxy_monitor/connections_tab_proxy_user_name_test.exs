defmodule AlterneraProxyWeb.ProxyMonitor.ConnectionsTabProxyUserNameTest do
  @moduledoc """
  The tenant's proxy users are a roster that `ProxyUser`'s read policy shows
  to tenant and test admins only. The connections tab read a connection's
  proxy-user name with a raw join on `proxy_users`, so a log viewer saw the
  roster there one expanded row at a time. The name now comes from the proxy
  users the viewer may read; anyone else sees the id.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest
  import AlterneraProxy.ListFixtures
  import AlterneraProxy.TestHelpers

  @tab "/monitor?monitor_tab=connections"

  setup do
    tenant = create_tenant()
    proxy_user = create_proxy_user(tenant, %{display_name: "Billing Robot"})
    row = create_inbound_connection(tenant)

    # The recorder sets it at authentication; the create action does not take it.
    {1, _} =
      from(c in "inbound_connections", where: c.id == type(^row.id, :binary_id))
      |> AlterneraProxy.Repo.update_all(set: [proxy_user_id: Ecto.UUID.dump!(proxy_user.id)])

    %{tenant: tenant, proxy_user: proxy_user, row: row}
  end

  defp member(tenant, role) do
    user = create_user(%{auto_pause_on_expand: false})
    create_membership(user, tenant, role)

    Ash.update!(user, %{current_tenant_id: tenant.id},
      action: :set_current_tenant,
      authorize?: false
    )
  end

  defp expanded_html(conn, user, row) do
    {:ok, view, _html} = live(log_in_user(conn, user), @tab)
    render_async(view, 5_000)

    view
    |> with_target("#connections-tab")
    |> render_click("toggle_expand", %{"id" => row.id})
  end

  test "a log viewer sees the proxy user's id, not its name", ctx do
    html = expanded_html(ctx.conn, member(ctx.tenant, "log_viewer"), ctx.row)

    refute html =~ "Billing Robot"
    assert html =~ ctx.proxy_user.id
  end

  test "a tenant admin sees the name", ctx do
    html = expanded_html(ctx.conn, member(ctx.tenant, "tenant_admin"), ctx.row)

    assert html =~ "Billing Robot"
  end
end
