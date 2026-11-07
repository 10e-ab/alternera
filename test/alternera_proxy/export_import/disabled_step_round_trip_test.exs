defmodule AlterneraProxy.ExportImport.DisabledStepRoundTripTest do
  @moduledoc """
  A disabled pipeline step (`"enabled" => false`) travels with an export
  and lands disabled on import; an enabled step carries no `enabled` key
  either way.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-Via" => "proxy"}}]}
  }

  test "export and import keep a disabled step disabled" do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        PipelineFactory.to_flow(%{
          tenant_id: source.id,
          name: "Half off",
          host_pattern: "api.example.com",
          on_receive: [Map.put(@header, "enabled", false), Map.put(@header, "id", "on")]
        })
      )
      |> Ash.create!(authorize?: false, tenant: source.id)

    document = pipeline |> Exporter.export_pipeline() |> Exporter.to_yaml()
    assert document =~ "enabled: false"

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(document, target.id, :create_only)

    assert [imported] = Ash.read!(Pipeline, authorize?: false, tenant: target.id)
    assert imported.before == pipeline.before
    assert imported.implementation == pipeline.implementation
    # The two steps land in Before; the pivot the old shape converts to is
    # the Implementation.
    assert [%{"enabled" => false, "id" => "rewrite-1"}, second] = imported.before
    refute Map.has_key?(second, "enabled")

    # An update by import keeps it disabled too: the same document
    # changes nothing.
    assert {:ok, %{pipelines: %{unchanged: 1, updated: 0}}} =
             Importer.apply_import(document, target.id, :overwrite_all)

    assert [%{before: [%{"enabled" => false} | _]}] =
             Ash.read!(Pipeline, authorize?: false, tenant: target.id)
  end
end
