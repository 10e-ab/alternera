defmodule ReactiveProxy.ExportImport.PipelineRoundTripTest do
  @moduledoc """
  A pipeline survives export and import with its match and its steps in
  order. Import finds the pipeline to update by id first, then by name. On
  an installation without a step's licence feature that step is dropped,
  the rest of the pipeline still lands, and the preview says which step
  goes.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.ExportImport.{Exporter, Importer}
  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.TestHelpers

  @request_rewrite %{
    "plugin" => "rewrite",
    "settings" => %{
      "direction" => "request",
      "rewrites" => [%{"type" => "headers", "add" => %{"X-Via" => "proxy"}}]
    }
  }
  @response_rewrite %{
    "plugin" => "rewrite",
    "settings" => %{
      "direction" => "response",
      "rewrites" => [%{"type" => "headers", "remove" => ["Server"]}]
    }
  }
  @configuration %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}
  @conditions [%{"type" => "path", "operator" => "starts_with", "value" => "/api"}]

  setup do
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    %{source: TestHelpers.create_tenant(), target: TestHelpers.create_tenant()}
  end

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Round trip",
          host_pattern: "api\\.example\\.com",
          priority: 25,
          continue: true,
          conditions: @conditions,
          steps: [@configuration, @request_rewrite, @response_rewrite]
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp read_all(tenant), do: Ash.read!(Pipeline, authorize?: false, tenant: tenant.id)

  defp yaml(pipeline), do: pipeline |> Exporter.export_pipeline() |> Exporter.to_yaml()

  test "export then import keeps the match and the steps in order", %{source: s, target: t} do
    original = create_pipeline(s, %{})

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(yaml(original), t.id, :create_only)

    assert [imported] = read_all(t)

    assert imported.host_pattern == original.host_pattern
    assert imported.priority == 25
    assert imported.continue
    assert imported.conditions == @conditions
    assert imported.steps == original.steps

    assert Enum.map(imported.steps, & &1["plugin"]) == [
             "configuration",
             "rewrite",
             "rewrite"
           ]
  end

  test "an export carries the step ids and import keeps them", %{source: s, target: t} do
    original =
      create_pipeline(s, %{steps: [Map.put(@configuration, "id", "timeouts"), @request_rewrite]})

    assert Enum.map(original.steps, & &1["id"]) == ["timeouts", "rewrite-1"]
    assert yaml(original) =~ "timeouts"

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(yaml(original), t.id, :create_only)

    assert [imported] = read_all(t)
    assert Enum.map(imported.steps, & &1["id"]) == ["timeouts", "rewrite-1"]
  end

  test "an export carries step descriptions and import keeps them; a changed one is an update",
       %{source: s, target: t} do
    described = Map.put(@request_rewrite, "description", "Marks proxied\ntraffic")
    original = create_pipeline(s, %{steps: [@configuration, described]})

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(yaml(original), t.id, :create_only)

    assert [imported] = read_all(t)

    assert [%{"id" => "configuration-1"}, %{"id" => "rewrite-1", "description" => text}] =
             imported.steps

    assert text == "Marks proxied\ntraffic"

    assert {:ok, preview} = Importer.validate(yaml(original), s.id, mode: :update_existing)
    assert preview.summary.pipelines.update == 0

    changed = %{
      original
      | steps: List.update_at(original.steps, 1, &Map.put(&1, "description", "Other"))
    }

    assert {:ok, preview} = Importer.validate(yaml(changed), s.id, mode: :update_existing)
    assert preview.summary.pipelines.update == 1
  end

  test "an export made before steps had ids imports with default ids", %{
    source: s,
    target: t
  } do
    original = create_pipeline(s, %{})
    without_ids = %{original | steps: Enum.map(original.steps, &Map.delete(&1, "id"))}
    document = yaml(without_ids)
    refute document =~ "rewrite-1"

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(document, t.id, :create_only)

    assert [imported] = read_all(t)

    assert Enum.map(imported.steps, & &1["id"]) ==
             ["configuration-1", "rewrite-1", "rewrite-2"]
  end

  test "an export without ids over the same pipeline is no change, and keeps the stored ids",
       %{source: s} do
    original =
      create_pipeline(s, %{
        steps: [@configuration, Map.put(@request_rewrite, "id", "via"), @response_rewrite]
      })

    without_ids = %{original | steps: Enum.map(original.steps, &Map.delete(&1, "id"))}
    document = yaml(without_ids)

    assert {:ok, preview} = Importer.validate(document, s.id, mode: :update_existing)
    assert preview.summary.pipelines.update == 0

    {:ok, _} =
      original
      |> Ash.Changeset.for_update(:update, %{steps: Enum.reverse(original.steps)})
      |> Ash.update(authorize?: false, tenant: s.id)

    assert {:ok, %{pipelines: %{updated: 1}}} =
             Importer.apply_import(document, s.id, :update_existing)

    assert [updated] = read_all(s)
    assert Enum.map(updated.steps, & &1["id"]) == ["configuration-1", "via", "rewrite-1"]
  end

  test "import updates the pipeline with the same id, even after a rename", %{source: s} do
    original = create_pipeline(s, %{})
    document = yaml(original)

    {:ok, _} =
      original
      |> Ash.Changeset.for_update(:update, %{
        name: "Renamed",
        steps: [@request_rewrite, @response_rewrite]
      })
      |> Ash.update(authorize?: false, tenant: s.id)

    assert {:ok, %{pipelines: %{updated: 1, created: 0}}} =
             Importer.apply_import(document, s.id, :update_existing)

    assert [updated] = read_all(s)
    assert updated.id == original.id
    assert updated.name == "Round trip"
    assert updated.steps == original.steps
  end

  test "without an id match, import updates the pipeline with the same name", %{
    source: s,
    target: t
  } do
    original = create_pipeline(s, %{})
    existing = create_pipeline(t, %{steps: []})
    refute existing.id == original.id

    assert {:ok, %{pipelines: %{updated: 1, created: 0}}} =
             Importer.apply_import(yaml(original), t.id, :update_existing)

    assert [updated] = read_all(t)
    assert updated.id == existing.id
    assert updated.steps == original.steps
  end

  test "without the licence a Configuration step is dropped and the preview says so", %{
    source: s,
    target: t
  } do
    document = yaml(create_pipeline(s, %{}))
    Licensing.put_test_override(:features, %{configuration_plugin: false})

    assert {:ok, preview} = Importer.validate(document, t.id)
    assert preview.valid

    assert Enum.any?(
             preview.warnings,
             &(&1 =~ "Round trip" and &1 =~ "configuration step will not be imported")
           ),
           inspect(preview.warnings)

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(document, t.id, :create_only)

    assert [imported] = read_all(t)

    assert imported.steps == [
             Map.put(@request_rewrite, "id", "rewrite-1"),
             Map.put(@response_rewrite, "id", "rewrite-2")
           ]
  end
end
