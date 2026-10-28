defmodule AlterneraProxyWeb.TenantShow.SettingsTabDecompressionTest do
  @moduledoc """
  Unticking Enable Response Decompression and then changing any other field
  used to re-tick the box: the form was seeded with a boolean while a change
  event replaces the form data with string params, and an unticked box sends
  nothing. The box now follows the submitted value like the other checkboxes.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  @params %{
    "allowed_inbound_protocols" => ["http1", "https1"],
    "allowed_outbound_protocols" => ["http1", "https1"],
    "recording_mode" => "record_all",
    "retry_policy" => "safe"
  }

  test "an unticked box stays unticked across a change event and saves as off", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='proxy']")
    |> render_click()

    assert has_element?(
             view,
             "#edit-proxy-form input[name='form[enable_response_decompression]'][checked]"
           )

    # The change event carries no enable_response_decompression key, exactly
    # as the browser sends it for an unticked checkbox. The test client
    # merges the DOM's checked boxes back into any form-level event, so the
    # events go straight to the component instead.
    component = with_target(view, "#settings-tab")
    render_change(component, "update_form", %{"form" => @params})

    refute has_element?(
             view,
             "#edit-proxy-form input[name='form[enable_response_decompression]'][checked]"
           )

    render_submit(component, "save_section", %{"form" => @params})

    assert Ash.get!(Tenant, tenant.id, authorize?: false).enable_response_decompression == false
  end
end
