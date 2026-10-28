defmodule AlterneraProxy.Pipelines.LegacyConditionsUpdateTest do
  @moduledoc """
  `ValidateConditions` and `ValidateTransformations` read the changeset with
  `get_attribute/2`, which falls back to the STORED value — so once they were
  added to the primary update action, every update re-validated conditions the
  pipeline was already carrying. A pipeline holding something a later pipeline refuses
  (`case_sensitive`) could then never be disabled, renamed or re-prioritised,
  because the refusal had nothing to do with the change being made.
  """
  use AlterneraProxy.DataCase, async: true

  import Ecto.Query

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Repo

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: tenant.id, name: "Legacy", host_pattern: "api.example.com"},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    # Written by a build that accepted these; nothing migrates them.
    from(r in "pipelines", where: r.id == type(^pipeline.id, :binary_id))
    |> Repo.update_all(
      set: [
        conditions: [
          %{"type" => "path", "operator" => "equals", "value" => "/x", "case_sensitive" => true}
        ]
      ]
    )

    {:ok,
     tenant_id: tenant.id, pipeline: Ash.reload!(pipeline, authorize?: false, tenant: tenant.id)}
  end

  test "a pipeline carrying legacy conditions can still be disabled", %{
    tenant_id: tenant_id,
    pipeline: pipeline
  } do
    assert {:ok, updated} =
             pipeline
             |> Ash.Changeset.for_update(:update, %{enabled: false},
               authorize?: false,
               tenant: tenant_id
             )
             |> Ash.update(tenant: tenant_id)

    refute updated.enabled
    # The stored conditions are untouched, not silently rewritten.
    assert [%{"case_sensitive" => true}] = updated.conditions
  end

  test "a pipeline carrying legacy conditions can still be renamed", %{
    tenant_id: tenant_id,
    pipeline: pipeline
  } do
    assert {:ok, updated} =
             pipeline
             |> Ash.Changeset.for_update(:update, %{name: "Renamed"},
               authorize?: false,
               tenant: tenant_id
             )
             |> Ash.update(tenant: tenant_id)

    assert updated.name == "Renamed"
  end

  test "a method condition naming several methods can be written again", %{
    tenant_id: tenant_id,
    pipeline: pipeline
  } do
    # The pipeline editor re-sends every condition on save, so a condition the
    # matchers accept has to validate too, or renaming the pipeline fails.
    conditions = [%{"type" => "method", "operator" => "equals", "value" => ["GET", "POST"]}]

    assert {:ok, updated} =
             pipeline
             |> Ash.Changeset.for_update(:update, %{name: "Two methods", conditions: conditions},
               authorize?: false,
               tenant: tenant_id
             )
             |> Ash.update(tenant: tenant_id)

    assert updated.conditions == conditions
  end

  test "writing those conditions again is still refused", %{
    tenant_id: tenant_id,
    pipeline: pipeline
  } do
    assert {:error, %Ash.Error.Invalid{} = error} =
             pipeline
             |> Ash.Changeset.for_update(
               :update,
               %{conditions: [%{"type" => "path", "value" => "/y", "case_sensitive" => true}]},
               authorize?: false,
               tenant: tenant_id
             )
             |> Ash.update(tenant: tenant_id)

    assert Enum.any?(error.errors, &(&1.field == :conditions))
  end
end
