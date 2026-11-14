defmodule AlterneraProxy.Pipelines.AsyncRunStepsTest do
  @moduledoc """
  An inline Async step's own steps, read from the run's exchange onto the
  step's entry as its `calls` (`AsyncRunSteps.attach/3`), and what is left
  as recorded.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1, create_user: 1]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1, insert_pipeline_execution: 1]

  alias AlterneraProxy.Pipelines.AsyncRunSteps

  setup do
    tenant = create_tenant(%{})

    user =
      create_user(%{
        email: "asyncrunsteps#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, tenant: tenant, user: user, pipeline: insert_pipeline(%{tenant_id: tenant.id})}
  end

  defp started(run_id, summary \\ %{}) do
    %{
      "id" => "audit",
      "plugin" => "async",
      "path" => "before/0",
      "outcome" => "started",
      "summary" => Map.merge(%{"inline" => true, "exchange_id" => run_id}, summary)
    }
  end

  defp held(path),
    do: %{"id" => path, "plugin" => "return", "path" => path, "outcome" => "applied"}

  # The run's execution: one row of the holding pipeline marked as the
  # scope's run, holding what the Async held, and a called row beside it
  # (a pipeline the scope's steps called) that must not be taken for it.
  defp record_run(ctx, run_id, calls, pipeline_id \\ nil) do
    pipeline_id = pipeline_id || ctx.pipeline.id

    insert_pipeline_execution(%{
      tenant_id: ctx.tenant.id,
      pipeline_id: pipeline_id,
      exchange_id: run_id,
      summary: %{"called_by" => %{"pipeline_id" => pipeline_id}, "steps" => [held("other/0")]}
    })

    insert_pipeline_execution(%{
      tenant_id: ctx.tenant.id,
      pipeline_id: pipeline_id,
      exchange_id: run_id,
      summary: %{
        "async_by" => %{"pipeline_id" => pipeline_id, "step_id" => "audit"},
        "steps" => calls
      }
    })
  end

  defp execution(ctx, steps),
    do: %{pipeline_id: ctx.pipeline.id, summary: %{"steps" => steps}}

  defp steps_of([%{summary: %{"steps" => steps}}]), do: steps

  test "puts the run's steps on the Async step as its calls", ctx do
    run_id = Uniq.UUID.uuid7()
    record_run(ctx, run_id, [held("before/0/async/0"), held("before/0/async/1")])

    assert [%{"calls" => calls}] =
             [execution(ctx, [started(run_id)])]
             |> AsyncRunSteps.attach(ctx.user, ctx.tenant.id)
             |> steps_of()

    assert Enum.map(calls, & &1["path"]) == ["before/0/async/0", "before/0/async/1"]
  end

  test "an Async inside another step's calls is found too", ctx do
    run_id = Uniq.UUID.uuid7()
    record_run(ctx, run_id, [held("before/0/async/0")])

    loop = %{
      "id" => "loop",
      "plugin" => "for_each",
      "path" => "before/1",
      "calls" => [started(run_id)]
    }

    assert [%{"calls" => [%{"calls" => [%{"path" => "before/0/async/0"}]}]}] =
             [execution(ctx, [loop])]
             |> AsyncRunSteps.attach(ctx.user, ctx.tenant.id)
             |> steps_of()
  end

  test "an Async in a pipeline a Call ran is read from that pipeline's run, several in one go",
       ctx do
    called = insert_pipeline(%{tenant_id: ctx.tenant.id})
    nested_run = Uniq.UUID.uuid7()
    own_run = Uniq.UUID.uuid7()
    record_run(ctx, nested_run, [held("before/0/async/0")], called.id)
    record_run(ctx, own_run, [held("before/1/async/0")])

    call = %{
      "id" => "call",
      "plugin" => "call",
      "path" => "before/0",
      "summary" => %{"pipeline_id" => called.id},
      "calls" => [started(nested_run)]
    }

    own = started(own_run) |> Map.put("path", "before/1")

    assert [
             %{"calls" => [%{"calls" => [%{"path" => "before/0/async/0"}]}]},
             %{"calls" => [%{"path" => "before/1/async/0"}]}
           ] =
             [execution(ctx, [call, own])]
             |> AsyncRunSteps.attach(ctx.user, ctx.tenant.id)
             |> steps_of()
  end

  test "leaves alone a run not recorded, a dry run, another pipeline's and one not found",
       ctx do
    run_id = Uniq.UUID.uuid7()
    record_run(ctx, run_id, [held("before/0/async/0")])

    for step <- [
          started(run_id, %{"recorded" => false}),
          started(run_id, %{"dry_run" => true}),
          started(run_id, %{"inline" => nil, "pipeline_id" => "other"}),
          started(Uniq.UUID.uuid7())
        ] do
      assert [^step] =
               [execution(ctx, [step])]
               |> AsyncRunSteps.attach(ctx.user, ctx.tenant.id)
               |> steps_of()
    end
  end
end
