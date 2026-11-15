defmodule AlterneraProxy.ExportImport.PluginNoteImportTest do
  @moduledoc """
  A tenant's notes on plugins (`Assistant.PluginNote`) travel in the tenant
  settings export as its `assistant_plugin_notes` section (format version
  12), by plugin id: the preview lists each note that differs here, an
  import replaces the note on the same plugin and leaves the tenant's
  others alone, one can be left out, and one over the room its topic
  leaves here writes none of the section.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.PluginNotes
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Format
  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxy.Mcp.PipelineGuide

  setup do
    source = create_tenant()
    target = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    source_admin = create_user(%{current_tenant_id: source.id})
    target_admin = create_user(%{current_tenant_id: target.id})

    for {plugin_id, text} <- [{"set", "Set note."}, {"rewrite", "Rewrite note."}] do
      {:ok, _} =
        PluginNotes.put(
          source.id,
          plugin_id,
          text,
          source_admin,
          PipelineGuide.note_room(source.id, plugin_id)
        )
    end

    %{source: source, target: target, target_admin: target_admin}
  end

  defp notes(tenant) do
    {:ok, rows} = PluginNotes.list(tenant.id)
    Map.new(rows, &{&1.plugin_id, &1.text})
  end

  defp changes(preview), do: Map.new(preview.settings_changes, &{&1.section, &1.fields})

  test "the settings export carries the notes by plugin id", %{source: source} do
    exported = Exporter.export_settings(source)
    assert exported["format_version"] == Format.current_version()
    assert Format.current_version() >= 12

    assert exported["assistant_plugin_notes"] == %{
             "set" => %{"text" => "Set note."},
             "rewrite" => %{"text" => "Rewrite note."}
           }

    assert Exporter.export_settings(create_tenant())["assistant_plugin_notes"] == %{}
  end

  test "the preview lists the notes that differ; an import writes them, one can be left out", %{
    source: source,
    target: target,
    target_admin: admin
  } do
    {:ok, _} = PluginNotes.put(target.id, "script", "Ours stays.", admin, nil)
    {:ok, _} = PluginNotes.put(target.id, "set", "Old set note.", admin, nil)

    yaml = source |> Exporter.export_settings() |> Exporter.to_yaml()
    assert {:ok, preview} = Importer.validate(yaml, target.id, actor: admin)

    assert [
             %{field: "rewrite", from: nil, to: "Rewrite note."},
             %{field: "set", from: "Old set note.", to: "Set note."}
           ] = changes(preview)["assistant_plugin_notes"]

    assert {:ok, %{settings: %{failed: 0, errors: []}}} =
             Importer.apply_import(yaml, target.id, :update_existing,
               actor: admin,
               leave_out_settings: ["assistant_plugin_notes.rewrite"]
             )

    assert notes(target) == %{"set" => "Set note.", "script" => "Ours stays."}

    assert {:ok, preview} = Importer.validate(yaml, target.id, actor: admin)
    assert [%{field: "rewrite"}] = changes(preview)["assistant_plugin_notes"]

    assert {:ok, %{settings: %{failed: 0}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert notes(target)["rewrite"] == "Rewrite note."
  end

  test "a note over the room its topic leaves writes none of the section", %{
    target: target,
    target_admin: admin
  } do
    room = PipelineGuide.note_room(target.id, "set")

    yaml =
      Exporter.to_yaml(%{
        "format_version" => Format.current_version(),
        "resource_type" => "tenant_settings",
        "assistant_plugin_notes" => %{
          "rewrite" => %{"text" => "Fits."},
          "set" => %{"text" => String.duplicate("x", room + 1)}
        }
      })

    assert {:ok, %{settings: %{failed: 1, errors: [error]}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert error =~ "assistant_plugin_notes set:"
    assert error =~ "none of the section was written"
    assert notes(target) == %{}
  end

  test "a malformed note is named, the others land", %{target: target, target_admin: admin} do
    yaml =
      Exporter.to_yaml(%{
        "format_version" => Format.current_version(),
        "resource_type" => "tenant_settings",
        "assistant_plugin_notes" => %{"set" => %{"text" => "Fine."}, "odd" => "no map"}
      })

    assert {:ok, %{settings: %{failed: 1, errors: ["assistant_plugin_notes odd: " <> _]}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert notes(target) == %{"set" => "Fine."}
  end
end
