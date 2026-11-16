defmodule AlterneraProxyWeb.TenantShow.SettingsTabTriggersTest do
  @moduledoc """
  The Pipeline triggers card of the Performance page edits the tenant's
  `triggers` settings group: `max_trigger_runs`, shown with its default,
  saved as a number, and an emptied field saved as the default (the
  attribute is never nil).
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

  defp performance_page(conn, tenant),
    do: live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=performance")

  defp stored(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  test "the card shows the field with its default and a help link", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = performance_page(conn, tenant)

    assert has_element?(view, "#settings-card-triggers a[data-help-topic=settings_triggers]")
    assert has_element?(view, "#tenant-settings-max-triggered-runs[value='20']")
    assert has_element?(view, "#tenant-settings-max-triggered-runs[placeholder='20']")
  end

  test "saving stores the number", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = performance_page(conn, tenant)

    view
    |> form("#tenant-settings-form", form: %{"max_trigger_runs" => "5"})
    |> render_submit()

    assert stored(tenant).max_trigger_runs == 5
    refute has_element?(view, "#settings-error-triggers")
    assert has_element?(view, "#tenant-settings-max-triggered-runs[value='5']")
  end

  test "an emptied field saves the default", %{conn: conn, tenant: tenant} do
    tenant
    |> Ash.Changeset.for_update(:update_triggers, %{max_trigger_runs: 3})
    |> Ash.update!(authorize?: false)

    {:ok, view, _html} = performance_page(conn, tenant)
    assert has_element?(view, "#tenant-settings-max-triggered-runs[value='3']")

    view
    |> form("#tenant-settings-form", form: %{"max_trigger_runs" => ""})
    |> render_submit()

    assert stored(tenant).max_trigger_runs == 20
  end

  test "a value past the range is refused on the card", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = performance_page(conn, tenant)

    view
    |> form("#tenant-settings-form", form: %{"max_trigger_runs" => "5000"})
    |> render_submit()

    assert has_element?(view, "#settings-error-triggers")
    assert stored(tenant).max_trigger_runs == 20
  end
end
