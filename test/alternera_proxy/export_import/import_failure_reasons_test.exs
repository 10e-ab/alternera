defmodule AlterneraProxy.ExportImport.ImportFailureReasonsTest do
  @moduledoc """
  A failed test or pipeline was only counted under Results, its reason
  reaching `logs/error.log` alone, and the preview counted a pipeline the
  save check refuses as a create or a change. Results now lists each failed
  entry by name with its reason, and the preview runs the save check.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  @marker "marker-value"

  # A pipeline whose step reads a variable no step of it writes: the save
  # check refuses it (`FlowCheck.var_ref_errors/1`).
  setup do
    source = TestHelpers.create_tenant()

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        PipelineFactory.to_flow(%{
          tenant_id: source.id,
          name: "Reads a stranger's variable",
          host_pattern: "api.example.com",
          on_receive: [
            %{
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [%{"type" => "headers", "set" => %{"X-Via" => @marker}}]
              }
            }
          ]
        })
      )
      |> Ash.create!(authorize?: false, tenant: source.id)

    yaml =
      pipeline
      |> Exporter.export_pipeline()
      |> Exporter.to_yaml()
      |> String.replace(@marker, "${var.missing}")

    %{yaml: yaml, target: TestHelpers.create_tenant()}
  end

  test "the preview refuses the pipeline and does not count it", %{yaml: yaml, target: target} do
    assert {:ok, preview} = Importer.validate(yaml, target.id)

    refute preview.valid
    assert preview.summary.pipelines.create == 0
    assert preview.changes == []

    assert [error] = preview.errors
    assert error =~ ~s(Pipeline "Reads a stranger's variable":)
    assert error =~ "reads variable missing"
  end

  test "the preview refuses a change to an existing pipeline too", %{yaml: yaml, target: target} do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(%{
        tenant_id: target.id,
        name: "Reads a stranger's variable",
        host_pattern: "api.example.com"
      })
    )
    |> Ash.create!(authorize?: false, tenant: target.id)

    assert {:ok, preview} = Importer.validate(yaml, target.id, mode: :overwrite_all)

    refute preview.valid
    assert preview.summary.pipelines.update == 0
    assert [error] = preview.errors
    assert error =~ "reads variable missing"
  end

  test "Results names the failed pipeline with its reason", %{yaml: yaml, target: target} do
    assert {:ok, results} = Importer.apply_import(yaml, target.id, :create_only)

    assert results.pipelines.failed == 1
    assert [error] = results.pipelines.errors
    assert error =~ "Reads a stranger's variable: "
    assert error =~ "reads variable missing"
    refute error =~ "\n"

    assert results.tests.errors == []
    assert Ash.read!(Pipeline, authorize?: false, tenant: target.id) == []
  end
end
