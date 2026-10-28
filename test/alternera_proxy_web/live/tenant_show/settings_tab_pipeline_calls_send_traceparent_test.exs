defmodule AlterneraProxyWeb.TenantShow.SettingsTabPipelineCallsSendTraceparentTest do
  @moduledoc """
  The "Send a traceparent on pipeline calls" checkbox on the Proxy Settings
  card (`pipeline_calls_send_traceparent`, recording group): off by default,
  saved like the card's other checkboxes, and shown on the read-only card.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant

  @checkbox "#edit-proxy-form input#tenant-settings-pipeline-calls-send-traceparent"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # What the browser sends for the card with this box unticked: an unticked
  # checkbox contributes no key at all.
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

  defp turn_on!(tenant) do
    tenant
    |> Ash.Changeset.for_update(:update_recording, %{pipeline_calls_send_traceparent: true},
      authorize?: false
    )
    |> Ash.update!(authorize?: false)
  end

  test "the form has the checkbox, unticked by default", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    assert has_element?(
             view,
             @checkbox <>
               "[type='checkbox'][name='form[pipeline_calls_send_traceparent]'][value='true']"
           )

    refute has_element?(view, @checkbox <> "[checked]")
  end

  test "ticking the box and saving stores true", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    # `form/3` refuses a field the rendered form does not have.
    view
    |> form("#edit-proxy-form", %{"form" => %{"pipeline_calls_send_traceparent" => "true"}})
    |> render_submit()

    assert stored(tenant).pipeline_calls_send_traceparent == true
  end

  test "a stored true shows ticked, and an unticked box saves as false", %{
    conn: conn,
    tenant: tenant
  } do
    turn_on!(tenant)
    view = open_proxy_form(conn, tenant)

    assert has_element?(view, @checkbox <> "[checked]")

    # The test client merges the DOM's checked boxes back into a form-level
    # event, so the events go straight to the component, carrying what the
    # browser sends for an unticked box: no key.
    component = with_target(view, "#settings-tab")
    render_change(component, "update_form", %{"form" => @params})

    refute has_element?(view, @checkbox <> "[checked]")

    render_submit(component, "save_section", %{"form" => @params})

    assert stored(tenant).pipeline_calls_send_traceparent == false
  end

  test "the read-only card says whether a traceparent is sent", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    assert has_element?(
             view,
             "#tenant-settings-pipeline-calls-traceparent-summary",
             "Not sent"
           )

    turn_on!(tenant)
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    assert has_element?(
             view,
             "#tenant-settings-pipeline-calls-traceparent-summary",
             "Sent"
           )
  end
end
