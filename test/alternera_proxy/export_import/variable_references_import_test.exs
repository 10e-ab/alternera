defmodule AlterneraProxy.ExportImport.VariableReferencesImportTest do
  @moduledoc """
  Tenant variables across export and import (046 Sc11, Sc12): an export
  keeps a step's `{{secret.NAME}}` and `{{NAME}}` as the reference text and
  never a value; importing into a tenant that does not define the names
  imports the step all the same and lists each in the preview's
  `variables` (`Pipelines.VariableManifest`); and an installation
  not licensed for variables drops the steps that reference them, saying so.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TenantVarFixtures

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  @secret_value "s3cr3t-value-never-exported"

  defp header_step(value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Token" => value}}]}
    }

  @plain_step %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Via" => "proxy"}}]}
  }

  setup do
    source = TestHelpers.create_tenant()
    create_variable(source.id, "TOKEN", @secret_value, secret: true)
    create_variable(source.id, "ENV", "staging")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        PipelineFactory.to_flow(%{
          tenant_id: source.id,
          name: "Uses variables",
          host_pattern: "api.example.com",
          on_receive: [header_step("Bearer {{secret.TOKEN}} {{ENV}}"), @plain_step]
        })
      )
      |> Ash.create!(authorize?: false, tenant: source.id)

    yaml = pipeline |> Exporter.export_pipeline() |> Exporter.to_yaml()
    %{yaml: yaml, target: TestHelpers.create_tenant()}
  end

  defp imported(tenant), do: Ash.read!(Pipeline, authorize?: false, tenant: tenant.id)

  test "the export holds the references, never a value", %{yaml: yaml} do
    assert yaml =~ "{{secret.TOKEN}}"
    assert yaml =~ "{{ENV}}"
    refute yaml =~ @secret_value
  end

  test "an import into a tenant without the variables lists them and keeps the step", %{
    yaml: yaml,
    target: target
  } do
    assert {:ok, preview} = Importer.validate(yaml, target.id)
    assert preview.valid

    assert preview.variables |> Enum.map(&{&1.name, &1.kind, &1.status}) |> Enum.sort() ==
             [{"ENV", :plain, :missing}, {"TOKEN", :secret, :missing}]

    assert {:ok, _} = Importer.apply_import(yaml, target.id, :create_only)
    assert [pipeline] = imported(target)
    assert [first, _] = Flow.split(pipeline).request
    assert inspect(first) =~ "{{secret.TOKEN}}"
  end

  test "without the variables licence the referencing step is dropped, with a warning", %{
    yaml: yaml,
    target: target
  } do
    Licensing.put_test_override(:features, %{variables: false})

    assert {:ok, preview} = Importer.validate(yaml, target.id)

    assert Enum.any?(
             preview.warnings,
             &(&1 =~ "Uses variables" and &1 =~ "not licensed for the tenant variables")
           ),
           inspect(preview.warnings)

    assert {:ok, _} = Importer.apply_import(yaml, target.id, :create_only)
    assert [pipeline] = imported(target)
    assert [kept] = Flow.split(pipeline).request
    assert kept["settings"] == @plain_step["settings"]
  end
end
