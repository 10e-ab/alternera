defmodule Alternera.ExportImport.SchemaImportTest do
  @moduledoc """
  A tenant's registry schemas travel in an archive (format version 13):
  an import creates them references first, leaves one that holds the
  file's description and body Unchanged, updates one whose body differs
  (its revision goes up), and writes them before the pipelines, so a
  Validate JSON step that refers to one imports in the same archive.
  Schemas that are all new here and refer to each other in a cycle are
  refused, and an older document carries none.
  """
  use Alternera.DataCase, async: true

  alias Alternera.ExportImport.{Archive, Exporter, Importer}
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Schema
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers

  @line %{"type" => "object", "required" => ["sku"]}
  @order %{
    "type" => "object",
    "required" => ["id", "lines"],
    "properties" => %{
      "lines" => %{"type" => "array", "items" => %{"$ref" => "registry:orders/Line"}}
    }
  }

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)

    %{source: source, target: target}
  end

  defp create!(tenant, name, body, attrs \\ %{}) do
    {:ok, schema} =
      Schema.create(
        Map.merge(%{tenant_id: tenant.id, name: name, body: body}, attrs),
        authorize?: false,
        tenant: tenant.id
      )

    schema
  end

  defp schemas(tenant) do
    {:ok, rows} = Schema.list_for_tenant(tenant.id, authorize?: false, tenant: tenant.id)
    Map.new(rows, &{&1.name, &1})
  end

  defp export!(tenant, pipelines \\ []) do
    {:ok, zip} =
      Archive.create_archive([], pipelines, tenant,
        include_settings: false,
        schemas: Map.values(schemas(tenant))
      )

    zip
  end

  defp import!(zip, ctx, mode, opts \\ []) do
    {:ok, results} = Importer.apply_import(zip, ctx.target.id, mode, opts)
    results
  end

  defp validating_pipeline!(tenant) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Orders",
        host_pattern: "orders.example.com",
        priority: 100,
        before: [
          %{
            "id" => "check",
            "plugin" => "validate",
            "settings" => %{"schema" => %{"$ref" => "registry:orders/Order"}}
          }
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.create!(tenant: tenant.id)
  end

  test "the archive carries each schema under schemas/, its name kept", ctx do
    create!(ctx.source, "orders/Line", @line, %{
      description: "A line",
      labels: %{"area" => "orders"}
    })

    {:ok, contents} = ctx.source |> export!() |> Archive.extract_archive()

    assert [doc] = contents.schemas
    assert doc["resource_type"] == "schema"
    assert doc["name"] == "orders/Line"
    assert doc["description"] == "A line"
    assert doc["labels"] == %{"area" => "orders"}
    assert doc["format"] == "json_schema"
    assert YamlElixir.read_from_string!(doc["source"]) == @line
    refute Map.has_key?(doc, "revision")
    assert contents.meta["resource_counts"]["schemas"] == 1

    assert Exporter.export_schema(%{
             name: "a",
             description: nil,
             format: :json_schema,
             source: "{}"
           })[
             "format_version"
           ] == 28
  end

  test "one schema's file, taken out of an archive, imports on its own", ctx do
    create!(ctx.source, "orders/Line", @line, %{description: "A line"})
    {:ok, contents} = ctx.source |> export!() |> Archive.extract_archive()
    yaml = contents.schemas |> hd() |> Exporter.to_yaml()

    {:ok, preview} = Importer.validate(yaml, ctx.target.id)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.schemas == %{create: 1, update: 0, skip: 0}

    assert %{created: 1, failed: 0} = import!(yaml, ctx, :create_only).schemas
    assert %{"orders/Line" => %{description: "A line", body: @line}} = schemas(ctx.target)
    assert %{unchanged: 1} = import!(yaml, ctx, :update_existing).schemas
  end

  test "an uploaded YAML file whose aliases expand past the limit is refused", ctx do
    # Ten levels of ten aliases each: 10^11 values from about 900 bytes.
    block = fn name, item -> "#{name}: &#{name}\n" <> String.duplicate("  - #{item}\n", 10) end
    laughs = block.("a0", "x") <> Enum.map_join(1..10, "", &block.("a#{&1}", "*a#{&1 - 1}"))

    assert {:error, [message]} = Importer.validate(laughs, ctx.target.id)
    assert message =~ "The file is not valid YAML: line"
    assert message =~ "more than 1000000 values"
  end

  test "a round trip creates references first, then is unchanged, then updates", ctx do
    # Created in the order that sorts the referring one first in the archive.
    create!(ctx.source, "orders/Line", @line)
    create!(ctx.source, "orders/Order", @order, %{description: "An order"})
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.schemas == %{create: 2, update: 0, skip: 0}
    # References first.
    assert ["orders/Line", "orders/Order"] =
             for(%{resource_type: "schema", name: name} <- preview.changes, do: name)

    assert %{created: 2, failed: 0, errors: []} = import!(zip, ctx, :create_only).schemas

    landed = schemas(ctx.target)
    assert landed["orders/Order"].body == @order
    assert landed["orders/Order"].description == "An order"
    assert landed["orders/Order"].revision == 1

    # The same file again: nothing to write, in any mode.
    assert %{unchanged: 2, updated: 0, created: 0} = import!(zip, ctx, :overwrite_all).schemas
    assert %{skipped: 2, unchanged: 0} = import!(zip, ctx, :create_only).schemas

    # A changed body updates it here, and its revision goes up.
    source_line = schemas(ctx.source)["orders/Line"]
    changed = Map.put(@line, "required", ["sku", "qty"])

    {:ok, _} =
      Schema.update(source_line, %{body: changed}, authorize?: false, tenant: ctx.source.id)

    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
    assert preview.summary.schemas == %{create: 0, update: 1, skip: 1}

    assert [%{action: :update, name: "orders/Line", diff: %{"body" => %{to: ^changed}}}] =
             Enum.filter(preview.changes, &(&1.resource_type == "schema"))

    assert %{updated: 1, unchanged: 1} = import!(zip, ctx, :update_existing).schemas
    line = schemas(ctx.target)["orders/Line"]
    assert line.body == changed
    assert line.revision == 2

    # Labels alone update it and keep the revision.
    source_line = schemas(ctx.source)["orders/Line"]

    {:ok, _} =
      Schema.update(source_line, %{labels: %{"area" => "orders"}},
        authorize?: false,
        tenant: ctx.source.id
      )

    zip = export!(ctx.source)
    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)

    assert [%{diff: %{"labels" => %{to: %{"area" => "orders"}}}}] =
             Enum.filter(
               preview.changes,
               &(&1.resource_type == "schema" and &1.action == :update)
             )

    assert %{updated: 1} = import!(zip, ctx, :update_existing).schemas
    line = schemas(ctx.target)["orders/Line"]
    assert line.labels == %{"area" => "orders"}
    assert line.revision == 2
  end

  test "a pipeline whose Validate step refers to an imported schema imports with it", ctx do
    create!(ctx.source, "orders/Line", @line)
    create!(ctx.source, "orders/Order", @order)
    pipeline = validating_pipeline!(ctx.source)
    zip = export!(ctx.source, [pipeline])

    # The preview checks the pipeline against the file's schemas.
    {:ok, preview} = Importer.validate(zip, ctx.target.id)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.pipelines.create == 1

    results = import!(zip, ctx, :create_only)
    assert %{created: 2, failed: 0} = results.schemas
    assert %{created: 1, failed: 0, errors: []} = results.pipelines

    # Without the schemas the pipeline is refused for its reference.
    other = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(other.id, other)

    {:ok, results} =
      Importer.apply_import(zip, other.id, :create_only, include_schemas: false)

    assert results.schemas.created == 0
    assert %{created: 0, failed: 1, errors: [error]} = results.pipelines
    assert error =~ "orders/Order"
  end

  test "schemas new here that refer to each other in a cycle are refused", ctx do
    create!(ctx.source, "x/a", %{"type" => "object"})
    create!(ctx.source, "x/b", %{"properties" => %{"a" => %{"$ref" => "registry:x/a"}}})
    a = schemas(ctx.source)["x/a"]

    {:ok, _} =
      Schema.update(a, %{body: %{"properties" => %{"b" => %{"$ref" => "registry:x/b"}}}},
        authorize?: false,
        tenant: ctx.source.id
      )

    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id)
    refute preview.valid
    assert Enum.any?(preview.errors, &(&1 =~ "cycle"))

    assert %{created: 0, failed: 2} = import!(zip, ctx, :create_only).schemas
    assert schemas(ctx.target) == %{}

    # With one of them here already, the cycle imports.
    create!(ctx.target, "x/a", %{"type" => "object"})
    assert %{created: 1, updated: 1, failed: 0} = import!(zip, ctx, :overwrite_all).schemas
  end

  test "a version 12 document carries no schemas", ctx do
    create!(ctx.source, "orders/Line", @line)
    zip = export!(ctx.source)

    # The same archive, its meta claiming version 12.
    {:ok, entries} = :zip.unzip(zip, [:memory])

    entries =
      Enum.map(entries, fn
        {~c"meta.yaml", content} ->
          {~c"meta.yaml", String.replace(content, ~r/format_version: \d+/, "format_version: 12")}

        other ->
          other
      end)

    {:ok, {_name, old}} = :zip.create(~c"old.zip", entries, [:memory])

    {:ok, preview} = Importer.validate(old, ctx.target.id)
    assert preview.format_version == 12
    assert preview.summary.schemas == %{create: 0, update: 0, skip: 0}
    assert %{created: 0} = import!(old, ctx, :create_only).schemas
    assert schemas(ctx.target) == %{}
  end
end
