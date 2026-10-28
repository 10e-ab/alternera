defmodule AlterneraProxyWeb.TenantShow.SettingsTabPipelineErrorDetailTest do
  @moduledoc """
  The pipeline error detail (`pipeline_error_detail`) on the Proxy
  Settings card: the read-only badge, the select with the tenant's value,
  and a save that stores the chosen level.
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

  defp open_proxy_form(conn, tenant) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='proxy']")
    |> render_click()

    view
  end

  defp stored(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  test "the read-only card shows the level", %{conn: conn, tenant: tenant} do
    Tenant.update!(tenant, %{pipeline_error_detail: :pipeline}, authorize?: false)
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    assert has_element?(view, "#tenant-settings-pipeline-error-detail-value", "Pipeline")
  end

  test "the select shows the tenant's level", %{conn: conn, tenant: tenant} do
    Tenant.update!(tenant, %{pipeline_error_detail: :full}, authorize?: false)
    view = open_proxy_form(conn, tenant)

    assert has_element?(
             view,
             "#edit-proxy-form select#tenant-settings-pipeline-error-detail" <>
               "[name='form[pipeline_error_detail]'] option[value='full'][selected]"
           )
  end

  test "saving a level stores it", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    view
    |> form("#edit-proxy-form", %{"form" => %{"pipeline_error_detail" => "pipeline"}})
    |> render_submit()

    refute has_element?(view, "#edit-proxy-form")
    assert stored(tenant).pipeline_error_detail == :pipeline
  end
end
