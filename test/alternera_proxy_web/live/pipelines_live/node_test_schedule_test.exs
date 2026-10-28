defmodule AlterneraProxyWeb.PipelinesLive.NodeTestScheduleTest do
  @moduledoc """
  Spec 067 S8 (T074): a test schedule on a node of the Pipelines tree. A
  tenant admin sets it from the node's **Schedule tests…** action, the
  node then shows a clock with the cron, and the schedule can be edited
  and removed. A member who may not write tests sees the clock but not the
  action. Without `scheduled_pipeline_tests` the modal says the schedule
  waits for licensing.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTestSchedule

  setup do
    for module <- [AlterneraProxyWeb.PipelinesLive.TestSchedule] do
      Logger.put_module_level(module, :none)
      on_exit(fn -> Logger.delete_module_level(module) end)
    end

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    # Grouped by team: "google" is node 0, "erp" node 1.
    for {host, team} <- [{"a.example", "erp"}, {"c.example", "google"}] do
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p#{System.unique_integer([:positive])}",
        host_pattern: host,
        labels: %{"team" => team},
        implementation: [%{"id" => "up", "plugin" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    {:ok, tenant: tenant, admin: MaskingFixtures.member(tenant, "tenant_admin")}
  end

  defp open_tree(conn) do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_group_by=team")
    view
  end

  defp schedules(tenant),
    do: Ash.read!(PipelineTestSchedule, tenant: tenant.id, authorize?: false)

  test "a tenant admin sets a node's schedule and the node shows it", ctx do
    view = open_tree(log_in_user(ctx.conn, ctx.admin))
    refute has_element?(view, "#pipelines-tree-node-scheduled-1")

    view |> element("#pipelines-tree-node-schedule-1") |> render_click()
    assert has_element?(view, "#node-schedule-label", "team: erp")
    refute has_element?(view, "#node-schedule-licence")

    view
    |> form("#node-schedule-form", %{"schedule" => %{"cron_schedule" => "*/30 * * * *"}})
    |> render_submit()

    assert [%{labels: [["team", "erp"]], pipeline_id: nil, cron_schedule: "*/30 * * * *"}] =
             schedules(ctx.tenant)

    refute has_element?(view, "#node-schedule-modal")

    assert has_element?(
             view,
             "#pipelines-tree-node-scheduled-1[data-cron='*/30 * * * *'][title*='*/30 * * * *']"
           )

    refute has_element?(view, "#pipelines-tree-node-scheduled-0")

    # Edit it: paused, the clock follows.
    view |> element("#pipelines-tree-node-schedule-1") |> render_click()
    assert has_element?(view, "#node-schedule-summary [data-cron='*/30 * * * *']")
    view |> element("#node-schedule-form-enabled") |> render_click()
    view |> form("#node-schedule-form") |> render_submit()

    assert [%{enabled: false}] = schedules(ctx.tenant)
    assert has_element?(view, "#pipelines-tree-node-scheduled-1[data-enabled='false']")

    # Remove it.
    view |> element("#pipelines-tree-node-schedule-1") |> render_click()
    view |> element("#node-schedule-remove") |> render_click()

    assert schedules(ctx.tenant) == []
    refute has_element?(view, "#pipelines-tree-node-scheduled-1")
  end

  test "an invalid cron keeps the modal open with its error", ctx do
    view = open_tree(log_in_user(ctx.conn, ctx.admin))
    view |> element("#pipelines-tree-node-schedule-0") |> render_click()

    view
    |> form("#node-schedule-form", %{"schedule" => %{"cron_schedule" => "not a cron"}})
    |> render_submit()

    assert has_element?(view, "#node-schedule-form", "is not a cron expression")
    assert schedules(ctx.tenant) == []
  end

  test "a member who may not write tests sees the clock, not the action", ctx do
    PipelineTestSchedule
    |> Ash.Changeset.for_create(:create, %{labels: [["team", "erp"]], cron_schedule: "0 * * * *"})
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    view = open_tree(log_in_user(ctx.conn, MaskingFixtures.member(ctx.tenant, "log_viewer")))

    assert has_element?(view, "#pipelines-tree-node-scheduled-1[data-cron='0 * * * *']")
    refute has_element?(view, "#pipelines-tree-node-schedule-1")

    render_click(view, "node_schedule_open", %{"path" => "1"})
    refute has_element?(view, "#node-schedule-modal")
  end

  test "a (no key) group takes a schedule like any other", ctx do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      name: "p#{System.unique_integer([:positive])}",
      host_pattern: "n.example",
      implementation: [%{"id" => "up", "plugin" => "upstream"}]
    })
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    view = open_tree(log_in_user(ctx.conn, ctx.admin))

    assert has_element?(view, "#pipelines-tree-group-toggle-2", "(no team)")
    view |> element("#pipelines-tree-node-schedule-2") |> render_click()
    view |> form("#node-schedule-form") |> render_submit()

    assert Enum.any?(schedules(ctx.tenant), &(&1.labels == [["team", nil]]))
  end

  test "without the licence the modal says the schedule waits for it", ctx do
    Licensing.put_test_override(:features, %{scheduled_pipeline_tests: false})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    view = open_tree(log_in_user(ctx.conn, ctx.admin))
    view |> element("#pipelines-tree-node-schedule-1") |> render_click()

    assert has_element?(view, "#node-schedule-licence", "licence")

    view |> form("#node-schedule-form") |> render_submit()
    assert [%{cron_schedule: "0 * * * *"}] = schedules(ctx.tenant)
    assert has_element?(view, "#pipelines-tree-node-scheduled-1")
  end
end
