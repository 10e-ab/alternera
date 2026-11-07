defmodule AlterneraProxyWeb.TenantShow.SettingsTabTreeViewsTest do
  @moduledoc """
  The Tree views section of the Display page edits the default Organize by
  of the Tests, Pipelines and Search trees. The Tests default stays in the
  testing field group, so the Auto-mock and staleness page must not submit
  it: a save there would otherwise clear it.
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

  test "saving the card stores each list's keys in order", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=display")

    assert has_element?(
             view,
             "#tenant-settings-default_test_organize_by[value='host, path, method']"
           )

    view
    |> form("#tenant-settings-form",
      form: %{
        "default_test_organize_by" => "api, resource",
        "default_pipeline_organize_by" => " app ,endpoint",
        "default_search_organize_by" => "host, status"
      }
    )
    |> render_submit()

    stored = Ash.get!(Tenant, tenant.id, authorize?: false)
    assert stored.default_test_organize_by == ["api", "resource"]
    assert stored.default_pipeline_organize_by == ["app", "endpoint"]
    assert stored.default_search_organize_by == ["host", "status"]
  end

  test "an Auto-mock and staleness save keeps the Tests default", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=automock")

    refute has_element?(
             view,
             "#tenant-settings-form input[name='form[default_test_organize_by]']"
           )

    view
    |> form("#tenant-settings-form", %{"form" => %{"strip_mock_response_headers" => "x-strip"}})
    |> render_submit()

    stored = Ash.get!(Tenant, tenant.id, authorize?: false)
    assert stored.strip_mock_response_headers == ["x-strip"]
    assert stored.default_test_organize_by == ["host", "path", "method"]
  end
end
