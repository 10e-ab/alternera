defmodule AlterneraProxyWeb.TenantShow.StorageTabRetentionErrorsTest do
  @moduledoc """
  A refused retention save used to be silent: the error was assigned but no
  template rendered it. The form now shows the reason above its fields.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "an emptied retention box is refused with a visible reason", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=storage")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='retention_policies']")
    |> render_click()

    html =
      view
      |> form("#edit-retention-policies-form", %{"http_exchanges_retention" => ""})
      |> render_submit()

    assert html =~ "http_exchanges_retention"
    assert has_element?(view, "#edit-retention-policies-form #retention-policies-error")
    refute html =~ "Unknown error"
  end
end
