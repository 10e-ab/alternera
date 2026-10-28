defmodule AlterneraProxyWeb.TenantShow.SettingsTabTreeViewsTest do
  @moduledoc """
  The Tree views card edits the default Organize by of the Tests, Pipelines
  and Search trees. The Tests default stays in the testing field group, so
  the Testing card must no longer submit it: a save there would otherwise
  clear it.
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
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='tree_views']")
    |> render_click()

    assert has_element?(
             view,
             "#tenant-settings-default_test_organize_by[value='host, path, method']"
           )

    view
    |> form("#edit-tree-views-form",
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

  test "a Testing card save keeps the Tests default", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='testing']")
    |> render_click()

    refute has_element?(view, "#edit-testing-form input[name='form[default_test_organize_by]']")

    view |> form("#edit-testing-form") |> render_submit()

    assert Ash.get!(Tenant, tenant.id, authorize?: false).default_test_organize_by ==
             ["host", "path", "method"]
  end
end
