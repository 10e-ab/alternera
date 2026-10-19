defmodule ReactiveProxy.ExportImport.ParametersRoundTripTest do
  @moduledoc """
  A pipeline's declared parameters, call and wrapper ones (spec 059
  FR-040, Q10), survive export and import; the export writes only
  `parameters`. A document without them imports a pipeline that declares
  none; an export made before Q10 that holds a wrapper's expected values
  apart (`expects`) imports them as wrapper parameters.
  An import does not check calls against declarations: callers land
  before callees.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.ExportImport.{Exporter, Importer}
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.TestHelpers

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

  test "export then import keeps a wrapper's wrapper parameters", %{source: s, target: t} do
    wrapper = [%{"name" => "health", "required" => true, "type" => "json", "kind" => "wrapper"}]
    original = create_greeting(s, %{parameters: @parameters ++ wrapper})
    exported = Exporter.export_pipeline(original)

    refute Map.has_key?(exported, "expects")
    yaml = Exporter.to_yaml(exported)

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)
    assert [imported] = read_all(t)
    assert imported.parameters == original.parameters
    assert [%{"name" => "health", "kind" => "wrapper"}] = Enum.drop(imported.parameters, 2)
  end

  test "an old export's expects import as wrapper parameters", %{source: s, target: t} do
    document =
      s
      |> create_greeting(%{parameters: @parameters})
      |> Exporter.export_pipeline()
      |> Map.put("expects", [%{"name" => "health", "required" => true, "type" => "json"}])
      |> Map.put("after", [
        %{
          "id" => "old-read",
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "source" => "return json.encode(provided.health)",
            "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "seen"}}]
          }
        }
      ])
      |> Exporter.to_yaml()

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(document, t.id, :create_only)

    assert [imported] = read_all(t)

    assert [
             %{"name" => "name", "kind" => "call"},
             %{"name" => "lang", "kind" => "call"},
             %{"name" => "health", "required" => true, "type" => "json", "kind" => "wrapper"}
           ] = imported.parameters

    # Its sections are upgraded too: the Lua global is input now.
    assert [%{"settings" => %{"source" => "return json.encode(input.health)"}}] = imported.after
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
