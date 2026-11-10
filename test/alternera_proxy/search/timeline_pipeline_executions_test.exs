defmodule AlterneraProxy.Search.TimelinePipelineExecutionsTest do
  @moduledoc """
  The Pipeline Executions type's Reductions graph
  (`TimelinePipelineExecutions.load_duration_batch/3` on `reductions`):
  avg, p95 and max per bucket over the executions whose steps counted
  reductions, an execution without steps left out of the aggregates.
  """
  use AlterneraProxy.DataCase, async: true

  import Ecto.Query
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline_execution: 1]

  alias AlterneraProxy.Search.TimelinePipelineExecutions

  test "reductions are averaged per bucket over the executions that counted them" do
    tenant = create_tenant()

    for reductions <- [100, 300, nil] do
      insert_pipeline_execution(%{tenant_id: tenant.id, reductions: reductions})
    end

    now = DateTime.utc_now()

    request = %{
      tenant_id: tenant.id,
      from: DateTime.add(now, -1, :minute),
      to: DateTime.add(now, 1, :minute),
      resolution: :minutes,
      base_query:
        from(e in "pipeline_executions", where: e.tenant_id == ^Ecto.UUID.dump!(tenant.id))
    }

    assert %{count: 3, avg: 200.0, max: 300.0, p95: p95} =
             request
             |> load_all(nil, [])
             |> Enum.find(&(&1.count > 0))

    assert p95 > 200.0 and p95 <= 300.0
  end

  defp load_all(request, continuation, acc) do
    {:ok, buckets, next} =
      TimelinePipelineExecutions.load_duration_batch(request, continuation, :reductions)

    if next, do: load_all(request, next, acc ++ buckets), else: acc ++ buckets
  end
end
