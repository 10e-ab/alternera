defmodule Alternera.ExportImport.RecipeImportTest do
  @moduledoc """
  A tenant's pipeline recipes travel with Export All (format version 8):
  the archive carries them, and an import into another tenant creates
  them, replaces one it has by slug, or skips it under Create only. The
  check runs again where they land (`Mcp.RecipeCheck.import_create/3`,
  through `ExportImport.Hooks`): a recipe whose test fails there lands
  stale with the reason, never refused. `include_recipes: false` leaves
  them out, and the tenant's cap of recipes fails what passes it.
  """
  use Alternera.DataCase, async: true

  alias Alternera.ExportImport.{Archive, Exporter, Importer}
  alias Alternera.Mcp.RecipeCheck
  alias Alternera.Pipelines.Recipe
  alias Alternera.Pipelines.Recipes
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers

  @pipeline """
  name: orders trace header
  host_pattern: api.shop.example
  before:
    - id: add-trace
      plugin: set
      configuration:
        values:
          - {to: {in: request_headers, name: X-Trace-Origin}, value: edge}
  implementation:
    - id: upstream
      type: upstream
  """

  @tests """
  - name: sends the trace origin upstream
    request: {method: GET, url: http://api.shop.example/orders/1}
    expectations:
      assertions:
        - {type: request_header, header_name: X-Trace-Origin, operator: equals, value: edge}
  """

  @attrs %{
    title: "Add the standard tracing header",
    description: "Every request upstream carries X-Trace-Origin: edge.",
    category: :headers,
    labels: %{"plugin" => "set", "side" => "before"},
    pipeline_text: @pipeline,
    tests_text: @tests
  }

  @slug "add_the_standard_tracing_header"

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)

    %{
      source: source,
      target: target,
      source_admin: TestHelpers.member_with_key(source, :tenant_admin),
      target_admin: TestHelpers.member_with_key(target, :tenant_admin)
    }
  end

  # A row past the check: for a recipe whose test fails, and for the cap.
  defp unchecked!(tenant, attrs) do
    Recipe
    |> Ash.Changeset.for_create(
      :create,
      @attrs |> Map.merge(attrs) |> Map.put(:tenant_id, tenant.id),
      tenant: tenant.id,
      authorize?: false,
      private_arguments: %{checked: true}
    )
    |> Ash.create!()
  end

  defp export!(tenant) do
    {:ok, recipes} = Recipes.list(tenant.id)
    {:ok, zip} = Archive.create_archive([], [], tenant, recipes: recipes)
    zip
  end

  defp import!(zip, ctx, mode, opts \\ []) do
    {:ok, results} =
      Importer.apply_import(zip, ctx.target.id, mode, [actor: ctx.target_admin] ++ opts)

    results.recipes
  end

  defp recipe_here(ctx) do
    {:ok, recipes} = Recipes.list(ctx.target.id)
    Enum.find(recipes, &(&1.slug == @slug))
  end

  test "an export round trip creates, then replaces by slug, then skips", ctx do
    {:ok, original} = RecipeCheck.create(@attrs, ctx.source.id, ctx.source_admin)
    zip = export!(ctx.source)

    # The preview lists it as new.
    {:ok, preview} = Importer.validate(zip, ctx.target.id, actor: ctx.target_admin)
    assert preview.valid
    assert preview.summary.recipes == %{create: 1, replace: 0, skip: 0}

    assert [%{resource_type: "recipe", action: :create, name: "Add the standard tracing header"}] =
             Enum.filter(preview.changes, &(&1.resource_type == "recipe"))

    assert %{created: 1, failed: 0, errors: [], landed_stale: []} =
             import!(zip, ctx, :create_only)

    landed = recipe_here(ctx)
    assert landed.title == original.title
    assert landed.description == original.description
    assert landed.category == :headers
    assert landed.labels == original.labels
    assert landed.pipeline_text == @pipeline
    assert landed.tests_text == @tests
    refute landed.stale
    assert landed.checked_at
    assert landed.id != original.id
    assert is_nil(landed.source_pipeline_id)

    # The same file again: nothing to replace.
    assert %{unchanged: 1, updated: 0} = import!(zip, ctx, :overwrite_all)

    # The source changes it; the next export replaces it here, by slug.
    {:ok, _} =
      RecipeCheck.update(original, %{description: "Now with a reason."}, ctx.source_admin)

    zip = export!(ctx.source)

    {:ok, preview} =
      Importer.validate(zip, ctx.target.id, actor: ctx.target_admin, mode: :update_existing)

    assert preview.summary.recipes == %{create: 0, replace: 1, skip: 0}

    assert [%{action: :replace, diff: %{"description" => %{to: "Now with a reason."}}}] =
             Enum.filter(preview.changes, &(&1.resource_type == "recipe"))

    # Create only leaves the one here as it is.
    {:ok, preview} = Importer.validate(zip, ctx.target.id, actor: ctx.target_admin)
    assert preview.summary.recipes == %{create: 0, replace: 0, skip: 1}
    assert %{skipped: 1, updated: 0} = import!(zip, ctx, :create_only)
    assert recipe_here(ctx).description == original.description

    assert %{updated: 1, failed: 0} = import!(zip, ctx, :update_existing)
    assert recipe_here(ctx).description == "Now with a reason."
    assert recipe_here(ctx).id == landed.id
    assert {:ok, [_]} = Recipes.list(ctx.target.id)
  end

  test "one recipe's file, taken out of an archive, imports on its own", ctx do
    {:ok, original} = RecipeCheck.create(@attrs, ctx.source.id, ctx.source_admin)
    {:ok, doc} = Exporter.export_recipe(original)
    yaml = Exporter.to_yaml(doc)

    {:ok, preview} = Importer.validate(yaml, ctx.target.id, actor: ctx.target_admin)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.recipes == %{create: 1, replace: 0, skip: 0}

    assert %{created: 1, failed: 0, errors: []} = import!(yaml, ctx, :create_only)
    assert recipe_here(ctx).pipeline_text == @pipeline
  end

  test "a recipe whose test fails where it lands is kept stale with the reason", ctx do
    failing = String.replace(@tests, "value: edge}", "value: core}")
    unchecked!(ctx.source, %{tests_text: failing})

    assert %{created: 1, failed: 0, landed_stale: [stale]} =
             import!(export!(ctx.source), ctx, :create_only)

    assert stale =~ "Add the standard tracing header: Not every test of the recipe passes"

    landed = recipe_here(ctx)
    assert landed.stale
    assert landed.stale_reason =~ "sends the trace origin upstream"
    # A stale recipe leaves the search.
    assert Recipes.for_tenant(ctx.target.id) == []
  end

  test "include_recipes: false leaves them out", ctx do
    {:ok, _} = RecipeCheck.create(@attrs, ctx.source.id, ctx.source_admin)

    assert %{created: 0, failed: 0} =
             import!(export!(ctx.source), ctx, :create_only, include_recipes: false)

    assert Recipes.list(ctx.target.id) == {:ok, []}
  end

  test "a recipe past the tenant's cap fails, the preview warns, the rest import", ctx do
    {:ok, _} = RecipeCheck.create(@attrs, ctx.source.id, ctx.source_admin)
    zip = export!(ctx.source)

    for n <- 1..Recipe.max_per_tenant() do
      unchecked!(ctx.target, %{title: "House recipe number #{n}", slug: "house_recipe_#{n}"})
    end

    {:ok, preview} = Importer.validate(zip, ctx.target.id, actor: ctx.target_admin)
    assert Enum.any?(preview.warnings, &(&1 =~ "would pass the 200 a tenant may have"))

    assert %{created: 0, failed: 1, errors: [error]} = import!(zip, ctx, :create_only)
    assert error =~ "Add the standard tracing header"
    assert error =~ "at most 200 recipes"
  end

  test "a file with two recipes of one slug says so in the preview, and the second fails", ctx do
    {:ok, recipe} = RecipeCheck.create(@attrs, ctx.source.id, ctx.source_admin)
    {:ok, zip} = Archive.create_archive([], [], ctx.source, recipes: [recipe, recipe])

    {:ok, preview} = Importer.validate(zip, ctx.target.id, actor: ctx.target_admin)

    assert Enum.any?(
             preview.warnings,
             &(&1 =~ "2 recipes with the slug #{@slug}: the first is imported")
           )

    assert %{created: 1, failed: 1} = import!(zip, ctx, :create_only)
  end

  test "a file's empty labels written as [] compare as the stored none", ctx do
    {:ok, _} = RecipeCheck.create(%{@attrs | labels: %{}}, ctx.source.id, ctx.source_admin)
    zip = export!(ctx.source)
    assert %{created: 1} = import!(zip, ctx, :create_only)

    {:ok, entries} = :zip.unzip(zip, [:memory])

    entries =
      Enum.map(entries, fn {name, body} ->
        if List.starts_with?(name, ~c"recipes/"),
          do: {name, String.replace(body, ~r/^labels:.*$/m, "labels: []")},
          else: {name, body}
      end)

    {:ok, {_name, edited}} = :zip.create(~c"export.zip", entries, [:memory])

    {:ok, preview} =
      Importer.validate(edited, ctx.target.id, actor: ctx.target_admin, mode: :update_existing)

    assert preview.summary.recipes.replace == 0
    assert %{unchanged: 1, updated: 0} = import!(edited, ctx, :overwrite_all)
  end

  test "a version 7 archive imports no recipe, whatever it holds", ctx do
    {:ok, _} = RecipeCheck.create(@attrs, ctx.source.id, ctx.source_admin)
    {:ok, entries} = :zip.unzip(export!(ctx.source), [:memory])

    entries =
      Enum.map(entries, fn
        {~c"meta.yaml", meta} ->
          {~c"meta.yaml", String.replace(meta, ~r/format_version: \d+/, "format_version: 7")}

        entry ->
          entry
      end)

    {:ok, {_name, zip}} = :zip.create(~c"export.zip", entries, [:memory])

    assert %{created: 0} = import!(zip, ctx, :create_only)
    assert Recipes.list(ctx.target.id) == {:ok, []}
  end
end
