defmodule AlterneraProxy.Mcp.ScheduleToolsTest do
  @moduledoc """
  Pipeline schedules over MCP (`Mcp.ScheduleTools`): save creates and
  changes one, list and get read it with its state, a refused save says
  why, delete removes it, and Run now refuses where schedules do not run.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Mcp.ScheduleTools
  alias AlterneraProxy.Pipelines.Schedules.State
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    user = TestHelpers.create_proxy_user(tenant, %{pipelines_may_act_as: true})

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "consumer",
        host_pattern: "queue.invalid",
        private: true,
        implementation: [
          %{"id" => "return", "plugin" => "return", "settings" => %{"value" => ""}}
        ]
      })

    %{
      tenant: tenant,
      user: user,
      pipeline: pipeline,
      actor: TestHelpers.member_with_key(tenant, :tenant_admin)
    }
  end

  defp run(ctx, action, args, actor \\ nil) do
    ScheduleTools
    |> Ash.ActionInput.for_action(action, args, actor: actor || ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp create!(ctx, attrs \\ %{}) do
    {:ok, saved} =
      run(
        ctx,
        :save_pipeline_schedule,
        Map.merge(
          %{
            name: "orders",
            pipeline_id: ctx.pipeline.id,
            proxy_user_id: ctx.user.id,
            mode: :continuous
          },
          attrs
        )
      )

    saved
  end

  test "save creates a schedule, off by default, and changes only what it is given", ctx do
    saved = create!(ctx)
    assert %{name: "orders", enabled: false, mode: :continuous, max_parallel: 1} = saved

    assert {:ok, %{enabled: true, max_parallel: 4, mode: :continuous}} =
             run(ctx, :save_pipeline_schedule, %{
               schedule_id: saved.id,
               enabled: true,
               max_parallel: 4
             })
  end

  test "save sets which of a consumer's source calls are recorded", ctx do
    saved =
      create!(ctx, %{
        mode: :consume,
        source: "memory_queue",
        source_settings: %{"queue" => "orders"},
        record_source_calls: :messages
      })

    assert saved.record_source_calls == :messages

    assert {:ok, %{record_source_calls: :all}} =
             run(ctx, :save_pipeline_schedule, %{schedule_id: saved.id, record_source_calls: :all})

    # Another mode with recording asked for is refused; without a word about
    # it, the schedule leaves consume with its recording off.
    assert {:error, _error} =
             run(ctx, :save_pipeline_schedule, %{
               schedule_id: saved.id,
               mode: :continuous,
               source: nil,
               source_settings: %{},
               record_source_calls: :all
             })

    assert {:ok, %{mode: :continuous, record_source_calls: :off}} =
             run(ctx, :save_pipeline_schedule, %{
               schedule_id: saved.id,
               mode: :continuous,
               source: nil,
               source_settings: %{}
             })
  end

  test "save sets a consumer's messages per poll, and null clears it", ctx do
    saved =
      create!(ctx, %{
        mode: :consume,
        source: "memory_queue",
        source_settings: %{"queue" => "orders"},
        batch_size: 10
      })

    assert saved.batch_size == 10

    assert {:ok, %{batch_size: nil}} =
             run(ctx, :save_pipeline_schedule, %{schedule_id: saved.id, batch_size: nil})

    assert {:error, error} =
             run(ctx, :save_pipeline_schedule, %{schedule_id: saved.id, batch_size: 11})

    assert Exception.message(error) =~ "at most 10 messages a poll"
  end

  test "a refused save says why", ctx do
    assert {:error, error} =
             run(ctx, :save_pipeline_schedule, %{
               name: "nightly",
               pipeline_id: ctx.pipeline.id,
               proxy_user_id: ctx.user.id,
               mode: :cron,
               cron: "every night"
             })

    assert Exception.message(error) =~ "does not parse"
  end

  test "list and get read the schedule with its counters and last runs", ctx do
    saved = create!(ctx)
    at = DateTime.utc_now()

    pending =
      Enum.reduce(1..3, State.empty(), fn n, acc ->
        acc
        |> State.add_started()
        |> State.add_run(%{outcome: :empty, at: at, duration_ms: n, error: nil, exchange_id: nil})
      end)

    :ok = State.flush(saved.id, ctx.tenant.id, pending, 0, 0)

    assert {:ok, %{count: 1, schedules: [listed], running: false}} =
             run(ctx, :list_pipeline_schedules, %{})

    assert %{empty: 3, started: 3, last_runs: [_one]} = listed

    assert {:ok, %{empty: 3, last_runs: [_, _, _]}} =
             run(ctx, :get_pipeline_schedule, %{schedule_id: saved.id})
  end

  test "delete removes it", ctx do
    saved = create!(ctx)
    assert {:ok, %{deleted: true}} = run(ctx, :delete_pipeline_schedule, %{schedule_id: saved.id})
    assert {:ok, %{count: 0}} = run(ctx, :list_pipeline_schedules, %{})
  end

  test "run now refuses a schedule that is off, and where schedules do not run", ctx do
    off = create!(ctx)

    assert {:error, error} = run(ctx, :run_pipeline_schedule_now, %{schedule_id: off.id})
    assert Exception.message(error) =~ "the schedule is off"

    on = create!(ctx, %{name: "on", enabled: true})
    assert {:error, error} = run(ctx, :run_pipeline_schedule_now, %{schedule_id: on.id})
    assert Exception.message(error) =~ "schedules do not run on this installation"
  end

  test "a log viewer reads but does not write", ctx do
    viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)
    create!(ctx)

    assert {:ok, %{count: 1}} = run(ctx, :list_pipeline_schedules, %{}, viewer)

    assert {:error, %Ash.Error.Forbidden{}} =
             run(ctx, :save_pipeline_schedule, %{name: "x"}, viewer)
  end
end
