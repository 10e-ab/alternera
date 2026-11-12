defmodule AlterneraProxy.ExportImport.GuideTopicImportTest do
  @moduledoc """
  A tenant's own guide topics (`Assistant.GuideTopic`, migration guides)
  travel in the tenant settings export as its `assistant_guides` section
  (format version 11), by slug: the preview lists each topic that differs
  here, an import adds or replaces by slug and leaves the tenant's other
  topics alone, one can be left out, and a refused topic writes none.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.MigrationGuides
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
      MigrationGuides.create(
        source.id,
        %{title: "From Acme Gateway", source_platform: "Acme Gateway", text: "Acme map."},
        source_admin
      )

    {:ok, off} =
      MigrationGuides.create(
        source.id,
        %{title: "From Old Edge", source_platform: "Old Edge", text: "Edge map."},
        source_admin
      )

    {:ok, _} = MigrationGuides.update(off, %{enabled: false}, source_admin)

    %{source: source, target: target, target_admin: target_admin}
  end

  defp topics(tenant) do
    {:ok, rows} = MigrationGuides.list(tenant.id)
    Map.new(rows, &{&1.slug, &1})
  end

  test "the settings export carries the topics by slug", %{source: source} do
    exported = Exporter.export_settings(source)
    assert exported["format_version"] == Format.current_version()

    assert %{
             "from_acme_gateway" => %{
               "kind" => "migration",
               "title" => "From Acme Gateway",
               "source_platform" => "Acme Gateway",
               "text" => "Acme map.",
               "enabled" => true
             },
             "from_old_edge" => %{"enabled" => false}
           } = exported["assistant_guides"]

    assert Exporter.export_settings(create_tenant())["assistant_guides"] == %{}
  end

  test "the preview lists the topics that differ; an import adds them, one can be left out", %{
    source: source,
    target: target,
    target_admin: admin
  } do
    {:ok, _} =
      MigrationGuides.create(
        target.id,
        %{title: "Ours", source_platform: "Ours", text: "Stays."},
        admin
      )

    yaml = source |> Exporter.export_settings() |> Exporter.to_yaml()
    assert {:ok, preview} = Importer.validate(yaml, target.id, actor: admin)

    assert %{"assistant_guides" => fields} =
             Map.new(preview.settings_changes, &{&1.section, &1.fields})

    assert [
             %{
               field: "from_acme_gateway",
               from: nil,
               to: "From Acme Gateway\nFrom: Acme Gateway\n\nAcme map."
             },
             %{field: "from_old_edge", to: "From Old Edge (off)" <> _}
           ] = fields

    assert {:ok, %{settings: %{failed: 0, errors: []}}} =
             Importer.apply_import(yaml, target.id, :update_existing,
               actor: admin,
               leave_out_settings: ["assistant_guides.from_old_edge"]
             )

    assert %{"from_acme_gateway" => %{text: "Acme map.", enabled: true}, "ours" => _} =
             here = topics(target)

    refute Map.has_key?(here, "from_old_edge")

    # Imported again, the topic holds what the tenant has: only the one left out differs.
    assert {:ok, preview} = Importer.validate(yaml, target.id, actor: admin)

    assert %{"assistant_guides" => [%{field: "from_old_edge"}]} =
             Map.new(preview.settings_changes, &{&1.section, &1.fields})

    assert {:ok, %{settings: %{failed: 0}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert %{"from_old_edge" => %{enabled: false}} = topics(target)
  end

  test "a topic of the same slug is replaced; a refused one writes none of the section", %{
    target: target,
    target_admin: admin
  } do
    {:ok, _} =
      MigrationGuides.create(
        target.id,
        %{title: "From Acme Gateway", source_platform: "Acme", text: "Old."},
        admin
      )

    yaml =
      Exporter.to_yaml(%{
        "format_version" => 11,
        "resource_type" => "tenant_settings",
        "assistant_guides" => %{
          "from_acme_gateway" => %{
            "title" => "From Acme Gateway",
            "source_platform" => "Acme",
            "text" => "New."
          },
          "no_platform" => %{"title" => "No platform", "text" => "x"}
        }
      })

    # The preview shows the topic as written: no empty `From:` line.
    assert {:ok, preview} = Importer.validate(yaml, target.id, actor: admin)

    assert %{"assistant_guides" => [_, %{field: "no_platform", to: "No platform\n\nx"}]} =
             Map.new(preview.settings_changes, &{&1.section, &1.fields})

    assert {:ok, %{settings: %{failed: 1, errors: ["assistant_guides no_platform: " <> rest]}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert rest =~ "none of the section was written"
    assert %{"from_acme_gateway" => %{text: "Old."}} = topics(target)
  end

  test "a topic of a kind there is not is refused, not raised", %{
    target: target,
    target_admin: admin
  } do
    yaml =
      Exporter.to_yaml(%{
        "format_version" => 11,
        "resource_type" => "tenant_settings",
        "assistant_guides" => %{
          "odd" => %{
            "kind" => "no_such_kind_anywhere",
            "title" => "Odd",
            "source_platform" => "P",
            "text" => "x"
          }
        }
      })

    assert {:ok, %{settings: %{failed: 1, errors: ["assistant_guides odd: " <> rest]}}} =
             Importer.apply_import(yaml, target.id, :update_existing, actor: admin)

    assert rest =~ "none of the section was written"
    assert topics(target) == %{}
  end

  test "a slug no title could give (a hand-edited file) is refused", %{
    target: target,
    target_admin: admin
  } do
    import = fn slug ->
      Exporter.to_yaml(%{
        "format_version" => 11,
        "resource_type" => "tenant_settings",
        "assistant_guides" => %{
          slug => %{"title" => "From Acme", "source_platform" => "Acme", "text" => "x"}
        }
      })
      |> Importer.apply_import(target.id, :update_existing, actor: admin)
    end

    # Outside the attribute's `[a-z0-9_]+` pattern.
    assert {:ok, %{settings: %{failed: 1, errors: [error]}}} = import.("From Acme!")
    assert error =~ "assistant_guides From Acme!: slug"

    # Within it, yet no title gives a leading or a doubled underscore.
    assert {:ok, %{settings: %{failed: 1, errors: [error]}}} = import.("_from__acme")
    assert error =~ "assistant_guides _from__acme: slug"
    assert error =~ "as a title gives (from_acme)"
    assert error =~ "none of the section was written"

    assert topics(target) == %{}
  end

  test "new topics past the tenant's cap are refused; replacing one is not", %{
    target: target,
    target_admin: admin
  } do
    alias AlterneraProxy.Assistant.GuideTopic

    max = GuideTopic.max_per_tenant()

    topic = fn n, text ->
      {"t#{n}", %{"title" => "T#{n}", "source_platform" => "P", "text" => text}}
    end

    import = fn numbers, text ->
      Exporter.to_yaml(%{
        "format_version" => 11,
        "resource_type" => "tenant_settings",
        "assistant_guides" => Map.new(numbers, &topic.(&1, text))
      })
      |> Importer.apply_import(target.id, :update_existing, actor: admin)
    end

    assert {:ok, %{settings: %{failed: 0}}} = import.(1..max, "x")
    assert map_size(topics(target)) == max

    # One more new slug is past the cap: none of the section is written.
    assert {:ok, %{settings: %{failed: 1, errors: [error]}}} = import.([1, max + 1], "y")
    assert error =~ "assistant_guides t#{max + 1}: a tenant has at most #{max} guide topics"
    refute Map.has_key?(topics(target), "t#{max + 1}")
    assert %{"t1" => %{text: "x"}} = topics(target)

    # Slugs it has already are replaced at the cap.
    assert {:ok, %{settings: %{failed: 0, updated: 1}}} = import.([1, 2], "z")
    assert %{"t1" => %{text: "z"}, "t2" => %{text: "z"}} = topics(target)

    # A tenant over the cap already (a cap lowered since) has room for none.
    {:ok, _} =
      GuideTopic.put(
        %{tenant_id: target.id, slug: "extra", title: "Extra", source_platform: "P", text: "x"},
        actor: AlterneraProxy.SystemActor.new(),
        tenant: target.id
      )

    # One new slug: without the clamp, a negative drop let exactly this one in.
    assert {:ok, %{settings: %{failed: 1, errors: [error]}}} = import.([max + 1], "y")

    assert error =~ "assistant_guides t#{max + 1}: a tenant has at most #{max} guide topics"
  end
end
