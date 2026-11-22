defmodule AlterneraProxy.Pipelines.RevisionsTest do
  @moduledoc """
  A pipeline's revision (`Changes.BumpRevision`), the snapshot version each
  save writes with it, and reading a revision back (`Pipelines.Revisions`):
  what an old exchange's pipeline is shown as.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Pipelines.Engine
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Revisions
  alias AshPostgres.DataLayer.Info, as: DataLayerInfo

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Revisions #{System.unique_integer([:positive])}",
          host_pattern: "revisions.example.com",
          priority: 100,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: tenant.id,
        actor: user
      )
      |> Ash.create!(tenant: tenant.id)

    %{tenant: tenant, user: user, pipeline: pipeline}
  end

  defp update!(pipeline, attrs, ctx) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)
  end

  defp versions_table, do: DataLayerInfo.table(Pipeline.Version)

  defp versions(pipeline_id, tenant_id) do
    Pipeline.Version
    |> Ash.Query.filter(version_source_id == ^pipeline_id)
    |> Ash.Query.sort(version_inserted_at: :asc, id: :asc)
    |> Ash.read!(authorize?: false, tenant: tenant_id)
  end

  describe "revision" do
    test "is 1 when created and one more with each save that changes something", ctx do
      assert ctx.pipeline.revision == 1

      updated = update!(ctx.pipeline, %{priority: 50}, ctx)
      assert updated.revision == 2

      # Nothing changes: no new revision, and no version.
      same = update!(updated, %{priority: 50}, ctx)
      assert same.revision == 2
      assert length(versions(ctx.pipeline.id, ctx.tenant.id)) == 2

      assert update!(same, %{description: "now described"}, ctx).revision == 3
    end

    test "a bulk save or delete of a record read with a narrow select writes its version", ctx do
      # The pipelines list reads its rows without `revision`, `parameters`
      # or `context` (`PipelinesLive.Index`'s `@pipeline_list_fields`) and
      # hands them to its bulk Enable and Delete.
      narrow =
        Pipeline
        |> Ash.Query.filter(id == ^ctx.pipeline.id)
        |> Ash.Query.select([
          :id,
          :name,
          :description,
          :host_pattern,
          :priority,
          :enabled,
          :labels,
          :conditions,
          :before,
          :implementation,
          :after,
          :on_error,
          :deadline_ms,
          :body_max_bytes,
          :over_limit,
          :failure_log_level,
          :request_body_index,
          :response_body_index,
          :source_exchange_id,
          :inserted_at,
          :updated_at
        ])
        |> Ash.read_one!(tenant: ctx.tenant.id, actor: ctx.user)

      assert %{status: :success} =
               Ash.bulk_update([narrow], :update, %{enabled: false},
                 actor: ctx.user,
                 tenant: ctx.tenant.id,
                 strategy: :stream,
                 return_errors?: true
               )

      [_create, disabled] = versions(ctx.pipeline.id, ctx.tenant.id)
      assert disabled.changes["revision"] == 2
      assert disabled.changes["enabled"] == false
      assert [%{"id" => "upstream"}] = disabled.changes["implementation"]

      assert %{status: :success} =
               Ash.bulk_destroy([narrow], :destroy, %{},
                 actor: ctx.user,
                 tenant: ctx.tenant.id,
                 strategy: :stream,
                 return_errors?: true
               )

      assert %{version_action_type: :destroy} =
               List.last(versions(ctx.pipeline.id, ctx.tenant.id))
    end

    test "is not accepted as input", ctx do
      assert {:error, _error} =
               ctx.pipeline
               |> Ash.Changeset.for_update(:update, %{revision: 40},
                 tenant: ctx.tenant.id,
                 actor: ctx.user
               )
               |> Ash.update(tenant: ctx.tenant.id)
    end

    test "every version is a snapshot holding the revision it made", ctx do
      update!(ctx.pipeline, %{priority: 50}, ctx)

      [create, update] = versions(ctx.pipeline.id, ctx.tenant.id)

      assert create.changes["revision"] == 1
      assert create.changes["priority"] == 100

      # The update changed the priority alone, and still holds the rest.
      assert update.changes["revision"] == 2
      assert update.changes["priority"] == 50
      assert update.changes["name"] == ctx.pipeline.name
      assert update.changes["host_pattern"] == "revisions.example.com"
      assert [%{"id" => "upstream"}] = update.changes["implementation"]
    end
  end

  describe "fetch/3" do
    test "reads the pipeline as it was at a revision", ctx do
      update!(
        ctx.pipeline,
        %{priority: 50, on_error: [%{"id" => "answer", "plugin" => "fail", "settings" => %{}}]},
        ctx
      )

      assert {:ok, first, %DateTime{}} =
               Revisions.fetch(ctx.tenant.id, ctx.pipeline.id, 1)

      assert %Pipeline{} = first
      assert first.id == ctx.pipeline.id
      assert first.tenant_id == ctx.tenant.id
      assert first.revision == 1
      assert first.priority == 100
      assert first.on_error == []
      assert first.name == ctx.pipeline.name

      assert {:ok, second, _saved_at} = Revisions.fetch(ctx.tenant.id, ctx.pipeline.id, 2)
      assert second.priority == 50
      assert [%{"id" => "answer"}] = second.on_error
    end

    test "a revision no version holds is not found", ctx do
      assert {:error, :not_found} = Revisions.fetch(ctx.tenant.id, ctx.pipeline.id, 7)
    end

    test "a deleted pipeline is still read from its versions", ctx do
      update!(ctx.pipeline, %{priority: 50}, ctx)

      ctx.pipeline
      |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: ctx.tenant.id, actor: ctx.user)
      |> Ash.destroy!(tenant: ctx.tenant.id)

      assert {:ok, %{priority: 50, revision: 2}, _saved_at} =
               Revisions.fetch(ctx.tenant.id, ctx.pipeline.id, 2)
    end

    test "another tenant's versions are not read", ctx do
      other = create_tenant()
      assert {:error, :not_found} = Revisions.fetch(other.id, ctx.pipeline.id, 1)
    end
  end

  describe "restore/5" do
    test "saves the pipeline as it was at a revision, as a revision of its own", ctx do
      update!(ctx.pipeline, %{priority: 50}, ctx)

      assert {:ok, restored} =
               Revisions.restore(ctx.tenant.id, ctx.pipeline.id, 1, ctx.user)

      assert restored.priority == 100
      assert restored.revision == 3
    end

    # Version history is where a since-removed attribute lingers: its key
    # is no atom any more, and the restore leaves it out.
    test "a version holding an attribute that no longer exists still restores", ctx do
      update!(ctx.pipeline, %{priority: 50}, ctx)
      [first | _rest] = versions(ctx.pipeline.id, ctx.tenant.id)
      gone = "gone_attribute_#{System.unique_integer([:positive])}"

      AlterneraProxy.Repo.query!(
        "UPDATE #{versions_table()} SET changes = changes || $1 WHERE id = $2",
        [%{gone => "stale"}, Ecto.UUID.dump!(first.id)]
      )

      assert {:ok, restored} =
               Revisions.restore(ctx.tenant.id, ctx.pipeline.id, 1, ctx.user)

      assert restored.priority == 100
    end
  end

  describe "applied/1" do
    test "the applied pipelines' revisions and those their Call steps ran, at any depth" do
      applied = [
        %{
          id: "a",
          revision: 3,
          execution_data: %{
            summary: %{
              steps: [
                %{plugin: "rewrite", summary: %{}},
                %{
                  plugin: "call",
                  summary: %{pipeline_id: "b", pipeline_revision: 5},
                  calls: [
                    %{plugin: "call", summary: %{pipeline_id: "c", pipeline_revision: 1}}
                  ]
                }
              ]
            }
          }
        },
        # A compiled version compiled before revisions, and a draft a
        # preview called: no revision to record.
        %{id: "d", revision: nil},
        %{id: "e"}
      ]

      assert Revisions.applied(applied) == %{"a" => 3, "b" => 5, "c" => 1}
    end

    test "nothing applied records nothing" do
      assert Revisions.applied([]) == %{}
      assert Revisions.applied(nil) == %{}
    end
  end

  describe "of_exchange/2" do
    test "the revision an exchange recorded for a pipeline" do
      exchange = %{applied_pipeline_revisions: %{"a" => 2}}

      assert Revisions.of_exchange(exchange, "a") == 2
      assert Revisions.of_exchange(exchange, "b") == nil
      assert Revisions.of_exchange(%{applied_pipeline_revisions: %{}}, "a") == nil
      assert Revisions.of_exchange(%{}, "a") == nil

      assert Revisions.of_exchange(%{applied_pipeline_revisions: %Ash.NotLoaded{}}, "a") ==
               nil
    end
  end

  describe "executions" do
    test "record the revision their pipeline ran at", ctx do
      tenant_id = ctx.tenant.id

      rows = [
        %{
          id: ctx.pipeline.id,
          execution_data: %{
            pipeline_id: ctx.pipeline.id,
            pipeline_revision: 4,
            summary: %{steps: []},
            success: true
          }
        }
      ]

      assert [%{pipeline_revision: 4}] = Engine.build_execution_records(rows, nil, tenant_id)
    end
  end
end
