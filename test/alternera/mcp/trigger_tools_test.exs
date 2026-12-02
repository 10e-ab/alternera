defmodule Alternera.Mcp.TriggerToolsTest do
  @moduledoc """
  Pipeline triggers over MCP (`Mcp.TriggerTools`): save creates and
  changes one, list and get read it with its state, a refused save says
  why, delete removes it, and Run now refuses where triggers do not run.
  """
  use Alternera.DataCase, async: true

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Mcp.TriggerTools
  alias Alternera.Pipelines.Triggers.State
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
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
    TriggerTools
    |> Ash.ActionInput.for_action(action, args, actor: actor || ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp create!(ctx, attrs \\ %{}) do
    {:ok, saved} =
      run(
        ctx,
        :save_pipeline_trigger,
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

  test "save creates a trigger, off by default, and changes only what it is given", ctx do
    saved = create!(ctx)
    assert %{name: "orders", enabled: false, mode: :continuous, max_parallel: 1} = saved

    assert {:ok, %{enabled: true, max_parallel: 4, mode: :continuous}} =
             run(ctx, :save_pipeline_trigger, %{
               trigger_id: saved.id,
               enabled: true,
               max_parallel: 4
             })
  end

  test "save sets which of a consumer's source calls are recorded", ctx do
    saved =
      create!(ctx, %{
        mode: :source,
        source: "memory_queue",
        source_settings: %{"queue" => "orders"},
        record_source_calls: :messages
      })

    assert saved.record_source_calls == :messages

    assert {:ok, %{record_source_calls: :all}} =
             run(ctx, :save_pipeline_trigger, %{trigger_id: saved.id, record_source_calls: :all})

    # A source trigger stays one: moved to a schedule mode, it is refused
    # and names the way out.
    assert {:error, error} =
             run(ctx, :save_pipeline_trigger, %{
               trigger_id: saved.id,
               mode: :continuous,
               source: nil,
               source_settings: %{}
             })

    assert inspect(error) =~ "create a schedule trigger instead"
  end

  test "save sets a source trigger's long poll wait, and null clears it", ctx do
    saved =
      create!(ctx, %{
        mode: :source,
        source: "memory_queue",
        source_settings: %{"queue" => "orders"},
        poll_wait_ms: 1_000
      })

    assert saved.poll_wait_ms == 1_000

    # Longer than the source waits is refused, naming its longest.
    assert {:error, error} =
             run(ctx, :save_pipeline_trigger, %{trigger_id: saved.id, poll_wait_ms: 5_000})

    assert Exception.message(error) =~ "the source waits at most 1000 ms"

    assert {:ok, %{poll_wait_ms: nil}} =
             run(ctx, :save_pipeline_trigger, %{trigger_id: saved.id, poll_wait_ms: nil})

    # A schedule polls no source.
    assert {:error, error} =
             run(ctx, :save_pipeline_trigger, %{
               name: "schedule-waits",
               pipeline_id: ctx.pipeline.id,
               proxy_user_id: ctx.user.id,
               mode: :interval,
               interval_ms: 60_000,
               poll_wait_ms: 5_000
             })

    assert inspect(error) =~ "poll_wait_ms"
  end

  test "save sets a consumer's messages per poll, and null clears it", ctx do
    saved =
      create!(ctx, %{
        mode: :source,
        source: "memory_queue",
        source_settings: %{"queue" => "orders"},
        batch_size: 10
      })

    assert saved.batch_size == 10

    assert {:ok, %{batch_size: nil}} =
             run(ctx, :save_pipeline_trigger, %{trigger_id: saved.id, batch_size: nil})

    assert {:error, error} =
             run(ctx, :save_pipeline_trigger, %{trigger_id: saved.id, batch_size: 11})

    assert Exception.message(error) =~ "at most 10 messages a poll"
  end

  test "a refused save says why", ctx do
    assert {:error, error} =
             run(ctx, :save_pipeline_trigger, %{
               name: "nightly",
               pipeline_id: ctx.pipeline.id,
               proxy_user_id: ctx.user.id,
               mode: :cron,
               cron: "every night"
             })

    assert Exception.message(error) =~ "does not parse"
  end

  test "list and get read the trigger with its counters and last runs", ctx do
    saved = create!(ctx)
    at = DateTime.utc_now()

    pending =
      Enum.reduce(1..3, State.empty(), fn n, acc ->
        acc
        |> State.add_started()
        |> State.add_run(%{outcome: :empty, at: at, duration_ms: n, error: nil, exchange_id: nil})
      end)

    :ok = State.flush({saved.id, nil}, ctx.tenant.id, pending, 0, 0)

    assert {:ok, %{count: 1, triggers: [listed], running: false}} =
             run(ctx, :list_pipeline_triggers, %{})

    assert %{empty: 3, started: 3, last_runs: [_one]} = listed

    assert {:ok, %{empty: 3, last_runs: [_, _, _]}} =
             run(ctx, :get_pipeline_trigger, %{trigger_id: saved.id})
  end

  test "save takes the environments it runs in; get and list read an environment's state",
       ctx do
    features = Map.new(Alternera.Licensing.configured_features())

    Alternera.Licensing.put_test_override(
      :features,
      Map.put(features, :environments, true)
    )

    qa =
      Alternera.Testing.Environment
      |> Ash.Changeset.for_create(:create, %{name: "QA"}, tenant: ctx.tenant.id)
      |> Ash.create!(authorize?: false)

    saved = create!(ctx, %{runs_in_live: false, environment_ids: [qa.id]})
    assert saved.environment_ids == [qa.id]
    refute saved.runs_in_live

    :ok = State.flush({saved.id, qa.id}, ctx.tenant.id, State.add_started(State.empty()), 0, 0)

    assert {:ok, %{started: 1}} =
             run(ctx, :get_pipeline_trigger, %{trigger_id: saved.id, environment_id: qa.id})

    assert {:ok, %{triggers: [listed]}} =
             run(ctx, :list_pipeline_triggers, %{environment_id: qa.id})

    assert listed.started == 1

    assert {:ok, %{triggers: [live]}} = run(ctx, :list_pipeline_triggers, %{})
    refute live[:started] == 1
  end

  test "delete removes it", ctx do
    saved = create!(ctx)
    assert {:ok, %{deleted: true}} = run(ctx, :delete_pipeline_trigger, %{trigger_id: saved.id})
    assert {:ok, %{count: 0}} = run(ctx, :list_pipeline_triggers, %{})
  end

  # A trigger that is off runs too (`Triggers.run_now/1`); here, where
  # triggers do not run, both are refused for that reason alone.
  test "run now refuses where triggers do not run, on or off", ctx do
    for trigger <- [create!(ctx), create!(ctx, %{name: "on", enabled: true})] do
      assert {:error, error} = run(ctx, :run_pipeline_trigger_now, %{trigger_id: trigger.id})
      assert Exception.message(error) =~ "triggers do not run on this installation"
    end
  end

  test "a log viewer reads but does not write", ctx do
    viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)
    create!(ctx)

    assert {:ok, %{count: 1}} = run(ctx, :list_pipeline_triggers, %{}, viewer)

    assert {:error, %Ash.Error.Forbidden{}} =
             run(ctx, :save_pipeline_trigger, %{name: "x"}, viewer)
  end
end
