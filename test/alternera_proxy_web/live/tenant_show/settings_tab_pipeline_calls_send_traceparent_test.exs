defmodule AlterneraProxyWeb.TenantShow.SettingsTabPipelineCallsSendTraceparentTest do
  @moduledoc """
  The "Send a traceparent on pipeline calls" checkbox on the Settings page
  (`pipeline_calls_send_traceparent`, recording group): off by default,
  saved like the page's other checkboxes, and a stored value shown ticked.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant

  @checkbox "#tenant-settings-form input#tenant-settings-pipeline-calls-send-traceparent"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp open_proxy_form(conn, tenant) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=settings")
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
    |> form("#tenant-settings-form", %{"form" => %{"pipeline_calls_send_traceparent" => "true"}})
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

    # An unticked box posts the hidden "false" before it.
    view
    |> form("#tenant-settings-form", %{"form" => %{"pipeline_calls_send_traceparent" => "false"}})
    |> render_change()

    refute has_element?(view, @checkbox <> "[checked]")

    view |> form("#tenant-settings-form") |> render_submit()

    assert stored(tenant).pipeline_calls_send_traceparent == false
  end
end
