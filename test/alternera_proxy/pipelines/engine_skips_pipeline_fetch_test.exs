defmodule AlterneraProxy.Pipelines.EngineSkipsPipelineFetchTest do
  @moduledoc """
  Compiled evaluation matches against pipelines baked into the module, so the
  engine must not fetch the tenant's pipeline list for compiled requests — that
  fetch is an ETS read plus, on a miss, a DB read and a compile_pipeline/1 pass
  over every pipeline, all on the request path.

  The pipeline list lives in `:pipelines_cache` under {tenant_id, :pipelines};
  these tests assert on whether the engine populates it.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.CompilationStatus
  alias AlterneraProxy.Pipelines.Storage

  setup do
    tenant = create_tenant(%{name: "Engine Fetch #{System.unique_integer([:positive])}"})

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "ping pipeline",
        host_pattern: "erp.local",
        enabled: true,
        priority: 100,
        conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/ping"}]
      })

    # Start from a clean cache so the assertions below are about this request
    :ets.delete(:pipelines_cache, {tenant.id, :pipelines})
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    on_exit(fn ->
      :ets.delete(:pipelines_cache, {tenant.id, :pipelines})
      Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
    end)

    {:ok, tenant: tenant, pipeline: pipeline}
  end

  defp request(tenant_id) do
    %{
      method: "GET",
      path: "/ping",
      host: "erp.local",
      headers: %{"host" => "erp.local"},
      query_string: "",
      scheme: "https",
      port: 443,
      body: nil,
      request_id: Ecto.UUID.generate(),
      tenant_id: tenant_id
    }
  end

  defp pipelines_cached?(tenant_id) do
    :ets.lookup(:pipelines_cache, {tenant_id, :pipelines}) != []
  end

  defp activate_compiled_version(tenant_id, pipeline_id) do
    pipelines = [
      %{
        "id" => pipeline_id,
        "name" => "ping pipeline",
        "enabled" => true,
        "priority" => 100,
        "continue" => false,
        "host_pattern" => "erp.local",
        "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "/ping"}],
        "request_transformations" => [],
        "response_transformations" => []
      }
    ]

    {:ok, _} = Pipelines.Compiler.compile_pipelines(tenant_id, pipelines, version: 1)
    {:ok, status} = Storage.record_successful_compilation(tenant_id, 1, 1_000)

    {:ok, _} =
      CompilationStatus.update_compilation_status(
        status,
        %{active_version: 1},
        actor: AlterneraProxy.SystemActor.new(),
        tenant: tenant_id
      )

    assert {:compiled, _module, 1} = Pipelines.Evaluator.get_evaluation_mode(tenant_id)
    :ok
  end

  test "compiled evaluation does not fetch the tenant pipeline list", %{
    tenant: tenant,
    pipeline: pipeline
  } do
    activate_compiled_version(tenant.id, pipeline.id)
    :ets.delete(:pipelines_cache, {tenant.id, :pipelines})

    {:ok, transformed, applied} = Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id)

    assert transformed.pipeline_evaluation_mode == :compiled
    assert length(applied) == 1

    refute pipelines_cached?(tenant.id),
           "compiled evaluation populated the pipeline-list cache — it fetched pipelines " <>
             "it cannot use, on the request path"
  end

  test "interpreted evaluation still fetches the tenant pipeline list", %{tenant: tenant} do
    # No active compiled version => interpreted
    assert Pipelines.Evaluator.get_evaluation_mode(tenant.id) == :interpreted

    {:ok, transformed, applied} = Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id)

    assert transformed.pipeline_evaluation_mode == :interpreted
    assert length(applied) == 1

    assert pipelines_cached?(tenant.id),
           "interpreted evaluation needs the pipeline list — it must still be fetched"
  end

  describe "reported timings" do
    # The monitor's Pipelines badge shows the exchange's pipeline_evaluation_time_us,
    # so it must be the TOTAL engine cost — not the narrower window
    # Pipelines.Evaluator measures, which used to make the badge disagree with the
    # executions view for no visible reason.

    test "the exchange carries the whole engine window", %{tenant: tenant} do
      {:ok, transformed, [applied]} =
        Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id)

      total = transformed.pipeline_evaluation_time_us
      assert is_integer(total) and total > 0

      # Same quantity on the execution row, so the two views agree
      assert applied.execution_data.execution_time_us == total
    end

    test "the evaluation-only slice is recorded and is part of the total", %{tenant: tenant} do
      {:ok, transformed, [applied]} =
        Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id)

      applied_map = applied.execution_data.summary
      evaluation = applied_map.evaluation_time_us

      assert is_integer(evaluation)
      assert evaluation <= transformed.pipeline_evaluation_time_us
      assert applied_map.engine_time_us == transformed.pipeline_evaluation_time_us
    end

    test "the evaluation mode is recorded on the execution", %{tenant: tenant, pipeline: pipeline} do
      {:ok, _t, [interpreted]} = Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id)
      assert interpreted.execution_data.summary.evaluation_mode == :interpreted

      activate_compiled_version(tenant.id, pipeline.id)

      {:ok, _t2, [compiled]} = Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id)
      applied = compiled.execution_data.summary

      assert applied.evaluation_mode == :compiled
      assert applied.compiled_pipelines_version == 1
    end

    test "a trigger's run records no match time: no request was matched",
         %{tenant: tenant, pipeline: pipeline} do
      {:ok, prepared} = Pipelines.CallTargets.fetch(tenant.id, pipeline.id)
      harness = Pipelines.CallHarness.trigger_caller(prepared, %{}, tenant_id: tenant.id)

      {:ok, _t, [applied]} =
        Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id,
          candidate_pipelines: [harness]
        )

      assert applied.execution_data.pipeline_id == pipeline.id
      assert applied.execution_data.summary.match_ns == nil
    end

    test "both modes record how long the cascade took to find the pipeline",
         %{tenant: tenant, pipeline: pipeline} do
      {:ok, _t, [interpreted]} = Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id)
      assert interpreted.execution_data.summary.evaluation_mode == :interpreted
      assert is_integer(interpreted.execution_data.summary.match_ns)

      activate_compiled_version(tenant.id, pipeline.id)

      {:ok, _t2, [compiled]} = Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id)
      summary = compiled.execution_data.summary

      assert summary.evaluation_mode == :compiled
      assert is_integer(summary.match_ns) and summary.match_ns >= 0
    end

    test "a cascade reports the full engine time on every row, not a fraction", %{tenant: tenant} do
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "second ping pipeline",
        host_pattern: "erp.local",
        enabled: true,
        priority: 50,
        continue: true,
        conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/ping"}]
      })

      :ets.delete(:pipelines_cache, {tenant.id, :pipelines})

      {:ok, transformed, applied} =
        Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id)

      assert length(applied) == 2

      # Previously each row got total/pipeline_count, a number matching nothing
      for pipeline <- applied do
        assert pipeline.execution_data.execution_time_us ==
                 transformed.pipeline_evaluation_time_us
      end
    end
  end

  test "compiled and interpreted match the same pipeline", %{tenant: tenant, pipeline: pipeline} do
    {:ok, _t1, interpreted_applied} =
      Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id)

    activate_compiled_version(tenant.id, pipeline.id)

    {:ok, _t2, compiled_applied} = Pipelines.Engine.apply_pipelines(request(tenant.id), tenant.id)

    assert Enum.map(interpreted_applied, & &1.id) == Enum.map(compiled_applied, & &1.id)
  end

  describe "pipeline calls" do
    # A compiled request never fills the list, so a call's callee lookup
    # (`Pipelines.CallTargets`) fills it on a miss: a compiled caller runs
    # an interpreted callee.
    test "a callee lookup fills the cache on a miss", %{tenant: tenant, pipeline: pipeline} do
      refute pipelines_cached?(tenant.id)

      assert {:ok, callee} = Pipelines.CallTargets.fetch(tenant.id, "ping pipeline")
      assert callee.id == pipeline.id
      assert Pipelines.Runner.prepared?(callee)
      assert pipelines_cached?(tenant.id)

      assert {:ok, _} = Pipelines.CallTargets.fetch(tenant.id, to_string(pipeline.id))
      assert :error = Pipelines.CallTargets.fetch(tenant.id, "no such pipeline")
    end
  end
end
