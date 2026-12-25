defmodule AlterneraWeb.ProxyMonitor.ConnectionsTabClientNameTest do
  @moduledoc """
  The tenant's clients are a roster that `Client`'s read policy shows
  to tenant admins and developers only. The connections tab read a connection's
  client name with a raw join on `clients`, so a log viewer saw the
  roster there one expanded row at a time. The name now comes from the
  clients the viewer may read; anyone else sees the id.
  """

  use AlterneraWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Alternera.ListFixtures
  import Alternera.TestHelpers

  @tab "/monitor?monitor_tab=connections"

  setup do
    tenant = create_tenant()
    client = create_client(tenant, %{display_name: "Billing Robot"})
    row = create_inbound_connection(tenant)

    # The recorder sets it at authentication; the create action does not take it.
    {1, _} =
      from(c in "inbound_connections", where: c.id == type(^row.id, :binary_id))
      |> Alternera.Repo.update_all(set: [client_id: Ecto.UUID.dump!(client.id)])

    %{tenant: tenant, client: client, row: row}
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

  test "a log viewer sees the client's id, not its name", ctx do
    html = expanded_html(ctx.conn, member(ctx.tenant, "log_viewer"), ctx.row)

    refute html =~ "Billing Robot"
    assert html =~ ctx.client.id
  end

  test "a tenant admin sees the name", ctx do
    html = expanded_html(ctx.conn, member(ctx.tenant, "tenant_admin"), ctx.row)

    assert html =~ "Billing Robot"
  end
end
