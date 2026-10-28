defmodule AlterneraProxyWeb.TenantShow.SettingsTabWebsocketCloseOnRecordingStopTest do
  @moduledoc """
  The "Close a WebSocket session when its recording stops" checkbox on the
  Proxy Settings card (`websocket_close_on_recording_stop`, recording group):
  off by default, saved like the card's other checkboxes, and shown on the
  read-only card.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant

  @checkbox "#edit-proxy-form input#tenant-settings-websocket-close-on-recording-stop"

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
    |> Ash.Changeset.for_update(:update_recording, %{websocket_close_on_recording_stop: true},
      authorize?: false
    )
    |> Ash.update!(authorize?: false)
  end

  test "the form has the checkbox, unticked by default", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    assert has_element?(
             view,
             @checkbox <>
               "[type='checkbox'][name='form[websocket_close_on_recording_stop]'][value='true']"
           )

    refute has_element?(view, @checkbox <> "[checked]")
  end

  test "ticking the box and saving stores true", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    # `form/3` refuses a field the rendered form does not have.
    view
    |> form("#edit-proxy-form", %{"form" => %{"websocket_close_on_recording_stop" => "true"}})
    |> render_submit()

    assert stored(tenant).websocket_close_on_recording_stop == true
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

    assert stored(tenant).websocket_close_on_recording_stop == false
  end

  test "the read-only card says what happens when recording stops", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    assert has_element?(
             view,
             "#tenant-settings-websocket-recording-stop-summary",
             "Session continues unrecorded"
           )

    turn_on!(tenant)
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    assert has_element?(
             view,
             "#tenant-settings-websocket-recording-stop-summary",
             "Session is closed"
           )
  end
end
