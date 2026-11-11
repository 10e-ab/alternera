defmodule AlterneraProxy.ExportImport.FlowImportTest do
  @moduledoc """
  Import of an export made before the sections (spec 056 S1, contract
  case 17): a format 4 document's pipelines carry `on_receive`, `on_send`
  and `continue`. Import converts them with the migration's rule
  (`Pipelines.Flow.from_legacy/3`) and `validate` says it did. Export
  writes `before`, `implementation` and `after` (format 5).
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ExportImport.{Exporter, Format, Importer}
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  @recv [
    %{
      "id" => "rewrite-1",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-Via" => "proxy"}}]}
    }
  ]

  @send [
    %{
      "id" => "rewrite-2",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "remove" => ["Server"]}]}
    }
  ]

  defp old_document(name, continue?) do
    %{
      "format_version" => 4,
      "resource_type" => "pipeline",
      "name" => name,
      "host_pattern" => "api.example.com",
      "priority" => 25,
      "enabled" => true,
      "continue" => continue?,
      "conditions" => [],
      "on_receive" => @recv,
      "on_send" => @send,
      "on_error" => [],
      "deadline_ms" => 10_000,
      "labels" => %{}
    }
  end

  defp read_all(tenant), do: Ash.read!(Pipeline, authorize?: false, tenant: tenant.id)

  setup do
    %{tenant: TestHelpers.create_tenant()}
  end

  # Version 5 brought the sections; later versions keep them.
  test "the format version is past 5", _ctx do
    assert Format.current_version() > 5
  end

  defp plugins(pipeline),
    do:
      Enum.map([pipeline.before, pipeline.implementation, pipeline.after], fn nodes ->
        Enum.map(nodes, &AlterneraProxy.Pipelines.Node.step_kind/1)
      end)

  test "continue: true imports as Before, [Continue], After", %{tenant: t} do
    yaml = old_document("chain", true) |> Exporter.to_yaml()

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)
    assert [imported] = read_all(t)

    assert plugins(imported) == [["rewrite"], ["continue"], ["rewrite"]]

    expected = Flow.from_legacy(old_document("chain", true), true)
    assert imported.implementation == expected["implementation"]
  end

  test "continue: false imports with an Upstream (no answer-only site matches)", %{tenant: t} do
    yaml = old_document("terminal", false) |> Exporter.to_yaml()

    assert {:ok, _} = Importer.apply_import(yaml, t.id, :create_only)
    assert [imported] = read_all(t)
    assert plugins(imported) == [["rewrite"], ["upstream"], ["rewrite"]]
  end

  test "validate reports the conversion", %{tenant: t} do
    yaml = old_document("chain", true) |> Exporter.to_yaml()

    assert {:ok, preview} = Importer.validate(yaml, t.id)
    assert Enum.any?(preview.warnings, &(&1 =~ "chain" and &1 =~ "sections"))
  end

  test "export writes the sections and no old key", %{tenant: t} do
    yaml = old_document("chain", true) |> Exporter.to_yaml()
    {:ok, _} = Importer.apply_import(yaml, t.id, :create_only)
    [imported] = read_all(t)

    exported = Exporter.export_pipeline(imported)

    assert exported["format_version"] == Format.current_version()
    assert is_list(exported["before"])
    assert [%{"type" => "continue"}] = exported["implementation"]
    assert is_list(exported["after"])
    refute Map.has_key?(exported, "flow")
    refute Map.has_key?(exported, "on_receive")
    refute Map.has_key?(exported, "on_send")
    refute Map.has_key?(exported, "continue")
  end

  test "a converted pipeline's export imports unchanged into another tenant", %{tenant: t} do
    yaml = old_document("chain", true) |> Exporter.to_yaml()
    {:ok, _} = Importer.apply_import(yaml, t.id, :create_only)
    [converted] = read_all(t)

    # A tenant with no reverse site for the host: nothing to place it by.
    other = TestHelpers.create_tenant()
    exported = converted |> Exporter.export_pipeline() |> Exporter.to_yaml()

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(exported, other.id, :create_only)

    assert [again] = read_all(other)

    assert {again.before, again.implementation, again.after} ==
             {converted.before, converted.implementation, converted.after}

    assert [%{"type" => "continue"}] = again.implementation
  end

  test "validate words each conversion by the row it took", %{tenant: t} do
    yaml = old_document("chain", true) |> Exporter.to_yaml()
    assert {:ok, preview} = Importer.validate(yaml, t.id)
    assert Enum.any?(preview.warnings, &(&1 =~ "a Continue as Implementation"))

    yaml = old_document("terminal", false) |> Exporter.to_yaml()
    assert {:ok, preview} = Importer.validate(yaml, t.id)
    assert Enum.any?(preview.warnings, &(&1 =~ "an Upstream as Implementation"))
  end

  test "a format 3 document (sections) converts the same way", %{tenant: t} do
    yaml = old_document("three", true) |> Map.put("format_version", 3) |> Exporter.to_yaml()

    assert {:ok, _} = Importer.apply_import(yaml, t.id, :create_only)
    assert [imported] = read_all(t)
    assert plugins(imported) == [["rewrite"], ["continue"], ["rewrite"]]
  end
end
