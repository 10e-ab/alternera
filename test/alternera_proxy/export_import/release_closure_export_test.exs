defmodule AlterneraProxy.ExportImport.ReleaseClosureExportTest do
  @moduledoc """
  A release file (`ReleaseClosure`) carries the registry schemas and API definitions its
  pipelines refer to, at the revisions the release pinned, so that it
  imports into a tenant that has none of them.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineRelease
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.PipelineTest

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    dev = create_tenant()
    prod = create_tenant()
    dev_user = create_user(%{current_tenant_id: dev.id})
    prod_user = create_user(%{current_tenant_id: prod.id})

    SettingsCache.update_tenant_settings_sync(dev.id, dev)
    SettingsCache.update_tenant_settings_sync(prod.id, prod)

    {:ok, dev} = Releases.turn_on(dev, dev_user)
    {:ok, prod} = Releases.turn_on(prod, prod_user)

    %{dev: dev, prod: prod, dev_user: dev_user, prod_user: prod_user}
  end

  defp schema!(tenant, name, body) do
    {:ok, schema} =
      Schema.create(%{tenant_id: tenant.id, name: name, body: body},
        authorize?: false,
        tenant: tenant.id
      )

    schema
  end

  defp validating_pipeline!(tenant, user, ref),
    do:
      pipeline!(tenant, user, %{
        "plugin" => "validate",
        "settings" => %{"schema" => %{"$ref" => "registry:" <> ref}}
      })

  defp pipeline!(tenant, user, step) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Checks orders",
        host_pattern: "orders.example.com",
        priority: 10,
        before: [Map.put(step, "id", "check")],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp definition!(ctx) do
    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.dev.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["orders.example.com"],
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{
              "/orders" => %{
                "post" => %{
                  "requestBody" => %{
                    "content" => %{
                      "application/json" => %{"schema" => %{"$ref" => "registry:shop/Order"}}
                    }
                  },
                  "responses" => %{"201" => %{"description" => "made"}}
                }
              }
            }
          }
        },
        authorize?: false,
        tenant: ctx.dev.id
      )

    {:ok, _release} = Versions.release(ctx.dev.id, definition.id, "1.0.0", actor: ctx.dev_user)
    definition
  end

  defp export!(ctx) do
    {:ok, release} = Releases.create(ctx.dev.id, ctx.dev_user, name: "Orders")
    {release, yaml(release)}
  end

  defp yaml(release) do
    {:ok, map} = Exporter.export_release(release, :unmasked)
    Exporter.to_yaml(map)
  end

  defp file(yaml) do
    {:ok, map} = YamlElixir.read_from_string(yaml)
    map
  end

  defp names(list), do: list |> List.wrap() |> Enum.map(& &1["name"])

  defp stored(model, tenant) do
    {:ok, rows} = model.list_for_tenant(tenant.id, authorize?: false, tenant: tenant.id)
    Map.new(rows, &{&1.name, &1})
  end

  defp import!(yaml, ctx),
    do: Importer.apply_import(yaml, ctx.prod.id, :create_only, actor: ctx.prod_user)

  test "a pipeline's registry schema crosses with the release", ctx do
    schema!(ctx.dev, "orders/Line", %{"type" => "object"})

    schema!(ctx.dev, "orders/Order", %{
      "type" => "object",
      "properties" => %{"lines" => %{"items" => %{"$ref" => "registry:orders/Line"}}}
    })

    validating_pipeline!(ctx.dev, ctx.dev_user, "orders/Order")
    {_release, yaml} = export!(ctx)
    assert names(file(yaml)["schemas"]) == ["orders/Line", "orders/Order"]

    assert {:ok, results} = import!(yaml, ctx)
    assert results.pipelines.failed == 0, inspect(results.pipelines.errors)
    assert is_integer(results.release)
  end

  test "the file holds a schema as the release pinned it, and none it does not refer to", ctx do
    order = schema!(ctx.dev, "orders/Order", %{"type" => "object"})
    schema!(ctx.dev, "misc/Other", %{"type" => "string"})
    validating_pipeline!(ctx.dev, ctx.dev_user, "orders/Order")
    {_release, yaml} = export!(ctx)

    {:ok, _} =
      Schema.update(order, %{body: %{"type" => "array"}}, authorize?: false, tenant: ctx.dev.id)

    assert names(file(yaml)["schemas"]) == ["orders/Order"]
    refute Map.has_key?(file(yaml), "api_definitions")

    assert {:ok, %{release: number}} = import!(yaml, ctx)
    assert is_integer(number)
    assert stored(Schema, ctx.prod)["orders/Order"].body == %{"type" => "object"}
    refute Map.has_key?(stored(Schema, ctx.prod), "misc/Other")
  end

  test "a definition a step names crosses with its releases and its document's schemas",
       ctx do
    schema!(ctx.dev, "shop/Order", %{"type" => "object"})
    definition!(ctx)

    pipeline!(ctx.dev, ctx.dev_user, %{
      "plugin" => "validate_api",
      "settings" => %{"api_definition" => "Shop", "api_definition_version" => "^1.0"}
    })

    {_release, yaml} = export!(ctx)

    assert [%{"name" => "Shop", "releases" => [%{"version" => "1.0.0"}]}] =
             file(yaml)["api_definitions"]

    assert names(file(yaml)["schemas"]) == ["shop/Order"]

    assert {:ok, results} = import!(yaml, ctx)
    assert results.pipelines.failed == 0, inspect(results.pipelines.errors)
    assert is_integer(results.release)
    assert Map.has_key?(stored(ApiDefinition, ctx.prod), "Shop")
    assert Map.has_key?(stored(Schema, ctx.prod), "shop/Order")
  end

  test "a definition left out that a pipeline names needs the tenant to have one of that name",
       ctx do
    schema!(ctx.dev, "shop/Order", %{"type" => "object"})
    definition!(ctx)

    naming =
      pipeline!(ctx.dev, ctx.dev_user, %{
        "plugin" => "validate_api",
        "settings" => %{"api_definition" => "Shop", "api_definition_version" => "^1.0"}
      })

    {_release, yaml} = export!(ctx)
    missing = "API definition Shop: left out, but this tenant has none of that name"

    for opts <- [[leave_out_api_definitions: ["Shop"]], [include_api_definitions: false]] do
      {:ok, preview} = Importer.validate(yaml, ctx.prod.id, opts)
      refute preview.valid

      assert Enum.any?(
               preview.errors,
               &(&1 =~ missing and &1 =~ "the pipeline Checks orders names it")
             )

      assert {:error, [error]} = Importer.apply_import(yaml, ctx.prod.id, :create_only, opts)
      assert error =~ missing
      assert Ash.read!(Pipeline, tenant: ctx.prod.id, authorize?: false) == []
    end

    # Without its pipelines, or the one that names it unticked, nothing
    # names it; with one here it is not missing.
    for opts <- [[include_pipelines: false], [leave_out: [to_string(naming.id)]]] do
      {:ok, preview} =
        Importer.validate(yaml, ctx.prod.id, [leave_out_api_definitions: ["Shop"]] ++ opts)

      refute Enum.any?(preview.errors, &(&1 =~ missing)), inspect(preview.errors)
    end

    {:ok, _here} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.prod.id,
          name: "Shop",
          namespace: "shop",
          document: %{"openapi" => "3.1.0", "info" => %{"title" => "Shop", "version" => "1"}}
        },
        authorize?: false,
        tenant: ctx.prod.id
      )

    {:ok, preview} = Importer.validate(yaml, ctx.prod.id, leave_out_api_definitions: ["Shop"])
    refute Enum.any?(preview.errors, &(&1 =~ missing))
  end

  test "schemas left out whole fail the pipelines that are written, not ones left out too",
       ctx do
    schema!(ctx.dev, "orders/Order", %{"type" => "object"})
    validating_pipeline!(ctx.dev, ctx.dev_user, "orders/Order")
    {_release, yaml} = export!(ctx)

    {:ok, preview} = Importer.validate(yaml, ctx.prod.id, include_schemas: false)
    refute preview.valid

    # A test admin's import: nothing but the tests is written.
    {:ok, preview} =
      Importer.validate(yaml, ctx.prod.id,
        include_pipelines: false,
        include_schemas: false,
        include_api_definitions: false
      )

    assert preview.valid, inspect(preview.errors)
  end

  test "a reference with a version brings the definition that holds its namespace", ctx do
    schema!(ctx.dev, "shop/Order", %{"type" => "object"})
    definition!(ctx)
    validating_pipeline!(ctx.dev, ctx.dev_user, "shop/Order@^1.0")
    {_release, yaml} = export!(ctx)

    assert names(file(yaml)["api_definitions"]) == ["Shop"]
    assert names(file(yaml)["schemas"]) == ["shop/Order"]

    assert {:ok, results} = import!(yaml, ctx)
    assert results.pipelines.failed == 0, inspect(results.pipelines.errors)
  end

  test "a frozen test's schema crosses with the release", ctx do
    schema!(ctx.dev, "orders/Order", %{"type" => "object"})
    schema!(ctx.dev, "misc/Other", %{"type" => "string"})

    pipeline =
      pipeline!(ctx.dev, ctx.dev_user, %{
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]}
      })

    PipelineTest
    |> Ash.Changeset.for_create(:create, %{
      pipeline_id: pipeline.id,
      name: "Answers an order",
      input: %{"method" => "GET", "url" => "http://orders.example.com/o", "headers" => %{}},
      expectations: %{
        "combinator" => "and",
        "assertions" => [
          %{
            "type" => "response_body",
            "operator" => "json_schema",
            "schema" => %{"$ref" => "registry:orders/Order"}
          }
        ]
      }
    })
    |> Ash.Changeset.force_change_attribute(:tenant_id, ctx.dev.id)
    |> Ash.create!(tenant: ctx.dev.id, authorize?: false)

    {_release, yaml} = export!(ctx)
    assert names(file(yaml)["schemas"]) == ["orders/Order"]

    assert {:ok, results} = import!(yaml, ctx)
    assert results.pipelines.failed == 0, inspect(results.pipelines.errors)
    assert is_integer(results.release)
    assert Map.has_key?(stored(Schema, ctx.prod), "orders/Order")
  end

  test "a release made before pinning carries the stored rows", ctx do
    schema!(ctx.dev, "orders/Order", %{"type" => "object"})
    validating_pipeline!(ctx.dev, ctx.dev_user, "orders/Order")
    {release, _yaml} = export!(ctx)

    Repo.update_all(
      from(r in PipelineRelease, where: r.id == type(^release.id, Ecto.UUID)),
      set: [pinned_schemas: nil, pinned_definitions: nil]
    )

    release = Ash.get!(PipelineRelease, release.id, authorize?: false, tenant: ctx.dev.id)
    assert release.pinned_schemas == nil

    assert names(file(yaml(release))["schemas"]) == ["orders/Order"]
  end

  test "a definition's releases cross as far as the release saw them", ctx do
    schema!(ctx.dev, "shop/Order", %{"type" => "object"})
    definition = definition!(ctx)

    pipeline!(ctx.dev, ctx.dev_user, %{
      "plugin" => "validate_api",
      "settings" => %{"api_definition" => "Shop", "api_definition_version" => "^1.0"}
    })

    {release, _yaml} = export!(ctx)

    {:ok, definition} =
      ApiDefinition.update(definition, %{description: "Later"},
        authorize?: false,
        tenant: ctx.dev.id
      )

    {:ok, _later} = Versions.release(ctx.dev.id, definition.id, "1.1.0", actor: ctx.dev_user)

    assert [%{"releases" => [%{"version" => "1.0.0"}]}] = file(yaml(release))["api_definitions"]
  end

  test "a schema made again under a pinned name does not stand in for the pinned one", ctx do
    order = schema!(ctx.dev, "orders/Order", %{"type" => "object"})
    validating_pipeline!(ctx.dev, ctx.dev_user, "orders/Order")
    {release, _yaml} = export!(ctx)

    # The same name and revision on another row, kept after the release.
    Repo.query!(
      """
      INSERT INTO pipeline_schemas_versions
        (id, version_source_id, tenant_id, version_action_type, version_action_name,
         version_inserted_at, version_updated_at, changes)
      SELECT gen_random_uuid(), gen_random_uuid(), tenant_id, version_action_type,
             version_action_name, now() + interval '1 hour', now() + interval '1 hour',
             jsonb_set(jsonb_set(changes, '{body}', '{"type": "array"}'), '{source}', '"type: array"')
      FROM pipeline_schemas_versions WHERE version_source_id = $1
      """,
      [Ecto.UUID.dump!(order.id)]
    )

    assert [%{"source" => "type: object\n"}] = file(yaml(release))["schemas"]
  end

  test "a pinned revision that cannot be read fails the export", ctx do
    order = schema!(ctx.dev, "orders/Order", %{"type" => "object"})
    validating_pipeline!(ctx.dev, ctx.dev_user, "orders/Order")
    {:ok, release} = Releases.create(ctx.dev.id, ctx.dev_user, name: "Orders")

    Repo.query!("DELETE FROM pipeline_schemas_versions WHERE version_source_id = $1", [
      Ecto.UUID.dump!(order.id)
    ])

    assert {:error, {:schemas_unreadable, ["orders/Order"]}} =
             Exporter.export_release(release, :unmasked)
  end

  describe "API versions" do
    setup ctx do
      schema!(ctx.dev, "shop/Order", %{"type" => "object"})
      definition = definition!(ctx)
      {:ok, _two} = Versions.release(ctx.dev.id, definition.id, "2.0.0", actor: ctx.dev_user)

      {:ok, definition} =
        ApiDefinition.make_active(definition, "1.0.0", authorize?: false, tenant: ctx.dev.id)

      # The step names the API and no version: it follows the recorded one.
      pipeline!(ctx.dev, ctx.dev_user, %{
        "plugin" => "validate_api",
        "settings" => %{"api_definition" => "Shop"}
      })

      %{definition: definition}
    end

    defp prod_release(ctx, number) do
      {:ok, releases} = Releases.list(ctx.prod.id, ctx.prod_user)
      Enum.find(releases, &(&1.number == number))
    end

    defp with_api_versions(yaml, fun),
      do: yaml |> file() |> fun.() |> Exporter.to_yaml()

    test "the file carries them by name and the imported release records them", ctx do
      {release, yaml} = export!(ctx)
      assert release.api_versions == %{ctx.definition.id => "1.0.0"}

      assert file(yaml)["api_versions"] == [%{"api_definition" => "Shop", "version" => "1.0.0"}]
      # The definitions carry no Active version: the import must not move
      # the target's.
      assert [%{"name" => "Shop"} = shop_doc] = file(yaml)["api_definitions"]
      refute Map.has_key?(shop_doc, "active_version")

      {:ok, preview} = Importer.validate(yaml, ctx.prod.id, actor: ctx.prod_user)

      assert preview.release_api_versions == [
               %{api_definition: "Shop", version: "1.0.0", available: true}
             ]

      assert {:ok, results} = import!(yaml, ctx)
      assert is_integer(results.release), inspect(results[:release_error])

      shop = stored(ApiDefinition, ctx.prod)["Shop"]
      assert shop.active_version == nil
      assert prod_release(ctx, results.release).api_versions == %{shop.id => "1.0.0"}
    end

    test "the imported release records the file's versions, not the Active ones here", ctx do
      {_release, yaml} = export!(ctx)
      assert {:ok, %{release: first}} = import!(yaml, ctx)
      assert is_integer(first)

      shop = stored(ApiDefinition, ctx.prod)["Shop"]

      {:ok, shop} =
        ApiDefinition.make_active(shop, "2.0.0", authorize?: false, tenant: ctx.prod.id)

      assert {:ok, results} = import!(yaml, ctx)
      assert is_integer(results.release), inspect(results[:release_error])
      assert prod_release(ctx, results.release).api_versions == %{shop.id => "1.0.0"}
      assert stored(ApiDefinition, ctx.prod)["Shop"].active_version == "2.0.0"
    end

    test "a version the target has no release of is left out, and the release refused", ctx do
      {_release, yaml} = export!(ctx)

      yaml =
        with_api_versions(yaml, fn doc ->
          Map.put(doc, "api_versions", [%{"api_definition" => "Shop", "version" => "9.9.9"}])
        end)

      {:ok, preview} = Importer.validate(yaml, ctx.prod.id, actor: ctx.prod_user)

      assert preview.release_api_versions == [
               %{api_definition: "Shop", version: "9.9.9", available: false}
             ]

      assert Enum.any?(preview.warnings, &(&1 =~ "Shop at 9.9.9"))

      assert {:ok, results} = import!(yaml, ctx)
      refute results[:release]
      assert results.release_error =~ "Shop"
    end
  end
end
