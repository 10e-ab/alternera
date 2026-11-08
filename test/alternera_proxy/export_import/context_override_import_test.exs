defmodule AlterneraProxy.ExportImport.ContextOverrideImportTest do
  @moduledoc """
  A tenant's own texts for what the assistant reads
  (`Assistant.ContextOverride`) travel in the tenant settings export as its
  `assistant` section (format version 9): the preview lists each part
  whose text differs here as a field of that section, a part left out
  stays as it is, and an import writes the rest with the hash each
  travelled with, so a part whose shipped text differs here shows as stale.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Format
  alias AlterneraProxy.ExportImport.Importer

  setup do
    source = create_tenant()
    target = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    source_admin = create_user(%{current_tenant_id: source.id})
    target_admin = create_user(%{current_tenant_id: target.id})

    {:ok, _} =
      ContextOverrides.put(source.id, "guide:core", "Our core.", "shipped core", source_admin)

    {:ok, _} =
      ContextOverrides.put(
        source.id,
        "tool:list_pipelines",
        "Lists ours.",
        "shipped",
        source_admin
      )

    %{source: source, target: target, source_admin: source_admin, target_admin: target_admin}
  end

  test "the settings export carries the overrides by part", %{source: source} do
    exported = Exporter.export_settings(source)
    assert exported["format_version"] == 9
    assert Format.current_version() == 9

    assert %{
             "guide:core" => %{"text" => "Our core.", "shipped_hash" => core_hash},
             "tool:list_pipelines" => %{"text" => "Lists ours."}
           } = exported["assistant"]

    assert core_hash == ContextOverrides.hash("shipped core")

    # A tenant that edited nothing exports an empty section.
    assert Exporter.export_settings(create_tenant())["assistant"] == %{}
  end

  test "the preview lists the parts that differ, an import writes them, a part can be left out",
       %{source: source, target: target, target_admin: admin} do
    yaml = source |> Exporter.export_settings() |> Exporter.to_yaml()

    assert {:ok, preview} = Importer.validate(yaml, target.id, actor: admin)
    assert preview.valid

    assert %{"assistant" => fields} = Map.new(preview.settings_changes, &{&1.section, &1.fields})

    assert [
             %{field: "guide:core", from: nil, to: "Our core."},
             %{field: "tool:list_pipelines", from: nil, to: "Lists ours."}
           ] = fields

    assert {:ok, %{settings: %{failed: 0, errors: []}}} =
             Importer.apply_import(yaml, target.id, :update_existing,
               actor: admin,
               leave_out_settings: ["assistant.tool:list_pipelines"]
             )

    assert %{"guide:core" => %{text: "Our core."}} =
             overrides = ContextOverrides.for_tenant(target.id)

    refute Map.has_key?(overrides, "tool:list_pipelines")
    # The hash travelled with it: the target's shipped core differs, so it is stale.
    assert ContextOverrides.status(target.id, "guide:core", "the target's core") == :stale
    assert ContextOverrides.status(target.id, "guide:core", "shipped core") == :modified

    # Imported again, the part holds what the tenant has: nothing differs.
    assert {:ok, preview} = Importer.validate(yaml, target.id, actor: admin)
    assert %{"assistant" => fields} = Map.new(preview.settings_changes, &{&1.section, &1.fields})
    assert [%{field: "tool:list_pipelines"}] = fields

    assert {:ok, %{settings: %{failed: 0}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert %{text: "Lists ours."} = ContextOverrides.get(target.id, "tool:list_pipelines")
  end

  test "a refused part writes none of the section, and an entry without its hash is reported",
       %{target: target, target_admin: admin} do
    yaml =
      Exporter.to_yaml(%{
        "format_version" => 9,
        "resource_type" => "tenant_settings",
        "assistant" => %{
          "guide:core" => %{"text" => "fine", "shipped_hash" => ContextOverrides.hash("s")},
          "nonsense" => %{"text" => "x", "shipped_hash" => ContextOverrides.hash("s")}
        }
      })

    assert {:ok, %{settings: %{failed: 1, errors: ["assistant nonsense: " <> rest]}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert rest =~ "none of the section was written"
    assert {:ok, []} = ContextOverrides.list(target.id)

    # An entry without its hash is an error of its own; the rest goes in.
    yaml =
      Exporter.to_yaml(%{
        "format_version" => 9,
        "resource_type" => "tenant_settings",
        "assistant" => %{
          "guide:core" => %{"text" => "fine", "shipped_hash" => ContextOverrides.hash("s")},
          "tool:get_test" => %{"text" => "no hash"}
        }
      })

    assert {:ok, %{settings: %{updated: 1, failed: 1, errors: [error]}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert error =~ "assistant tool:get_test: an override is a text and a shipped_hash"
    assert {:ok, [%{part: "guide:core", text: "fine"}]} = ContextOverrides.list(target.id)
  end
end
