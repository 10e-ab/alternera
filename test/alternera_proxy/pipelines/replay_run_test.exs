defmodule AlterneraProxy.Pipelines.ReplayRunTest do
  @moduledoc """
  What a replay from a pipeline's page finds: its exchange by trace, whether
  the pipeline ran on it, and the mark that says it is a replay.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]

  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Pipelines.ReplayRun
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemActor

  setup do
    tenant = create_tenant(%{})

    %{
      tenant: tenant,
      actor: SystemActor.new(),
      trace_id: Uniq.UUID.uuid7(),
      pipeline: insert_pipeline(%{tenant_id: tenant.id, name: "Replayed"})
    }
  end

  defp execution(tenant, pipeline, exchange) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      method: "GET",
      original_url: exchange.url,
      transformed_url: exchange.url,
      conditions_matched: true,
      summary: %{"steps" => []},
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp find(ctx, pipeline_id, opts \\ [wait_ms: 0]),
    do: ReplayRun.find(ctx.trace_id, pipeline_id, ctx.actor, ctx.tenant.id, opts)

  test "names the pipeline's execution on the trace's exchange", ctx do
    exchange = create_http_exchange(ctx.tenant, %{trace_id: ctx.trace_id})
    execution = execution(ctx.tenant, ctx.pipeline, exchange)

    assert {:ran, %{exchange_id: id, execution: found, others: []}} = find(ctx, ctx.pipeline.id)
    assert id == exchange.id
    assert found.id == execution.id
  end

  test "a pipeline with no execution there did not run, and the others are named", ctx do
    exchange = create_http_exchange(ctx.tenant, %{trace_id: ctx.trace_id})
    other = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Other"})
    execution(ctx.tenant, other, exchange)

    assert {:not_run, %{exchange_id: id, others: [found]}} = find(ctx, ctx.pipeline.id)
    assert id == exchange.id
    assert to_string(found.pipeline_id) == to_string(other.id)
  end

  test "takes the replay, not a token fetch before it or a call under it", ctx do
    create_http_exchange(ctx.tenant, %{trace_id: ctx.trace_id, url: "https://idp.test/token"})
    replay = create_http_exchange(ctx.tenant, %{trace_id: ctx.trace_id})

    create_http_exchange(ctx.tenant, %{
      trace_id: ctx.trace_id,
      parent_exchange_id: replay.id,
      url: "https://call.test/"
    })

    assert {:not_run, %{exchange_id: id}} = find(ctx, ctx.pipeline.id)
    assert id == replay.id
  end

  test "takes the replay, not a token fetch its pipeline made after it", ctx do
    exchange = create_http_exchange(ctx.tenant, %{trace_id: ctx.trace_id})
    execution(ctx.tenant, ctx.pipeline, exchange)
    create_http_exchange(ctx.tenant, %{trace_id: ctx.trace_id})

    assert {:ran, %{exchange_id: id}} = find(ctx, ctx.pipeline.id)
    assert id == exchange.id
  end

  test "a pipeline that did not run names the exchange others ran on, not a token fetch", ctx do
    exchange = create_http_exchange(ctx.tenant, %{trace_id: ctx.trace_id})
    other = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Other"})
    execution(ctx.tenant, other, exchange)
    create_http_exchange(ctx.tenant, %{trace_id: ctx.trace_id})

    assert {:not_run, %{exchange_id: id, others: [_other]}} = find(ctx, ctx.pipeline.id)
    assert id == exchange.id
  end

  test "finds nothing for a trace with no exchange", ctx do
    assert :not_found = find(ctx, ctx.pipeline.id)
  end

  test "waits for an execution that comes after its exchange", ctx do
    exchange = create_http_exchange(ctx.tenant, %{trace_id: ctx.trace_id})

    task =
      Task.async(fn -> find(ctx, ctx.pipeline.id, wait_ms: 2_000, interval_ms: 10) end)

    Process.sleep(50)
    execution(ctx.tenant, ctx.pipeline, exchange)

    assert {:ran, _run} = Task.await(task)
  end

  test "marks the exchange as a replay and keeps its other facts", ctx do
    exchange =
      create_http_exchange(ctx.tenant, %{metadata: %{"test_kind" => "mock"}})

    source = Uniq.UUID.uuid7()

    assert :ok = ReplayRun.mark(exchange.id, source, ctx.tenant.id)

    assert %{"test_kind" => "mock", "replay_of" => ^source} =
             Ash.get!(HttpExchange, exchange.id, actor: ctx.actor, tenant: ctx.tenant.id).metadata
  end
end
