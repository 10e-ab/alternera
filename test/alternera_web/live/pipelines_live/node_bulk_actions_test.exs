defmodule AlterneraWeb.PipelinesLive.NodeBulkActionsTest do
  @moduledoc """
  Coverage for the tree-view node-level bulk actions on the Pipelines page:
  enable/disable/delete all pipelines under a group node, including the
  already-in-state guard branches and the partial-failure error reporting.

  async: false — the bulk actions run in an unsupervised Task, which only
  reaches the DB when the sandbox is in shared mode.
  """

  use AlterneraWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.PipelineFactory

  alias Alternera.Pipelines.Pipeline

  # Notification push-events can lag behind the async bulk Task
  @notify_timeout 5_000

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

    # Two pipelines sharing a host so the default host grouping puts them under
    # one tree group node (path "0")
    enabled_pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Bulk A",
        host_pattern: "bulk.example.com",
        priority: 10,
        enabled: true
      })

    disabled_pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Bulk B",
        host_pattern: "bulk.example.com",
        priority: 20,
        enabled: false
      })

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     enabled_pipeline: enabled_pipeline,
     disabled_pipeline: disabled_pipeline}
  end

  defp reload_pipeline(id, tenant_id) do
    Ash.get(Pipeline, id, tenant: tenant_id, authorize?: false)
  end

  # Enable and Disable stand on the group's switch and in its menu.
  defp click_node_action(view, event)
       when event in ["node_enable_pipelines", "node_disable_pipelines"] do
    view
    |> element("#pipelines-tree-node-enabled-0[phx-click='#{event}']")
    |> render_click()
  end

  defp click_node_action(view, event) do
    view
    |> element("button[phx-click='#{event}'][phx-value-path='0']")
    |> render_click()
  end

  test "node enable-all enables every pipeline in the group", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines")

    click_node_action(view, "node_enable_pipelines")

    assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
    assert msg == "Enabled 2 pipelines"

    assert {:ok, %{enabled: true}} = reload_pipeline(ctx.enabled_pipeline.id, ctx.tenant.id)
    assert {:ok, %{enabled: true}} = reload_pipeline(ctx.disabled_pipeline.id, ctx.tenant.id)

    # Guard branch: the switch now sends node_disable_pipelines, so exercise
    # the server-side no-op guard by pushing the event directly
    render_click(view, "node_enable_pipelines", %{"path" => "0"})
    assert_push_event(view, "notification", %{type: "info", message: info}, @notify_timeout)
    assert info == "All pipelines already enabled"
  end

  test "node disable-all disables every pipeline in the group", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines")

    # The group switch is half-on (one of two enabled): its first click
    # turns the group on, the second off.
    click_node_action(view, "node_enable_pipelines")
    assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)
    click_node_action(view, "node_disable_pipelines")

    assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
    assert msg == "Disabled 2 pipelines"

    assert {:ok, %{enabled: false}} = reload_pipeline(ctx.enabled_pipeline.id, ctx.tenant.id)
    assert {:ok, %{enabled: false}} = reload_pipeline(ctx.disabled_pipeline.id, ctx.tenant.id)

    render_click(view, "node_disable_pipelines", %{"path" => "0"})
    assert_push_event(view, "notification", %{type: "info", message: info}, @notify_timeout)
    assert info == "All pipelines already disabled"
  end

  test "a half-on group is turned off from its menu", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines")

    view
    |> element("#pipelines-tree-node-menu-0 [phx-click=node_disable_pipelines]")
    |> render_click()

    assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)
    assert {:ok, %{enabled: false}} = reload_pipeline(ctx.enabled_pipeline.id, ctx.tenant.id)
  end

  test "node delete-all deletes every pipeline in the group", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines")

    click_node_action(view, "node_delete_pipelines")

    assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
    assert msg == "Deleted 2 pipelines"

    assert {:error, _} = reload_pipeline(ctx.enabled_pipeline.id, ctx.tenant.id)
    assert {:error, _} = reload_pipeline(ctx.disabled_pipeline.id, ctx.tenant.id)
  end

  test "partial failure is reported with the failed/total counts", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines")

    # Drive the completion handler directly - fabricating a real partial Ash
    # bulk failure is not deterministic, but the reporting branch is
    send(view.pid, {:pipelines_node_bulk_complete, "0", :enable, %{total: 5, errors: 2}})

    assert_push_event(view, "notification", %{type: "error", message: msg}, @notify_timeout)
    assert msg == "2 of 5 pipelines failed to enable"
  end
end
