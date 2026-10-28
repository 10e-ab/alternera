defmodule AlterneraProxy.Pipelines.EngineDecisionTest do
  @moduledoc """
  `Pipelines.Engine.apply_with_decision/2` tells the forwarders whether pipelines
  left a request byte-for-byte forwardable (`:unchanged`) or rewrote it
  (`:transformed`). A matching pipeline that changes nothing must still read as
  `:unchanged` — the engine's bookkeeping fields on the result are not a
  change — yet report the pipeline, which the recorder turns into
  `applied_pipeline_ids`.

  Interpreted evaluation throughout (no compiled version is activated).
  `async: false`: the pipeline list and evaluation mode are cached in the
  process-wide `:pipelines_cache` table.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  alias AlterneraProxy.Pipelines

  setup do
    tenant = create_tenant(%{name: "Decision #{System.unique_integer([:positive])}"})

    reset = fn ->
      :ets.delete(:pipelines_cache, {tenant.id, :pipelines})
      Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
    end

    reset.()
    on_exit(reset)

    {:ok, tenant: tenant}
  end

  defp pipeline(tenant, path, transformations) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "pipeline #{path}",
      host_pattern: "api.decision.test",
      enabled: true,
      priority: 100,
      conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => path}],
      request_transformations: transformations
    })
  end

  defp request(tenant, path) do
    %{
      method: "POST",
      path: path,
      host: "api.decision.test",
      headers: %{"host" => "api.decision.test"},
      query_string: "",
      scheme: "https",
      port: 443,
      body: "original",
      request_id: Ecto.UUID.generate(),
      tenant_id: tenant.id
    }
  end

  test "no matching pipeline is :unchanged with no applied pipelines", %{tenant: tenant} do
    pipeline(tenant, "/elsewhere", [])

    assert {:unchanged, tracked, []} =
             Pipelines.Engine.apply_with_decision(request(tenant, "/orders"), tenant.id)

    assert tracked.body == "original"
    assert tracked.pipeline_evaluation_mode == :interpreted
  end

  test "a matching pipeline that transforms nothing is :unchanged but reported", %{tenant: tenant} do
    %{id: pipeline_id} = pipeline(tenant, "/orders", [])

    assert {:unchanged, tracked, [applied]} =
             Pipelines.Engine.apply_with_decision(request(tenant, "/orders"), tenant.id)

    assert applied.id == pipeline_id
    assert tracked.body == "original"
  end

  test "a pipeline that rewrites the host is :transformed", %{tenant: tenant} do
    %{id: pipeline_id} =
      pipeline(tenant, "/orders", [
        %{"type" => "rewrite_host", "target_host" => "backend.decision.test"}
      ])

    assert {:transformed, transformed, [applied]} =
             Pipelines.Engine.apply_with_decision(request(tenant, "/orders"), tenant.id)

    assert applied.id == pipeline_id
    assert transformed.host == "backend.decision.test"
  end
end
