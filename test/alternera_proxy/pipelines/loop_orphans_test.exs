defmodule AlterneraProxy.Pipelines.LoopOrphansTest do
  @moduledoc "What Make it a pipeline made goes with a discarded draft, and only that."
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.LoopOrphans
  alias AlterneraProxy.Pipelines.Pipeline

  @continue %{"id" => "next", "type" => "continue"}
  @return %{"id" => "ret", "plugin" => "return", "settings" => %{"value" => "x"}}

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp made(t, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: t,
          name: "example · made #{System.unique_integer([:positive])}",
          host_pattern: "made.example.com",
          private: true,
          labels: LoopOrphans.label(),
          before: [],
          implementation: [@return],
          after: [],
          on_error: []
        },
        attrs
      ),
      tenant: t,
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  defp loop(id, targets \\ []),
    do: %{
      "id" => "loop-#{id}",
      "type" => "for_each",
      "settings" => %{
        "pipeline_id" => id,
        "each" => %{"in" => "input", "name" => "list"},
        "targets" => targets
      }
    }

  defp async(id),
    do: %{"id" => "async-#{id}", "type" => "async", "settings" => %{"pipeline_id" => id}}

  defp exists?(pipeline, t),
    do: match?({:ok, %{}}, Ash.get(Pipeline, pipeline.id, tenant: t, authorize?: false))

  test "deletes what nothing calls", %{tenant_id: t} do
    pipeline = made(t)

    LoopOrphans.clear(%{"before" => [loop(pipeline.id)]}, t)

    refute exists?(pipeline, t)
  end

  # A step of this draft pointed at what an earlier draft's Make it a
  # pipeline made is not this draft's to delete.
  test "keeps one made before the draft started", %{tenant_id: t} do
    pipeline = made(t)
    started = DateTime.add(pipeline.inserted_at, 1, :second)

    LoopOrphans.clear(%{"before" => [loop(pipeline.id)]}, t, made_after: started)
    assert exists?(pipeline, t)

    LoopOrphans.clear(%{"before" => [loop(pipeline.id)]}, t, made_after: pipeline.inserted_at)
    refute exists?(pipeline, t)
  end

  test "keeps one a stored pipeline calls", %{tenant_id: t} do
    pipeline = made(t)

    insert_pipeline(%{
      tenant_id: t,
      name: "example · caller",
      host_pattern: "api.example.com",
      before: [loop(pipeline.id)],
      implementation: [@continue]
    })

    LoopOrphans.clear(%{"before" => [loop(pipeline.id)]}, t)

    assert exists?(pipeline, t)
  end

  test "keeps a private pipeline the action did not make", %{tenant_id: t} do
    pipeline = made(t, %{labels: %{}})

    LoopOrphans.clear(%{"before" => [loop(pipeline.id)]}, t)

    assert exists?(pipeline, t)
  end

  test "keeps one changed since", %{tenant_id: t} do
    pipeline = made(t)

    pipeline
    |> Ash.Changeset.for_update(:update, %{description: "kept"}, tenant: t, authorize?: false)
    |> Ash.update!(authorize?: false)

    LoopOrphans.clear(%{"before" => [loop(pipeline.id)]}, t)

    assert exists?(pipeline, t)
  end

  test "reads a loop anywhere and takes a document without one", %{tenant_id: t} do
    pipeline = made(t)

    wrapped = %{
      "type" => "around",
      "plugin" => "response_cache",
      "settings" => %{},
      "id" => "c",
      "steps" => [loop(pipeline.id)]
    }

    assert :ok = LoopOrphans.clear(%{"before" => []}, t)
    assert exists?(pipeline, t)

    LoopOrphans.clear(%{"after" => [wrapped]}, t)
    refute exists?(pipeline, t)
  end

  test "deletes what an Async's Make it a pipeline made, which nothing starts", %{tenant_id: t} do
    pipeline = made(t, %{labels: LoopOrphans.label("async")})

    LoopOrphans.clear(%{"implementation" => [async(pipeline.id)]}, t)

    refute exists?(pipeline, t)
  end

  test "keeps one a stored pipeline's Async starts", %{tenant_id: t} do
    pipeline = made(t, %{labels: LoopOrphans.label("async")})

    insert_pipeline(%{
      tenant_id: t,
      name: "example · starter",
      host_pattern: "api.example.com",
      before: [async(pipeline.id)],
      implementation: [@continue]
    })

    LoopOrphans.clear(%{"implementation" => [async(pipeline.id)]}, t)

    assert exists?(pipeline, t)
  end
end
