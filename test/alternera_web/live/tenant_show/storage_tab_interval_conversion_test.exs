defmodule AlterneraWeb.TenantShow.StorageTabIntervalConversionTest do
  @moduledoc """
  Changing the partition interval converts the retention boxes through days
  and used to floor every result to 1 — turning a 0 (keep forever) into one
  period — and to drop whatever was typed into Compiled versions to keep.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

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

  test "hourly can be chosen, converts to hours and is saved", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=storage")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='retention_policies']")
    |> render_click()

    refute has_element?(view, "#partition-interval-hour-note")

    form = form(view, "#edit-retention-policies-form", %{"partition_interval" => "hour"})
    render_change(form, %{"http_exchanges_retention" => "1"})

    assert has_element?(view, "#partition-interval-hour-note")
    assert has_element?(view, "input[name='http_exchanges_retention'][value='168']")

    retention =
      Map.new(
        ~w(http_exchanges websocket_sessions pipeline_executions test_executions
           passthrough_stats certificate_errors performance_metrics inbound_connections
           outbound_connections),
        &{"#{&1}_retention", "72"}
      )

    view
    |> form(
      "#edit-retention-policies-form",
      Map.put(retention, "partition_interval", "hour")
    )
    |> render_submit()

    saved = Ash.get!(Alternera.Accounts.Tenant, tenant.id, authorize?: false)
    assert saved.partition_interval == :hour
    assert saved.http_exchanges_retention == 72
    assert has_element?(view, ".alternera-pill-teal", "Hourly")
  end
end
