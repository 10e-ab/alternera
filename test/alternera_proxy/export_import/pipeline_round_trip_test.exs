defmodule AlterneraProxy.ExportImport.PipelineRoundTripTest do
  @moduledoc """
  A pipeline survives export and import with its match and its sections,
  steps in order. Import finds the pipeline to update by id first, then by name. On
  an installation without a step's licence feature that step is dropped,
  the rest of the pipeline still lands, and the preview says which step
  goes.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  @request_rewrite %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-Via" => "proxy"}}]}
  }
  @response_rewrite %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "remove" => ["Server"]}]}
  }
  @configuration %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}
  @conditions [%{"type" => "path", "operator" => "starts_with", "value" => "/api"}]
  @continue %{"id" => "continue", "plugin" => "continue"}

  setup do
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    %{source: TestHelpers.create_tenant(), target: TestHelpers.create_tenant()}
  end

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Round trip",
        host_pattern: "api.example.com",
        priority: 25,
        conditions: @conditions
      }
      |> Map.merge(flow([@configuration, @request_rewrite], [@response_rewrite]))
      |> Map.merge(attrs)
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp read_all(tenant), do: Ash.read!(Pipeline, authorize?: false, tenant: tenant.id)

  # Sections that continue: the request steps in Before, the Continue
  # pivot, the response steps in After (the old `continue: true` with On
  # receive and On send).
  defp flow(request, response),
    do: %{before: request, implementation: [@continue], after: response}

  defp sections(pipeline), do: Map.take(pipeline, [:before, :implementation, :after, :on_error])

  defp request_side(pipeline), do: Flow.split(pipeline).request
  defp response_side(pipeline), do: Flow.split(pipeline).response

  defp ids(nodes), do: Enum.map(nodes, & &1["id"])

  # The pipeline as an export made before steps had ids would carry it.
  defp without_ids(pipeline) do
    strip = fn nodes -> Enum.map(nodes, &Map.delete(&1, "id")) end

    %{
      pipeline
      | before: strip.(pipeline.before),
        implementation: strip.(pipeline.implementation),
        after: strip.(pipeline.after),
        on_error: strip.(pipeline.on_error)
    }
  end

  defp yaml(pipeline), do: pipeline |> Exporter.export_pipeline() |> Exporter.to_yaml()

  test "export then import keeps the match and the steps in order", %{source: s, target: t} do
    original = create_pipeline(s, %{})

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(yaml(original), t.id, :create_only)

    assert [imported] = read_all(t)

    assert imported.host_pattern == original.host_pattern
    assert imported.priority == 25
    assert Flow.pivot_kind(imported) == :continue
    assert imported.conditions == @conditions
    assert sections(imported) == sections(original)
    assert imported.deadline_ms == original.deadline_ms

    assert Enum.map(request_side(imported), & &1["plugin"]) == ["configuration", "rewrite"]
    assert Enum.map(response_side(imported), & &1["plugin"]) == ["rewrite"]
  end

  test "export then import keeps the body limit and its policy", %{source: s, target: t} do
    original = create_pipeline(s, %{body_max_bytes: 8_388_608, over_limit: "bypass"})

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(yaml(original), t.id, :create_only)

    assert [imported] = read_all(t)
    assert imported.body_max_bytes == 8_388_608
    assert imported.over_limit == "bypass"
  end

  test "a document without a body limit imports the defaults", %{source: s, target: t} do
    original = create_pipeline(s, %{})

    document =
      original
      |> Exporter.export_pipeline()
      |> Map.drop(["body_max_bytes", "over_limit"])
      |> Exporter.to_yaml()

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(document, t.id, :create_only)

    assert [imported] = read_all(t)
    assert imported.body_max_bytes == nil
    assert imported.over_limit == "refuse"
  end

  test "an export carries the step ids and import keeps them", %{source: s, target: t} do
    original =
      create_pipeline(
        s,
        flow([Map.put(@configuration, "id", "timeouts"), @request_rewrite], [@response_rewrite])
      )

    assert ids(request_side(original)) == ["timeouts", "rewrite-1"]
    assert ids(response_side(original)) == ["rewrite-2"]
    assert yaml(original) =~ "timeouts"

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(yaml(original), t.id, :create_only)

    assert [imported] = read_all(t)
    assert ids(request_side(imported)) == ["timeouts", "rewrite-1"]
    assert ids(response_side(imported)) == ["rewrite-2"]
  end

  test "an export carries step descriptions and import keeps them; a changed one is an update",
       %{source: s, target: t} do
    described = Map.put(@request_rewrite, "description", "Marks proxied\ntraffic")
    original = create_pipeline(s, flow([@configuration, described], []))

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(yaml(original), t.id, :create_only)

    assert [imported] = read_all(t)

    assert [%{"id" => "configuration-1"}, %{"id" => "rewrite-1", "description" => text}] =
             request_side(imported)

    assert text == "Marks proxied\ntraffic"

    assert {:ok, preview} = Importer.validate(yaml(original), s.id, mode: :update_existing)
    assert preview.summary.pipelines.update == 0

    changed = %{
      original
      | before: List.update_at(original.before, 1, &Map.put(&1, "description", "Other"))
    }

    assert {:ok, preview} = Importer.validate(yaml(changed), s.id, mode: :update_existing)
    assert preview.summary.pipelines.update == 1
  end

  test "an export made before steps had ids imports with default ids", %{
    source: s,
    target: t
  } do
    original = create_pipeline(s, %{})
    document = yaml(without_ids(original))
    refute document =~ "rewrite-1"

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(document, t.id, :create_only)

    assert [imported] = read_all(t)

    # Numbered across the pipeline in flow order, the request side first;
    # the pivot gets its plugin's default id.
    assert ids(request_side(imported)) == ["configuration-1", "rewrite-1"]
    assert ids(response_side(imported)) == ["rewrite-2"]
  end

  test "an export without ids over the same pipeline is no change, and keeps the stored ids",
       %{source: s} do
    original =
      create_pipeline(
        s,
        flow([@configuration, Map.put(@request_rewrite, "id", "via")], [@response_rewrite])
      )

    document = yaml(without_ids(original))

    assert {:ok, preview} = Importer.validate(document, s.id, mode: :update_existing)
    assert preview.summary.pipelines.update == 0

    {:ok, _} =
      original
      |> Ash.Changeset.for_update(
        :update,
        flow(Enum.reverse(request_side(original)), response_side(original))
      )
      |> Ash.update(authorize?: false, tenant: s.id)

    assert {:ok, %{pipelines: %{updated: 1}}} =
             Importer.apply_import(document, s.id, :update_existing)

    assert [updated] = read_all(s)
    assert ids(request_side(updated)) == ["configuration-1", "via"]
    assert ids(response_side(updated)) == ["rewrite-1"]
  end

  test "import updates the pipeline with the same id, even after a rename", %{source: s} do
    original = create_pipeline(s, %{})
    document = yaml(original)

    {:ok, _} =
      original
      |> Ash.Changeset.for_update(
        :update,
        Map.put(flow([@request_rewrite], [@response_rewrite]), :name, "Renamed")
      )
      |> Ash.update(authorize?: false, tenant: s.id)

    assert {:ok, %{pipelines: %{updated: 1, created: 0}}} =
             Importer.apply_import(document, s.id, :update_existing)

    assert [updated] = read_all(s)
    assert updated.id == original.id
    assert updated.name == "Round trip"
    assert sections(updated) == sections(original)
  end

  test "without an id match, import updates the pipeline with the same name", %{
    source: s,
    target: t
  } do
    original = create_pipeline(s, %{})
    existing = create_pipeline(t, flow([], []))
    refute existing.id == original.id

    assert {:ok, %{pipelines: %{updated: 1, created: 0}}} =
             Importer.apply_import(yaml(original), t.id, :update_existing)

    assert [updated] = read_all(t)
    assert updated.id == existing.id
    assert sections(updated) == sections(original)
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

    assert request_side(imported) == [Map.put(@request_rewrite, "id", "rewrite-1")]
    assert response_side(imported) == [Map.put(@response_rewrite, "id", "rewrite-2")]
  end
end
