defmodule AlterneraProxyWeb.TenantShow.StorageTabIntervalConversionTest do
  @moduledoc """
  Changing the partition interval converts the retention boxes through days
  and used to floor every result to 1 — turning a 0 (keep forever) into one
  period — and to drop whatever was typed into Compiled versions to keep.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "0 stays 0 and the compiled-versions box keeps its value", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=storage")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='retention_policies']")
    |> render_click()

    view
    |> form("#edit-retention-policies-form", %{
      "partition_interval" => "day",
      "http_exchanges_retention" => "0",
      "pipeline_executions_retention" => "2",
      "compiled_versions_to_keep" => "7"
    })
    |> render_change()

    assert has_element?(view, "input[name='http_exchanges_retention'][value='0']")
    assert has_element?(view, "input[name='pipeline_executions_retention'][value='14']")
    assert has_element?(view, "input[name='compiled_versions_to_keep'][value='7']")
  end
end
