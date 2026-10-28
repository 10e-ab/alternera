defmodule AlterneraProxy.Pipelines.PipelineStepOutputsTest do
  @moduledoc """
  `Pipeline.step_outputs` and its actions: save and drop an entry, the prune
  on a write that removes a step, no version for either, the write policy.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.Changes.UpdateStepOutput
  alias AlterneraProxy.Pipelines.Pipeline

  require Ash.Query

  defp rewrite(id, value) do
    %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-A" => value}}]}
    }
  end

  defp member(tenant, role) do
    user = create_user()
    create_membership(user, tenant, role)
    user
  end

  defp setup_pipeline(tenant, sections \\ nil) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      host_pattern: "outputs.example.com",
      on_receive: sections || [rewrite("rewrite-1", "1"), rewrite("rewrite-2", "2")]
    })
  end

  defp save(pipeline, actor, step_id, entry) do
    pipeline
    |> Ash.Changeset.for_update(:save_step_output, %{step_id: step_id, entry: entry},
      tenant: pipeline.tenant_id,
      actor: actor
    )
    |> Ash.update(tenant: pipeline.tenant_id, actor: actor)
  end

  defp drop(pipeline, actor, step_id) do
    pipeline
    |> Ash.Changeset.for_update(:drop_step_output, %{step_id: step_id},
      tenant: pipeline.tenant_id,
      actor: actor
    )
    |> Ash.update(tenant: pipeline.tenant_id, actor: actor)
  end

  # Old-shape sections in `params` become the flow (`PipelineFactory.to_flow/1`).
  defp update_sections(pipeline, params) do
    pipeline
    |> Ash.Changeset.for_update(:update, AlterneraProxy.PipelineFactory.to_flow(params),
      tenant: pipeline.tenant_id,
      authorize?: false
    )
    |> Ash.update!(tenant: pipeline.tenant_id)
  end

  defp stored_outputs(pipeline) do
    id = pipeline.id

    Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :step_outputs])
    |> Ash.read_one!(tenant: pipeline.tenant_id, authorize?: false)
    |> Map.fetch!(:step_outputs)
  end

  defp version_count(pipeline) do
    %{rows: [[count]]} =
      AlterneraProxy.Repo.query!(
        "SELECT count(*) FROM pipelines_versions WHERE version_source_id = $1",
        [Ecto.UUID.dump!(pipeline.id)]
      )

    count
  end

  setup do
    tenant = create_tenant()
    %{tenant: tenant, admin: member(tenant, "tenant_admin"), pipeline: setup_pipeline(tenant)}
  end

  test "the attribute is not selected by default", %{pipeline: pipeline} do
    id = pipeline.id

    [read] =
      Pipeline
      |> Ash.Query.filter(id == ^id)
      |> Ash.read!(tenant: pipeline.tenant_id, authorize?: false)

    assert %Ash.NotLoaded{} = read.step_outputs
    assert stored_outputs(pipeline) == %{}
  end

  test "a pipeline deleted before the save is refused, not written as empty", %{
    pipeline: pipeline,
    admin: admin
  } do
    changeset =
      Ash.Changeset.for_update(pipeline, :save_step_output, %{step_id: "rewrite-1", entry: %{}},
        tenant: pipeline.tenant_id,
        actor: admin
      )

    Ash.destroy!(pipeline, tenant: pipeline.tenant_id, actor: admin)

    assert {:error, %Ash.Error.Query.NotFound{}} =
             UpdateStepOutput.current(changeset)
  end

  test "save merges entries under their step ids", %{pipeline: pipeline, admin: admin} do
    assert {:ok, _} = save(pipeline, admin, "rewrite-1", %{"plugin" => "request", "n" => 1})
    assert {:ok, _} = save(pipeline, admin, "rewrite-2", %{"plugin" => "request", "n" => 2})
    assert {:ok, _} = save(pipeline, admin, "rewrite-1", %{"plugin" => "request", "n" => 3})

    assert stored_outputs(pipeline) == %{
             "rewrite-1" => %{"plugin" => "request", "n" => 3},
             "rewrite-2" => %{"plugin" => "request", "n" => 2}
           }
  end

  test "drop removes one entry", %{pipeline: pipeline, admin: admin} do
    {:ok, _} = save(pipeline, admin, "rewrite-1", %{"n" => 1})
    {:ok, _} = save(pipeline, admin, "rewrite-2", %{"n" => 2})

    assert {:ok, _} = drop(pipeline, admin, "rewrite-1")
    assert stored_outputs(pipeline) == %{"rewrite-2" => %{"n" => 2}}

    assert {:ok, _} = drop(pipeline, admin, "no-such-step")
    assert stored_outputs(pipeline) == %{"rewrite-2" => %{"n" => 2}}
  end

  test "an update that removes a step drops its output", %{pipeline: pipeline, admin: admin} do
    {:ok, _} = save(pipeline, admin, "rewrite-1", %{"n" => 1})
    {:ok, _} = save(pipeline, admin, "rewrite-2", %{"n" => 2})

    update_sections(pipeline, %{on_receive: [rewrite("rewrite-2", "2")]})

    assert stored_outputs(pipeline) == %{"rewrite-2" => %{"n" => 2}}
  end

  test "an update that keeps the steps or leaves the sections alone keeps the outputs",
       %{pipeline: pipeline, admin: admin} do
    {:ok, _} = save(pipeline, admin, "rewrite-1", %{"n" => 1})

    update_sections(pipeline, %{name: "Renamed #{System.unique_integer([:positive])}"})
    assert stored_outputs(pipeline) == %{"rewrite-1" => %{"n" => 1}}

    update_sections(pipeline, %{on_receive: [rewrite("rewrite-1", "changed")]})
    assert stored_outputs(pipeline) == %{"rewrite-1" => %{"n" => 1}}
  end

  test "an output of a step nested in a choice survives while the step exists",
       %{tenant: tenant, admin: admin} do
    nested = %{
      "id" => "choice-1",
      "type" => "choice",
      "branches" => [
        %{
          "when" => [
            %{"type" => "header", "name" => "X", "operator" => "equals", "value" => "1"}
          ],
          "steps" => [rewrite("inner-1", "1")]
        }
      ],
      "otherwise" => [rewrite("inner-2", "2")]
    }

    pipeline = setup_pipeline(tenant, [nested])
    {:ok, _} = save(pipeline, admin, "inner-1", %{"n" => 1})
    {:ok, _} = save(pipeline, admin, "inner-2", %{"n" => 2})

    update_sections(pipeline, %{on_receive: [%{nested | "otherwise" => []}]})

    assert stored_outputs(pipeline) == %{"inner-1" => %{"n" => 1}}
  end

  test "neither action writes a version", %{pipeline: pipeline, admin: admin} do
    before = version_count(pipeline)

    {:ok, _} = save(pipeline, admin, "rewrite-1", %{"n" => 1})
    {:ok, _} = drop(pipeline, admin, "rewrite-1")

    assert version_count(pipeline) == before

    update_sections(pipeline, %{name: "Renamed #{System.unique_integer([:positive])}"})
    assert version_count(pipeline) == before + 1
  end

  test "a log_viewer is refused, a tenant_admin is not", %{tenant: tenant, pipeline: pipeline} do
    viewer = member(tenant, "log_viewer")

    assert {:error, %Ash.Error.Forbidden{}} = save(pipeline, viewer, "rewrite-1", %{"n" => 1})
    assert {:error, %Ash.Error.Forbidden{}} = drop(pipeline, viewer, "rewrite-1")
    assert stored_outputs(pipeline) == %{}
  end
end
