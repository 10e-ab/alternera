defmodule ReactiveProxyWeb.TenantShow.SettingsTabBodyTransformationsTest do
  @moduledoc """
  The body transformations switch and its cost box on the Proxy Settings card.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.Tenant

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  @params %{
    "allowed_inbound_protocols" => ["http1", "https1"],
    "allowed_outbound_protocols" => ["http1", "https1"],
    "recording_mode" => "record_all",
    "retry_policy" => "safe",
    "enable_response_decompression" => "true",
    "body_inspect_max_bytes" => "1048576"
  }

  defp open_proxy_form(conn, tenant) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='proxy']")
    |> render_click()

    view
  end

  defp stored(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  test "the form has the switch unticked and the cost box", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    assert has_element?(view, "#tenant-settings-body-transformations-enabled")

    refute has_element?(
             view,
             "#edit-proxy-form input[name='form[body_transformations_enabled]'][checked]"
           )

    assert has_element?(view, "#tenant-settings-body-transformations-cost")
    assert render(view) =~ "no streaming, added latency and memory"
  end

  test "saving turns it on, and an unticked box turns it off", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)
    component = with_target(view, "#settings-tab")

    render_submit(component, "save_section", %{
      "form" => Map.put(@params, "body_transformations_enabled", "true")
    })

    assert stored(tenant).body_transformations_enabled == true

    view = open_proxy_form(conn, tenant)

    assert has_element?(
             view,
             "#edit-proxy-form input[name='form[body_transformations_enabled]'][checked]"
           )

    render_submit(with_target(view, "#settings-tab"), "save_section", %{"form" => @params})
    assert stored(tenant).body_transformations_enabled == false
  end

  test "the read-only card shows the switch", %{conn: conn, tenant: tenant} do
    {:ok, _view, html} = live(conn, ~p"/tenants/#{tenant.id}")
    assert html =~ "Body transformations"
  end
end
