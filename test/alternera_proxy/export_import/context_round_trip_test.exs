defmodule AlterneraProxy.ExportImport.ContextRoundTripTest do
  @moduledoc """
  A pipeline's declared context (spec 063 C4) survives export and import;
  an import with a bad declaration, or with a context read of a name that
  neither the import nor the tenant declares (C30), is refused. A reader
  imported together with the pipeline that declares the name lands.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ExportImport.{Archive, Exporter, Importer}
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  @context [%{"name" => "request_id", "type" => "text", "description" => "the request's id"}]

  setup do
    %{source: TestHelpers.create_tenant(), target: TestHelpers.create_tenant()}
  end

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "request context",
          host_pattern: "api.example.com",
          implementation: [%{"id" => "next", "plugin" => "continue"}]
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp read_all(tenant), do: Ash.read!(Pipeline, authorize?: false, tenant: tenant.id)

  defp reader_attrs do
    %{
      name: "reader",
      priority: 100,
      implementation: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{"status" => 200, "body" => "${context.request_id}"}
        }
      ]
    }
  end

  test "export then import keeps the context (C4)", %{source: s, target: t} do
    original = create_pipeline(s, %{context: @context})
    yaml = original |> Exporter.export_pipeline() |> Exporter.to_yaml()

    assert yaml =~ "request_id"
    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)
    assert [imported] = read_all(t)
    assert imported.context == original.context
  end

  test "a bad declaration is refused", %{source: s, target: t} do
    document =
      s
      |> create_pipeline(%{context: @context})
      |> Exporter.export_pipeline()
      |> Map.put("context", [%{"name" => "1st"}])
      |> Exporter.to_yaml()

    assert {:ok, %{pipelines: %{failed: 1, created: 0}}} =
             Importer.apply_import(document, t.id, :create_only)
  end

  test "a read of a name nobody declares is refused; with its owner it lands (C30)", %{
    source: s,
    target: t
  } do
    owner = create_pipeline(s, %{context: @context})
    reader = create_pipeline(s, reader_attrs())

    alone = reader |> Exporter.export_pipeline() |> Exporter.to_yaml()

    {:ok, preview} = Importer.validate(alone, t.id)
    refute preview.valid
    assert Enum.any?(preview.errors, &(&1 =~ "reads context request_id, which no pipeline"))

    assert {:ok, %{pipelines: %{failed: 1, created: 0}}} =
             Importer.apply_import(alone, t.id, :create_only)

    {:ok, together} = Archive.create_archive([], [owner, reader], s)

    assert {:ok, preview} = Importer.validate(together, t.id)
    assert preview.valid

    assert {:ok, %{pipelines: %{created: 2}}} =
             Importer.apply_import(together, t.id, :create_only)
  end
end
