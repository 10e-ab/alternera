defmodule AlterneraWeb.Admin.PluginsTabTest do
  @moduledoc """
  The **Plugins** page at both scopes (`AlterneraWeb.Admin.PluginsTab`):
  the switches, the confirmation that lists the pipelines using a plugin,
  a tenant's switch held by the installation's, and the installation
  settings.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TenantDeletionFixtures
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginSwitches

  setup %{conn: conn} do
    enable_super_admin_bypass!()
    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp fail_pipeline(tenant, name) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: name,
      host_pattern: "api.example.com",
      implementation: [%{"plugin" => "fail", "settings" => %{"message" => "no"}}]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  test "lists the plugins, turns one off for every tenant and on again", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/admin?admin_tab=plugins")

    assert has_element?(view, "#plugin-set-switch[aria-checked='true']")
    assert has_element?(view, "#plugin-set-state", "On")

    view |> element("#plugin-set-switch") |> render_click()
    refute has_element?(view, "#plugin-off-modal")
    assert has_element?(view, "#plugin-set-state", "Off for every tenant")
    assert has_element?(view, "#plugin-set-switch[aria-checked='false']")

    view |> element("#plugin-set-switch") |> render_click()
    assert has_element?(view, "#plugin-set-state", "On")
  end

  test "asks before turning off a plugin pipelines use, listing them", %{
    conn: conn,
    tenant: tenant
  } do
    fail_pipeline(tenant, "refuses")
    {:ok, view, _html} = live(conn, "/admin?admin_tab=plugins")

    assert has_element?(view, "#plugin-fail-pipelines", "1")

    view |> element("#plugin-fail-switch") |> render_click()
    assert has_element?(view, "#plugin-off-pipelines", "refuses")
    assert has_element?(view, "#plugin-fail-state", "On")

    view |> element("#plugin-off-confirm") |> render_click()
    refute has_element?(view, "#plugin-off-modal")
    assert has_element?(view, "#plugin-fail-state", "Off for every tenant")
  end

  test "shows the installation settings, not on the tenant page", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, "/admin?admin_tab=plugins")
    assert has_element?(view, "#installation-settings")

    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=plugins")
    refute has_element?(view, "#installation-settings")
  end

  test "a tenant turns a plugin off for itself; the installation's switch holds it", %{
    conn: conn,
    tenant: tenant
  } do
    fail_pipeline(tenant, "refuses")
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=plugins")

    view |> element("#plugin-fail-switch") |> render_click()
    assert has_element?(view, "#plugin-off-pipelines a", "refuses")
    view |> element("#plugin-off-confirm") |> render_click()
    assert has_element?(view, "#plugin-fail-state", "Off for this tenant")

    Alternera.ScopedEnv.put_test_override(:plugin_pins, %{"set" => false})
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=plugins")
    assert has_element?(view, "#plugin-set-state", "Set by configuration")
    assert has_element?(view, "#plugin-set-switch[disabled]")
  end

  test "a tenant's page refuses a switch the installation holds, though the page was stale", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=plugins")
    assert has_element?(view, "#plugin-set-state", "On")

    # The installation turns it off after the tenant's page rendered.
    :ok = PluginSwitches.turn_off("set", nil, "someone@example.com")

    view |> element("#plugin-set-switch") |> render_click()
    assert has_element?(view, "#plugins-result", "may not change")
    assert has_element?(view, "#plugin-set-state", "Off for every tenant")
    assert PluginSwitches.off_reason("set", tenant.id) == :installation
  end
end
