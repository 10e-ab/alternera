defmodule AlterneraProxyWeb.TreeEmptyStateTest do
  @moduledoc """
  The labels tree is the default view of Tests and Pipelines, and an item
  with no label sits under "(no …)" there. An empty tree therefore means no
  item matched at all, and says so as the table view does, not as though
  the tenant's items merely lacked labels.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    conn = log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))
    {:ok, conn: conn}
  end

  test "an empty tests tree says no test was found", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tests")
    html = render_async(view)

    assert html =~ "No tests found"
    assert has_element?(view, "#tests-tree-empty-hint", "creating a new test")
    refute html =~ "No labeled"
  end

  test "an empty pipelines tree says no pipeline was found", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines")
    html = render_async(view)

    assert html =~ "No pipelines found"
    assert has_element?(view, "#pipelines-tree-empty-hint", "Create a new pipeline")
    refute html =~ "No labeled"
  end
end
