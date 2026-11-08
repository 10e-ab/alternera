defmodule AlterneraProxy.ExportImport.ContextSwitchImportTest do
  @moduledoc """
  The items a tenant turned off in what the assistant reads
  (`Assistant.ContextSwitch`) travel in the tenant settings export as its
  `assistant_switches` section (format version 10): `off`, the whole set.
  The preview lists each item whose state differs here as a field, `on`
  to `off` or back; an item left out stays as it is here; an import makes
  the rest of the file's set the tenant's. A key that is no item is named
  in the preview's warnings and refuses the section, writing none of it.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Format
  alias AlterneraProxy.ExportImport.Importer

  @source_off ["area:pipelines", "conventions", "guide:large-bodies", "tool:list_pipelines"]

  setup do
    source = create_tenant()
    target = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    source_admin = create_user(%{current_tenant_id: source.id})
    target_admin = create_user(%{current_tenant_id: target.id})

    for item <- @source_off do
      {:ok, _} = ContextOverrides.disable(source.id, item, source_admin)
    end

    %{source: source, target: target, target_admin: target_admin}
  end

  test "the settings export carries the items turned off, sorted", %{source: source} do
    exported = Exporter.export_settings(source)
    assert exported["format_version"] == Format.current_version()
    assert exported["assistant_switches"] == %{"off" => @source_off}

    # A tenant with every item on states so: an import turns every item on.
    assert Exporter.export_settings(create_tenant())["assistant_switches"] == %{"off" => []}
  end

  test "an import into another tenant turns the same items off and the others on", %{
    source: source,
    target: target,
    target_admin: admin
  } do
    # On in the source, off in the target: the import turns it back on.
    {:ok, _} = ContextOverrides.disable(target.id, "recipe:set-request-header", admin)
    # Off in both: stays off, not written again.
    {:ok, _} = ContextOverrides.disable(target.id, "conventions", admin)

    yaml = source |> Exporter.export_settings() |> Exporter.to_yaml()

    assert {:ok, preview} = Importer.validate(yaml, target.id, actor: admin)
    assert preview.valid
    assert preview.warnings == []

    assert %{"assistant_switches" => fields} =
             Map.new(preview.settings_changes, &{&1.section, &1.fields})

    assert fields == [
             %{field: "area:pipelines", from: "on", to: "off"},
             %{field: "guide:large-bodies", from: "on", to: "off"},
             %{field: "recipe:set-request-header", from: "off", to: "on"},
             %{field: "tool:list_pipelines", from: "on", to: "off"}
           ]

    assert {:ok, %{settings: %{failed: 0, errors: []}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert ContextOverrides.disabled(target.id) == MapSet.new(@source_off)

    # Imported again, the set is the tenant's: nothing differs, nothing is written.
    assert {:ok, preview} = Importer.validate(yaml, target.id, actor: admin)

    assert %{"assistant_switches" => []} =
             Map.new(preview.settings_changes, &{&1.section, &1.fields})

    assert {:ok, %{settings: %{failed: 0}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert ContextOverrides.disabled(target.id) == MapSet.new(@source_off)
  end

  test "an item left out stays as it is here; the section left out changes nothing", %{
    source: source,
    target: target,
    target_admin: admin
  } do
    {:ok, _} = ContextOverrides.disable(target.id, "recipe:set-request-header", admin)
    yaml = source |> Exporter.export_settings() |> Exporter.to_yaml()

    assert {:ok, %{settings: %{failed: 0}}} =
             Importer.apply_import(yaml, target.id, :update_existing,
               actor: admin,
               leave_out_settings: [
                 # Would turn it off: stays on.
                 "assistant_switches.tool:list_pipelines",
                 # Would turn it on: stays off.
                 "assistant_switches.recipe:set-request-header"
               ]
             )

    assert ContextOverrides.disabled(target.id) ==
             MapSet.new([
               "area:pipelines",
               "conventions",
               "guide:large-bodies",
               "recipe:set-request-header"
             ])

    other = create_tenant()
    other_admin = create_user(%{current_tenant_id: other.id})

    assert {:ok, _} =
             Importer.apply_import(yaml, other.id, :update_existing,
               actor: other_admin,
               leave_out_settings: ["assistant_switches"]
             )

    assert ContextOverrides.disabled(other.id) == MapSet.new()
  end

  test "a file without the section leaves the tenant's switches as they are", %{
    target: target,
    target_admin: admin
  } do
    {:ok, _} = ContextOverrides.disable(target.id, "conventions", admin)

    yaml =
      Exporter.to_yaml(%{
        "format_version" => 9,
        "resource_type" => "tenant_settings",
        "assistant" => %{}
      })

    assert {:ok, preview} = Importer.validate(yaml, target.id, actor: admin)
    refute Enum.any?(preview.settings_changes, &(&1.section == "assistant_switches"))

    assert {:ok, %{settings: %{failed: 0}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert ContextOverrides.disabled(target.id) == MapSet.new(["conventions"])
  end

  test "a key that is no item is named in the preview and refuses the whole section", %{
    target: target,
    target_admin: admin
  } do
    {:ok, _} = ContextOverrides.disable(target.id, "conventions", admin)

    for {bad, named} <- [
          {"tool:assistant_permission", ~s("tool:assistant_permission")},
          {"guide:core", ~s("guide:core")},
          {"nonsense", ~s("nonsense")},
          {42, "42"}
        ] do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 10,
          "resource_type" => "tenant_settings",
          "assistant_switches" => %{"off" => ["tool:list_pipelines", bad]}
        })

      assert {:ok, preview} = Importer.validate(yaml, target.id, actor: admin)
      # The rest of a file still imports, as with a settings group the actions refuse.
      assert preview.valid
      assert [warning] = preview.warnings

      assert warning ==
               "assistant_switches: #{named} is not an item that can be turned off " <>
                 "(area:<area>, guide:<topic> other than guide:core, conventions, " <>
                 "tool:<name> other than assistant_permission and propose_form_values, " <>
                 "or recipe:<slug>); the section will not be imported"

      assert {:ok, %{settings: %{failed: 1, errors: [error]}}} =
               Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

      assert error =~ "assistant_switches: #{named} is not an item that can be turned off"
      assert error =~ "(none of the section was written)"
      assert ContextOverrides.disabled(target.id) == MapSet.new(["conventions"])
    end

    # A section that is no list of items is refused the same way.
    yaml =
      Exporter.to_yaml(%{
        "format_version" => 10,
        "resource_type" => "tenant_settings",
        "assistant_switches" => %{"off" => "conventions"}
      })

    assert {:ok, %{settings: %{failed: 1, errors: [error]}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert error =~ "assistant_switches: expected off, a list of the items turned off"
    assert ContextOverrides.disabled(target.id) == MapSet.new(["conventions"])
  end
end
