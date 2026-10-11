defmodule ReactiveProxyWeb.TenantShow.SettingsTabSpoolThresholdTest do
  @moduledoc """
  The spool threshold (`spool_threshold_bytes`) on the Proxy Settings card:
  the input shows the tenant's value, a save stores it through the same
  update as the body caps, a value below the minimum shows the resource's
  error and stores nothing, and an empty box writes the default back.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Settings.Defaults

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

  defp save(view, params) do
    view
    |> form("#edit-proxy-form", %{"form" => params})
    |> render_submit()
  end

  defp stored(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  defp set_threshold!(tenant, value) do
    Tenant.update!(tenant, %{spool_threshold_bytes: value}, authorize?: false)
  end

  test "the input renders with the tenant's value, its minimum and step", %{
    conn: conn,
    tenant: tenant
  } do
    set_threshold!(tenant, 524_288)
    view = open_proxy_form(conn, tenant)

    assert has_element?(
             view,
             "#edit-proxy-form input#tenant-settings-spool-threshold-bytes" <>
               "[name='form[spool_threshold_bytes]'][value='524288']" <>
               "[min='#{Defaults.spool_threshold_min_bytes()}'][step='1024']"
           )

    refute has_element?(view, "#tenant-settings-spool-threshold-bytes[max]")
    assert has_element?(view, "#tenant-settings-spool-threshold-bytes-help", "65,536")
  end

  test "saving 262144 stores it", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    save(view, %{"spool_threshold_bytes" => "262144"})

    refute has_element?(view, "#edit-proxy-form")
    assert stored(tenant).spool_threshold_bytes == 262_144
  end

  test "a value below the minimum shows the error and stores nothing", %{
    conn: conn,
    tenant: tenant
  } do
    set_threshold!(tenant, 524_288)
    view = open_proxy_form(conn, tenant)

    save(view, %{"spool_threshold_bytes" => "1024"})

    assert has_element?(view, "#edit-proxy-form-error", "spool_threshold_bytes")
    assert has_element?(view, "#edit-proxy-form-error", "65536")
    assert has_element?(view, "#edit-proxy-form")
    assert stored(tenant).spool_threshold_bytes == 524_288
  end

  test "an empty box writes the default", %{conn: conn, tenant: tenant} do
    set_threshold!(tenant, 524_288)
    view = open_proxy_form(conn, tenant)

    save(view, %{"spool_threshold_bytes" => ""})

    refute has_element?(view, "#edit-proxy-form")
    assert stored(tenant).spool_threshold_bytes == Defaults.spool_threshold_bytes()
    assert stored(tenant).spool_threshold_bytes == 1_048_576
  end
end
