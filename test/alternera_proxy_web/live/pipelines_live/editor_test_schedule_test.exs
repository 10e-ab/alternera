defmodule AlterneraProxyWeb.PipelinesLive.EditorTestScheduleTest do
  @moduledoc """
  Spec 067 S8 (T074): a pipeline's test schedule in the editor's Tests
  panel. A tenant admin sets, edits and removes it; an invalid cron shows
  its error and stores nothing; a member who may not write tests sees the
  schedule but no controls; without `scheduled_pipeline_tests` the panel
  says the schedule waits for licensing.
  """

  # async: false — the module-level Logger override below is process-global.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTestSchedule

  setup do
    for module <- [
          AlterneraProxyWeb.PipelinesLive.TestsPanel,
          AlterneraProxyWeb.PipelinesLive.TestSchedule
        ] do
      Logger.put_module_level(module, :none)
      on_exit(fn -> Logger.delete_module_level(module) end)
    end

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p#{System.unique_integer([:positive])}",
        host_pattern: "parts.example",
        priority: 100,
        implementation: [%{"id" => "up", "plugin" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok,
     tenant: tenant, pipeline: pipeline, admin: MaskingFixtures.member(tenant, "tenant_admin")}
  end

  defp open_tests(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    view |> element("#pipeline-tests-toggle") |> render_click()
    assert has_element?(view, "#pipeline-tests-schedule")
    view
  end

  defp schedules(tenant),
    do: Ash.read!(PipelineTestSchedule, tenant: tenant.id, authorize?: false)

  defp submit(view, cron, enabled \\ "true") do
    view
    |> form("#pipeline-tests-schedule-form", %{
      "schedule" => %{"cron_schedule" => cron, "enabled" => enabled}
    })
    |> render_submit()
  end

  test "a tenant admin sets, edits and removes the pipeline's schedule", ctx do
    view = open_tests(log_in_user(ctx.conn, ctx.admin), ctx.pipeline)

    assert has_element?(view, "#pipeline-tests-schedule-summary", "No schedule")
    view |> element("#pipeline-tests-schedule-edit", "Set schedule") |> render_click()
    submit(view, "*/5 * * * *")

    assert [%{pipeline_id: pipeline_id, labels: nil, cron_schedule: "*/5 * * * *", enabled: true}] =
             schedules(ctx.tenant)

    assert pipeline_id == ctx.pipeline.id
    refute has_element?(view, "#pipeline-tests-schedule-form")
    assert has_element?(view, "#pipeline-tests-schedule-summary [data-cron='*/5 * * * *']")
    assert has_element?(view, "#pipeline-tests-schedule-summary [data-enabled='true']")

    # Edit: a new cron, and paused with the switch.
    view |> element("#pipeline-tests-schedule-edit", "Edit schedule") |> render_click()
    view |> element("#pipeline-tests-schedule-form-enabled") |> render_click()
    assert has_element?(view, "#pipeline-tests-schedule-form-enabled[aria-checked='false']")

    view
    |> form("#pipeline-tests-schedule-form", %{"schedule" => %{"cron_schedule" => "0 6 * * 1-5"}})
    |> render_submit()

    assert [%{cron_schedule: "0 6 * * 1-5", enabled: false}] = schedules(ctx.tenant)
    assert has_element?(view, "#pipeline-tests-schedule-summary [data-enabled='false']", "paused")

    view |> element("#pipeline-tests-schedule-remove") |> render_click()

    assert schedules(ctx.tenant) == []
    assert has_element?(view, "#pipeline-tests-schedule-summary", "No schedule")
    refute has_element?(view, "#pipeline-tests-schedule-remove")
  end

  test "an invalid cron shows its error and stores nothing", ctx do
    view = open_tests(log_in_user(ctx.conn, ctx.admin), ctx.pipeline)
    view |> element("#pipeline-tests-schedule-edit") |> render_click()

    view
    |> form("#pipeline-tests-schedule-form", %{"schedule" => %{"cron_schedule" => "every hour"}})
    |> render_change()

    assert has_element?(view, "#pipeline-tests-schedule-form", "is not a cron expression")

    submit(view, "61 * * * *")

    assert has_element?(view, "#pipeline-tests-schedule-form", "is not a cron expression")
    assert schedules(ctx.tenant) == []
  end

  test "a member who may not write tests sees the schedule but no controls", ctx do
    PipelineTestSchedule
    |> Ash.Changeset.for_create(:create, %{
      pipeline_id: ctx.pipeline.id,
      cron_schedule: "0 * * * *"
    })
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
    view = open_tests(log_in_user(ctx.conn, viewer), ctx.pipeline)

    assert has_element?(view, "#pipeline-tests-schedule-summary [data-cron='0 * * * *']")
    refute has_element?(view, "#pipeline-tests-schedule-edit")
    refute has_element?(view, "#pipeline-tests-schedule-remove")
    refute has_element?(view, "#pipeline-tests-schedule-form")

    # An event pushed by hand is refused, and the schedule stays.
    view
    |> with_target("[id^='pipeline-editor-component-']")
    |> render_click("tests_schedule_remove", %{})

    assert [_schedule] = schedules(ctx.tenant)
  end

  test "without the licence the schedule is kept and the panel says so", ctx do
    view = open_tests(log_in_user(ctx.conn, ctx.admin), ctx.pipeline)
    refute has_element?(view, "#pipeline-tests-schedule-licence")

    Licensing.put_test_override(:features, %{scheduled_pipeline_tests: false})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    view = open_tests(log_in_user(ctx.conn, ctx.admin), ctx.pipeline)
    assert has_element?(view, "#pipeline-tests-schedule-licence", "licence")

    view |> element("#pipeline-tests-schedule-edit") |> render_click()
    submit(view, "0 * * * *")

    assert [%{cron_schedule: "0 * * * *"}] = schedules(ctx.tenant)
    assert has_element?(view, "#pipeline-tests-schedule-licence")
  end
end
