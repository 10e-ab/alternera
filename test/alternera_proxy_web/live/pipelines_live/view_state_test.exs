defmodule AlterneraProxyWeb.PipelinesLive.ViewStateTest do
  @moduledoc """
  Coverage for the Pipelines tree-view URL persistence:

    * Removing the last grouping pill writes `?pipelines_group_by=none` to the URL
      so the "no grouping" choice is distinguishable from the param being absent.

    * A bare `/pipelines` visit applies the default grouping (host).

    * `/pipelines?pipelines_group_by=none` honors the explicit choice without
      letting `maybe_set_default_group_keys` overwrite it.

    * Dragging a pill writes the new order to the URL.

    * Opening a pipeline from the tree keeps the list's query string, so
      closing the editor returns to the same grouping.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "R1",
        host_pattern: "a.example.com",
        priority: 10
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  test "removing last group key writes pipelines_group_by=none to the URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines")
    assert has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='host']")

    view
    |> element("button[phx-click='remove_group_key'][phx-value-key='host']")
    |> render_click()

    path = assert_patch(view)
    assert path =~ "pipelines_group_by=none"
  end

  test "bare /pipelines applies the default host grouping", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines")
    assert has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='host']")
  end

  test "/pipelines?pipelines_group_by=none honors the no-grouping choice", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_group_by=none")

    refute has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='host']"),
           "default host grouping must not be re-applied when URL explicitly opts out"
  end

  test "/pipelines?pipelines_group_by=name applies the specified grouping", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_group_by=name")

    assert has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='name']")
    refute has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='host']")
  end

  test "the pills are draggable once there are two of them", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_group_by=host,name")

    assert has_element?(view, "#pipelines-group-by-keys[phx-hook='SortableGroupBy']")
    assert has_element?(view, "#pipelines-group-by-keys .group-key-pill.drag-handle")
  end

  test "reordering the pills writes the new order to the URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_group_by=host,name")

    view
    |> element("#pipelines-group-by-keys")
    |> render_hook("reorder_group_keys", %{"from" => 1, "to" => 0})

    assert assert_patch(view) =~ "pipelines_group_by=name%2Chost"
  end

  test "opening the editor keeps the grouping for the way back", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_group_by=name&pipelines_expanded=0")

    # `open_editor` (no longer behind a tree button) patches to the editor
    # route with the list's query string.
    render_click(view, "open_editor", %{"id" => pipeline.id})

    edit_path = assert_patch(view)
    assert edit_path =~ "/pipelines/#{pipeline.id}/edit?"
    assert edit_path =~ "pipelines_group_by=name"

    render_click(view, "close_editor", %{})
    back = assert_patch(view)
    assert back =~ "pipelines_group_by=name"
  end

  test "a bare visit groups by the tenant's default, skipping keys no pipeline carries", %{
    conn: conn,
    tenant: tenant
  } do
    tenant
    |> Ash.Changeset.for_update(:update_tree_views, %{
      default_pipeline_organize_by: ["missing", "name"]
    })
    |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(
      tenant.id,
      Ash.get!(AlterneraProxy.Accounts.Tenant, tenant.id, authorize?: false)
    )

    {:ok, view, _html} = live(conn, "/pipelines")

    assert has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='name']")
    refute has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='host']")
    refute has_element?(view, "button[phx-click='remove_group_key'][phx-value-key='missing']")
  end
end
