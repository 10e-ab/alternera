defmodule AlterneraProxy.ExportImport.BodyIndexImportTest do
  @moduledoc """
  A pipeline's `request_body_index` and `response_body_index` travel in
  its export and come back on import. A document without them (written
  before they existed) imports them as `auto`; a value that is none of
  `auto`, `always` and `off` is refused by the resource, so the import
  creates nothing rather than run on a setting it cannot read.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  setup do
    %{source: TestHelpers.create_tenant(), target: TestHelpers.create_tenant()}
  end

  defp document(fields) do
    Map.merge(
      %{
        "format_version" => 7,
        "resource_type" => "pipeline",
        "name" => "Orders",
        "host_pattern" => "orders.example.invalid",
        "before" => [],
        "implementation" => [%{"id" => "go", "type" => "continue"}],
        "after" => [],
        "on_error" => []
      },
      fields
    )
  end

  defp imported(tenant), do: Ash.read!(Pipeline, authorize?: false, tenant: tenant.id)

  test "the settings make the round trip", %{source: s, target: t} do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: s.id,
        name: "Orders",
        host_pattern: "orders.example.invalid",
        before: [],
        implementation: [%{"id" => "go", "type" => "continue"}],
        after: [],
        request_body_index: "always",
        response_body_index: "off"
      })
      |> Ash.create!(authorize?: false, tenant: s.id)

    exported = Exporter.export_pipeline(pipeline)
    assert exported["request_body_index"] == "always"
    assert exported["response_body_index"] == "off"

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(Exporter.to_yaml(exported), t.id, :create_only)

    assert [%{request_body_index: "always", response_body_index: "off"}] = imported(t)
  end

  test "a document without them imports auto", %{target: t} do
    yaml = Exporter.to_yaml(document(%{}))

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)
    assert [%{request_body_index: "auto", response_body_index: "auto"}] = imported(t)
  end

  test "a value it cannot read creates nothing", %{target: t} do
    yaml = Exporter.to_yaml(document(%{"request_body_index" => "sometimes"}))

    result = Importer.apply_import(yaml, t.id, :create_only)

    refute match?({:ok, %{pipelines: %{created: 1}}}, result)
    assert imported(t) == []
  end
end
