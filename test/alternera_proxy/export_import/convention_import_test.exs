defmodule AlterneraProxy.ExportImport.ConventionImportTest do
  @moduledoc """
  An import is not stopped by the target tenant's conventions: a pipeline
  that breaks a refusing rule lands disabled, and the preview and the
  result say so; a test whose name breaks one comes in as it is.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Pipelines.Convention
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()

    Convention.create_convention!(
      %{
        tenant_id: target.id,
        applies_to: :pipeline_name,
        rule: "shop-[a-z]+",
        severity: :refuse,
        message: "Pipeline names are team-service",
        example: "shop-orders"
      },
      tenant: target.id,
      authorize?: false
    )

    %{source: source, target: target}
  end

  defp document(tenant, name) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: name,
      host_pattern: "api.shop.example",
      implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
    |> Exporter.export_pipeline()
    |> Exporter.to_yaml()
  end

  defp read(tenant, name),
    do:
      Pipeline |> Ash.read!(authorize?: false, tenant: tenant.id) |> Enum.find(&(&1.name == name))

  test "the preview says the pipeline lands disabled, and the import lands it so",
       %{source: s, target: t} do
    yaml = document(s, "Orders")

    assert {:ok, preview} = Importer.validate(yaml, t.id)
    assert preview.valid

    assert Enum.any?(
             preview.warnings,
             &(&1 =~ ~s(Pipeline "Orders" breaks this tenant's conventions and lands disabled) and
                 &1 =~ "Pipeline names are team-service (for example shop-orders)")
           ),
           inspect(preview.warnings)

    assert {:ok, results} = Importer.apply_import(yaml, t.id, :create_only)
    assert results.pipelines.created == 1
    assert [landing] = results.pipelines.landed_disabled
    assert landing =~ "lands disabled"

    assert %Pipeline{enabled: false} = read(t, "Orders")
  end

  test "a pipeline that keeps the rules lands as it came", %{source: s, target: t} do
    yaml = document(s, "shop-orders")

    assert {:ok, preview} = Importer.validate(yaml, t.id)
    refute Enum.any?(preview.warnings, &(&1 =~ "lands disabled"))

    assert {:ok, %{pipelines: %{landed_disabled: []}}} =
             Importer.apply_import(yaml, t.id, :create_only)

    assert %Pipeline{enabled: true} = read(t, "shop-orders")
  end
end
