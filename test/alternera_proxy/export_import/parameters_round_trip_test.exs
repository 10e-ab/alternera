defmodule AlterneraProxy.ExportImport.ParametersRoundTripTest do
  @moduledoc """
  A pipeline's declared parameters, input and inner ones (spec 059
  FR-040, Q10), survive export and import; the export writes only
  `parameters`. A document without them imports a pipeline that declares
  none.
  An import does not check calls against declarations: callers land
  before callees.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  @parameters [
    %{"name" => "name", "required" => true, "description" => "the name to greet"},
    %{"name" => "lang", "default" => "en", "description" => "sv, de or en"}
  ]

  setup do
    %{source: TestHelpers.create_tenant(), target: TestHelpers.create_tenant()}
  end

  defp create_greeting(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "example · greeting",
          host_pattern: "api.example.com",
          implementation: [%{"id" => "next", "plugin" => "continue"}]
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp read_all(tenant), do: Ash.read!(Pipeline, authorize?: false, tenant: tenant.id)

  test "export then import keeps the parameters", %{source: s, target: t} do
    original = create_greeting(s, %{parameters: @parameters})
    yaml = original |> Exporter.export_pipeline() |> Exporter.to_yaml()

    assert yaml =~ "parameters"

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)
    assert [imported] = read_all(t)
    assert imported.parameters == original.parameters
  end

  test "export then import keeps a wrapper's inner parameters", %{source: s, target: t} do
    wrapper = [%{"name" => "health", "required" => true, "type" => "json", "kind" => "inner"}]
    original = create_greeting(s, %{parameters: @parameters ++ wrapper})
    exported = Exporter.export_pipeline(original)

    refute Map.has_key?(exported, "expects")
    yaml = Exporter.to_yaml(exported)

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)
    assert [imported] = read_all(t)
    assert imported.parameters == original.parameters
    assert [%{"name" => "health", "kind" => "inner"}] = Enum.drop(imported.parameters, 2)
  end

  test "a document with spec 059's kind names is refused (spec 063 K1)", %{
    source: s,
    target: t
  } do
    document =
      s
      |> create_greeting(%{parameters: @parameters})
      |> Exporter.export_pipeline()
      |> Map.put("parameters", [%{"name" => "health", "kind" => "wrapper"}])
      |> Exporter.to_yaml()

    # The message, "kind wrapper is now inner", is Declarations' (its test).
    assert {:ok, %{pipelines: %{failed: 1, created: 0}}} =
             Importer.apply_import(document, t.id, :create_only)

    assert read_all(t) == []
  end

  test "a document without parameters imports a pipeline that declares none", %{
    source: s,
    target: t
  } do
    document =
      s
      |> create_greeting(%{parameters: @parameters})
      |> Exporter.export_pipeline()
      |> Map.delete("parameters")
      |> Exporter.to_yaml()

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(document, t.id, :create_only)

    assert [%{parameters: []}] = read_all(t)
  end
end
