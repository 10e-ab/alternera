defmodule AlterneraProxy.Workers.PipelineTestSchedulerTest do
  @moduledoc """
  Spec 067 S8 (T072): scheduled pipeline tests. A schedule runs its scope
  with `trigger: :schedule` and marks its last run; without
  `scheduled_pipeline_tests` the worker does nothing. A schedule takes a
  valid cron, names one target, and goes with its pipeline.
  """
  use AlterneraProxy.DataCase, async: true
  use Oban.Testing, repo: AlterneraProxy.ObanRepo

  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.PipelineTestRun
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Testing.PipelineTestSchedule
  alias AlterneraProxy.Workers.PipelineTestScheduler

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p#{System.unique_integer([:positive])}",
        host_pattern: "a.example",
        implementation: [%{"id" => "up", "plugin" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    exchange =
      create_http_exchange(tenant, %{
        url: "http://a.example/x",
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_storage_type: :inline_text,
        response_text_body: "ok",
        response_body_size: 2
      })

    {:ok, _test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)
    %{tenant: tenant, admin: admin, pipeline: pipeline}
  end

  defp schedule(attrs, %{tenant: tenant, admin: admin}),
    do: PipelineTestSchedule.create(attrs, actor: admin, tenant: tenant.id)

  defp runs(tenant), do: Ash.read!(PipelineTestRun, tenant: tenant.id, authorize?: false)

  test "a due schedule's job runs its pipeline's tests and marks the run", ctx do
    Licensing.put_test_override(:features, %{scheduled_pipeline_tests: true})
    {:ok, schedule} = schedule(%{pipeline_id: ctx.pipeline.id, cron_schedule: "* * * * *"}, ctx)

    assert :ok =
             perform_job(PipelineTestScheduler, %{
               "action" => "execute",
               "schedule_id" => schedule.id,
               "tenant_id" => ctx.tenant.id
             })

    assert [%{trigger: :schedule, schedule_id: id, counts: %{"passed" => 1}}] = runs(ctx.tenant)
    assert id == schedule.id

    refute is_nil(
             Ash.get!(PipelineTestSchedule, schedule.id, tenant: ctx.tenant.id, authorize?: false).last_run_at
           )
  end

  @tag :use_oban_repo
  test "a tick enqueues only the schedules due now", ctx do
    Licensing.put_test_override(:features, %{scheduled_pipeline_tests: true})
    {:ok, due} = schedule(%{pipeline_id: ctx.pipeline.id, cron_schedule: "* * * * *"}, ctx)

    {:ok, _never} =
      schedule(%{labels: [["host", "a.example"]], cron_schedule: "0 0 1 1 *"}, ctx)

    Oban.Testing.with_testing_mode(:manual, fn ->
      :ok = PipelineTestScheduler.schedule_due(~U[2026-10-26 12:34:00Z])

      assert_enqueued(
        worker: PipelineTestScheduler,
        args: %{"action" => "execute", "schedule_id" => due.id}
      )

      assert [_one] = all_enqueued(worker: PipelineTestScheduler)
    end)
  end

  test "without the licence nothing runs", ctx do
    Licensing.put_test_override(:features, %{scheduled_pipeline_tests: false})
    {:ok, schedule} = schedule(%{pipeline_id: ctx.pipeline.id, cron_schedule: "* * * * *"}, ctx)

    assert :ok =
             perform_job(PipelineTestScheduler, %{
               "action" => "execute",
               "schedule_id" => schedule.id,
               "tenant_id" => ctx.tenant.id
             })

    assert runs(ctx.tenant) == []
  end

  test "a label group's schedule runs that group", ctx do
    Licensing.put_test_override(:features, %{scheduled_pipeline_tests: true})

    {:ok, schedule} =
      schedule(%{labels: [["host", "a.example"]], cron_schedule: "*/5 * * * *"}, ctx)

    perform_job(PipelineTestScheduler, %{
      "action" => "execute",
      "schedule_id" => schedule.id,
      "tenant_id" => ctx.tenant.id
    })

    assert [%{scope: %{"kind" => "label_group"}, counts: %{"passed" => 1}}] = runs(ctx.tenant)
  end

  test "a schedule needs a cron and exactly one target", ctx do
    assert {:error, _} = schedule(%{pipeline_id: ctx.pipeline.id, cron_schedule: "often"}, ctx)

    assert {:error, _} =
             schedule(
               %{pipeline_id: ctx.pipeline.id, labels: [["a", "b"]], cron_schedule: "* * * * *"},
               ctx
             )

    assert {:error, _} = schedule(%{cron_schedule: "* * * * *"}, ctx)

    # Each label pair is exactly [key, value], as every run reads it.
    assert {:error, _} = schedule(%{labels: [["host"]], cron_schedule: "* * * * *"}, ctx)

    assert {:error, _} =
             schedule(%{labels: [["host", "a", "b"]], cron_schedule: "* * * * *"}, ctx)
  end

  test "a schedule takes no other tenant's pipeline", ctx do
    other = TestHelpers.create_tenant()
    TestHelpers.create_membership(ctx.admin, other, "tenant_admin")

    assert {:error, error} =
             schedule(%{pipeline_id: ctx.pipeline.id, cron_schedule: "* * * * *"}, %{
               ctx
               | tenant: other
             })

    assert Exception.message(error) =~ "is not a pipeline of this tenant"
  end

  test "a pipeline's schedule goes with it", ctx do
    {:ok, _} = schedule(%{pipeline_id: ctx.pipeline.id, cron_schedule: "* * * * *"}, ctx)
    Ash.destroy!(ctx.pipeline, authorize?: false, tenant: ctx.tenant.id)

    assert Ash.read!(PipelineTestSchedule, tenant: ctx.tenant.id, authorize?: false) == []
  end
end
