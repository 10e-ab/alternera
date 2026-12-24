defmodule Alternera.ExportImport.ApiDefinitionImportTest do
  @moduledoc """
  A tenant's API definitions travel in an archive (format version 14):
  under `api_definitions/`, a reverse site by its name; an import writes
  them after the schemas they refer to, matches them by name (created,
  Unchanged, updated, skipped under Create only), finds a reverse site by
  its name here and refuses one this tenant has not got. An older
  document carries none.
  """
  use Alternera.DataCase, async: true

  alias Alternera.ExportImport.{Archive, Exporter, Importer}
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitionRelease
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.Schema
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers

  @order %{"type" => "object", "required" => ["id"]}

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)

    {:ok, _schema} =
      Schema.create(%{tenant_id: source.id, name: "shop/Order", body: @order},
        authorize?: false,
        tenant: source.id
      )

    %{source: source, target: target}
  end

  defp document(version \\ "1") do
    %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Shop", "version" => version},
      "paths" => %{
        "/orders/{id}" => %{
          "get" => %{
            "responses" => %{
              "200" => %{
                "description" => "ok",
                "content" => %{
                  "application/json" => %{"schema" => %{"$ref" => "registry:shop/Order"}}
                }
              }
            }
          }
        }
      }
    }
  end

  defp definition!(tenant, attrs \\ %{}) do
    {:ok, definition} =
      %{
        tenant_id: tenant.id,
        name: "Shop",
        namespace: "shop",
        hosts: ["shop.example.com"],
        document: document()
      }
      |> Map.merge(attrs)
      |> ApiDefinition.create(authorize?: false, tenant: tenant.id)

    definition
  end

  defp list(model, tenant) do
    {:ok, rows} = model.list_for_tenant(tenant.id, authorize?: false, tenant: tenant.id)
    Map.new(rows, &{&1.name, &1})
  end

  defp export!(tenant) do
    {:ok, zip} =
      Archive.create_archive([], [], tenant,
        include_settings: false,
        schemas: Map.values(list(Schema, tenant)),
        api_definitions: Map.values(list(ApiDefinition, tenant))
      )

    zip
  end

  defp import!(zip, ctx, mode) do
    {:ok, results} = Importer.apply_import(zip, ctx.target.id, mode)
    results
  end

  test "the archive carries each definition under api_definitions/", ctx do
    definition!(ctx.source, %{description: "The shop", labels: %{"area" => "shop"}})
    {:ok, contents} = ctx.source |> export!() |> Archive.extract_archive()

    assert [doc] = contents.api_definitions
    assert doc["resource_type"] == "api_definition"
    assert doc["name"] == "Shop"
    assert doc["namespace"] == "shop"
    assert doc["hosts"] == ["shop.example.com"]
    assert YamlElixir.read_from_string!(doc["source"]) == document()
    assert doc["labels"] == %{"area" => "shop"}
    refute Map.has_key?(doc, "revision")
    refute Map.has_key?(doc, "reverse_site")
    assert contents.meta["resource_counts"]["api_definitions"] == 1
    assert contents.meta["format_version"] == 29
  end

  test "a round trip writes the schema first, then is unchanged, then updates", ctx do
    definition!(ctx.source)
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.api_definitions == %{create: 1, update: 0, skip: 0}

    results = import!(zip, ctx, :create_only)
    assert results.schemas.created == 1
    assert %{created: 1, failed: 0} = results.api_definitions
    assert %{"Shop" => %{revision: 1}} = list(ApiDefinition, ctx.target)

    assert %{unchanged: 1, created: 0} = import!(zip, ctx, :update_existing).api_definitions

    {:ok, _changed} =
      ApiDefinition
      |> list(ctx.source)
      |> Map.fetch!("Shop")
      |> ApiDefinition.update(%{document: document("2")},
        authorize?: false,
        tenant: ctx.source.id
      )

    zip = export!(ctx.source)
    assert %{skipped: 1} = import!(zip, ctx, :create_only).api_definitions
    assert %{updated: 1} = import!(zip, ctx, :update_existing).api_definitions
    assert %{"Shop" => %{revision: 2}} = list(ApiDefinition, ctx.target)
  end

  describe "who holds a scope" do
    defp holders(clients),
      do: %{"orders:read" => %{"groups" => ["ops"], "clients" => Enum.map(clients, & &1.id)}}

    defp client(tenant, name), do: TestHelpers.create_client(tenant, %{display_name: name})

    test "the export names the clients beside their ids", ctx do
      billing = client(ctx.source, "billing-service")
      definition!(ctx.source, %{access_check: true, scope_holders: holders([billing])})

      {:ok, %{api_definitions: [doc]}} = ctx.source |> export!() |> Archive.extract_archive()

      assert doc["scope_holders"] == holders([billing])
      assert doc["scope_holder_client_names"] == %{billing.id => "billing-service"}
    end

    test "an import names the target's client of that name, then is unchanged", ctx do
      billing = client(ctx.source, "billing-service")
      here = client(ctx.target, "billing-service")
      definition!(ctx.source, %{access_check: true, scope_holders: holders([billing])})
      zip = export!(ctx.source)

      {:ok, preview} = Importer.validate(zip, ctx.target.id)
      assert preview.valid, inspect(preview.errors)
      refute Enum.any?(preview.warnings, &(&1 =~ "holds the scope"))

      assert %{created: 1} = import!(zip, ctx, :create_only).api_definitions
      assert %{"Shop" => shop} = list(ApiDefinition, ctx.target)
      assert shop.access_check
      assert shop.scope_holders == holders([here])

      assert %{unchanged: 1} = import!(zip, ctx, :update_existing).api_definitions
    end

    test "a client the target has none of is left out, with a warning", ctx do
      billing = client(ctx.source, "billing-service")
      only_there = client(ctx.source, "only-there")
      here = client(ctx.target, "billing-service")

      definition!(ctx.source, %{
        access_check: true,
        scope_holders: holders([billing, only_there])
      })

      zip = export!(ctx.source)

      {:ok, preview} = Importer.validate(zip, ctx.target.id)
      assert preview.valid, inspect(preview.errors)

      assert [warning] = Enum.filter(preview.warnings, &(&1 =~ "holds the scope"))
      assert warning =~ "only-there"
      assert warning =~ "orders:read"

      assert %{created: 1} = import!(zip, ctx, :create_only).api_definitions
      assert %{"Shop" => shop} = list(ApiDefinition, ctx.target)
      # The group travels as its name; the unknown client is gone, not
      # kept as an id that names nobody here.
      assert shop.scope_holders == holders([here])
    end

    test "the export names no client of another tenant, and none for who may not read them",
         ctx do
      billing = client(ctx.source, "billing-service")
      elsewhere = client(ctx.target, "another tenant's client")

      definition!(ctx.source, %{
        access_check: true,
        scope_holders: holders([billing, elsewhere])
      })

      {:ok, %{api_definitions: [doc]}} = ctx.source |> export!() |> Archive.extract_archive()
      assert doc["scope_holder_client_names"] == %{billing.id => "billing-service"}

      # `clients: false`: the ids as the definition holds them, no name.
      {:ok, zip} =
        Archive.create_archive([], [], ctx.source,
          include_settings: false,
          api_definitions: Map.values(list(ApiDefinition, ctx.source)),
          clients: false
        )

      {:ok, %{api_definitions: [doc]}} = Archive.extract_archive(zip)
      assert doc["scope_holders"] == holders([billing, elsewhere])
      refute Map.has_key?(doc, "scope_holder_client_names")
    end

    test "a client the same file brings counts as found in the preview", ctx do
      billing = client(ctx.source, "billing-service")
      definition!(ctx.source, %{access_check: true, scope_holders: holders([billing])})

      {:ok, zip} =
        Archive.create_archive([], [], ctx.source,
          include_settings: false,
          schemas: Map.values(list(Schema, ctx.source)),
          api_definitions: Map.values(list(ApiDefinition, ctx.source)),
          tenant_resources: %{clients: [%{"display_name" => "billing-service"}]}
        )

      {:ok, preview} = Importer.validate(zip, ctx.target.id)
      assert preview.valid, inspect(preview.errors)
      refute Enum.any?(preview.warnings, &(&1 =~ "holds the scope")), inspect(preview.warnings)

      # Left out of the import, the client is not there to find.
      {:ok, preview} = Importer.validate(zip, ctx.target.id, include_clients: false)
      assert Enum.any?(preview.warnings, &(&1 =~ "holds the scope"))

      # Apply writes the client first and the definition names it.
      assert %{created: 1} = import!(zip, ctx, :create_only).api_definitions
      assert %{"Shop" => shop} = list(ApiDefinition, ctx.target)

      [here] =
        Alternera.Accounts.Client
        |> Ash.read!(authorize?: false)
        |> Enum.filter(&(&1.tenant_id == ctx.target.id))

      assert shop.scope_holders == holders([here])
    end

    test "who may not read clients is not told which of the file's are here", ctx do
      billing = client(ctx.source, "billing-service")
      only_there = client(ctx.source, "only-there")
      client(ctx.target, "billing-service")

      definition!(ctx.source, %{
        access_check: true,
        scope_holders: holders([billing, only_there])
      })

      zip = export!(ctx.source)
      viewer = TestHelpers.create_user(%{})
      TestHelpers.create_membership(viewer, ctx.target, "log_viewer")
      viewer = TestHelpers.with_api_key(viewer, :log_viewer)

      {:ok, preview} = Importer.validate(zip, ctx.target.id, actor: viewer)
      refute Enum.any?(preview.warnings, &(&1 =~ "only-there"))
      refute Enum.any?(preview.warnings, &(&1 =~ "billing-service"))
      assert [line] = Enum.filter(preview.warnings, &(&1 =~ "hold its scopes"))
      assert line =~ "API definition Shop"
    end

    test "a file without the names keeps an id the tenant has and drops another", ctx do
      billing = client(ctx.source, "billing-service")
      definition!(ctx.source, %{access_check: true, scope_holders: holders([billing])})
      {:ok, %{api_definitions: [doc]}} = ctx.source |> export!() |> Archive.extract_archive()
      doc = Map.delete(doc, "scope_holder_client_names")

      # The same tenant: the id is its client's.
      source_ctx = %{target: ctx.source}
      yaml = Exporter.to_yaml(doc)
      assert %{unchanged: 1} = import!(yaml, source_ctx, :update_existing).api_definitions

      # Another tenant, which has the schema but no client of that id.
      {:ok, _schema} =
        Schema.create(%{tenant_id: ctx.target.id, name: "shop/Order", body: @order},
          authorize?: false,
          tenant: ctx.target.id
        )

      assert %{created: 1} = import!(yaml, ctx, :create_only).api_definitions
      assert %{"Shop" => shop} = list(ApiDefinition, ctx.target)
      assert shop.scope_holders == %{"orders:read" => %{"groups" => ["ops"], "clients" => []}}
    end
  end

  test "a base path travels, and a changed one updates", ctx do
    definition = definition!(ctx.source, %{base_path: "/v1"})
    {:ok, contents} = ctx.source |> export!() |> Archive.extract_archive()
    assert [%{"base_path" => "/v1"}] = contents.api_definitions

    assert %{created: 1} = import!(export!(ctx.source), ctx, :create_only).api_definitions
    assert %{"Shop" => %{base_path: "/v1"}} = list(ApiDefinition, ctx.target)

    {:ok, _moved} =
      ApiDefinition.update(definition, %{base_path: "/v2"},
        authorize?: false,
        tenant: ctx.source.id
      )

    assert %{updated: 1} = import!(export!(ctx.source), ctx, :update_existing).api_definitions
    assert %{"Shop" => %{base_path: "/v2"}} = list(ApiDefinition, ctx.target)

    # Written without one, the definition has none.
    {:ok, _cleared} =
      ApiDefinition.update(definition, %{base_path: nil},
        authorize?: false,
        tenant: ctx.source.id
      )

    {:ok, contents} = ctx.source |> export!() |> Archive.extract_archive()
    refute Map.has_key?(hd(contents.api_definitions), "base_path")
    assert %{updated: 1} = import!(export!(ctx.source), ctx, :update_existing).api_definitions
    assert %{"Shop" => %{base_path: nil}} = list(ApiDefinition, ctx.target)
  end

  test "the texts travel as written, comments included", ctx do
    source = """
    # The shop's API
    openapi: 3.1.0
    info: {title: Shop, version: '1'}   # flow style kept
    paths: {}
    """

    definition!(ctx.source, %{source: source})
    import!(export!(ctx.source), ctx, :create_only)

    assert %{"Shop" => %{source: ^source}} = list(ApiDefinition, ctx.target)

    assert list(Schema, ctx.target)["shop/Order"].source ==
             list(Schema, ctx.source)["shop/Order"].source
  end

  test "a reference to a schema neither side has is refused in the preview", ctx do
    definition!(ctx.source)

    {:ok, zip} =
      Archive.create_archive([], [], ctx.source,
        include_settings: false,
        api_definitions: Map.values(list(ApiDefinition, ctx.source))
      )

    {:ok, preview} = Importer.validate(zip, ctx.target.id)
    refute preview.valid
    assert Enum.any?(preview.errors, &(&1 =~ "refers to the schema shop/Order"))
  end

  test "a reference under a response named default is refused in the preview too", ctx do
    error = %{"$ref" => "registry:shop/Error"}

    document =
      put_in(
        document(),
        ["paths", "/orders/{id}", "get", "responses", "default"],
        %{"description" => "error", "content" => %{"application/json" => %{"schema" => error}}}
      )

    {:ok, _schema} =
      Schema.create(%{tenant_id: ctx.source.id, name: "shop/Error", body: %{}},
        authorize?: false,
        tenant: ctx.source.id
      )

    definition!(ctx.source, %{document: document})

    {:ok, zip} =
      Archive.create_archive([], [], ctx.source,
        include_settings: false,
        schemas: [list(Schema, ctx.source)["shop/Order"]],
        api_definitions: Map.values(list(ApiDefinition, ctx.source))
      )

    {:ok, preview} = Importer.validate(zip, ctx.target.id)
    refute preview.valid
    assert Enum.any?(preview.errors, &(&1 =~ "refers to the schema shop/Error"))
    refute Enum.any?(preview.errors, &(&1 =~ "shop/Order"))
  end

  test "a reverse site is written by name and found by name; a missing one is refused", ctx do
    {:ok, zip} =
      Archive.create_archive([], [], ctx.source, include_settings: false)

    {:ok, entries} = :zip.unzip(zip, [:memory])

    doc =
      Exporter.to_yaml(%{
        "format_version" => 14,
        "resource_type" => "api_definition",
        "name" => "Shop",
        "namespace" => "shop",
        "reverse_site" => "Storefront",
        "document" => %{
          "openapi" => "3.1.0",
          "info" => %{"title" => "Shop", "version" => "1"},
          "paths" => %{}
        }
      })

    {:ok, {_name, zip}} =
      :zip.create(~c"x.zip", [{~c"api_definitions/Shop.yaml", doc} | entries], [:memory])

    {:ok, preview} = Importer.validate(zip, ctx.target.id)
    assert Enum.any?(preview.errors, &(&1 =~ "no reverse site named Storefront"))

    # Listed, refused with its reason, so that it can be left out.
    assert [%{name: "Shop", action: :refused, left_out: false, errors: [reason]}] =
             Enum.filter(preview.changes, &(&1.resource_type == "api_definition"))

    assert reason =~ "no reverse site named Storefront"

    {:ok, preview} = Importer.validate(zip, ctx.target.id, leave_out_api_definitions: ["Shop"])
    assert preview.valid

    assert [%{name: "Shop", action: :refused, left_out: true}] =
             Enum.filter(preview.changes, &(&1.resource_type == "api_definition"))
  end

  test "a version 13 document carries no API definitions", ctx do
    definition!(ctx.source)
    zip = export!(ctx.source)
    {:ok, entries} = :zip.unzip(zip, [:memory])

    entries =
      Enum.map(entries, fn
        {~c"meta.yaml", content} ->
          {~c"meta.yaml", String.replace(content, ~r/format_version: \d+/, "format_version: 13")}

        other ->
          other
      end)

    {:ok, {_name, old}} = :zip.create(~c"old.zip", entries, [:memory])
    {:ok, preview} = Importer.validate(old, ctx.target.id)
    assert preview.summary.api_definitions == %{create: 0, update: 0, skip: 0}
    # The schema's namespace gets a schema library of its own instead.
    refute Map.has_key?(list(ApiDefinition, ctx.target), "Shop")
  end

  test "a definition left out is listed, marked, and not written", ctx do
    definition!(ctx.source)
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, leave_out_api_definitions: ["Shop"])
    assert preview.valid

    assert [%{name: "Shop", key: "Shop", left_out: true}] =
             Enum.filter(preview.changes, &(&1.resource_type == "api_definition"))

    assert [%{name: "shop/Order", left_out: false}] =
             Enum.filter(preview.changes, &(&1.resource_type == "schema"))

    assert preview.summary.api_definitions.create == 0

    {:ok, results} =
      Importer.apply_import(zip, ctx.target.id, :create_only, leave_out_api_definitions: ["Shop"])

    assert results.api_definitions.created == 0
    assert results.schemas.created == 1
    # The schema's namespace gets a schema library of its own instead.
    refute Map.has_key?(list(ApiDefinition, ctx.target), "Shop")
    assert Map.has_key?(list(Schema, ctx.target), "shop/Order")
  end

  test "a schema left out is not written, and what refers to it needs the tenant to have it",
       ctx do
    definition!(ctx.source)
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, leave_out_schemas: ["shop/Order"])
    refute preview.valid
    assert Enum.any?(preview.errors, &(&1 =~ "refers to the schema shop/Order"))

    assert [%{name: "shop/Order", left_out: true}] =
             Enum.filter(preview.changes, &(&1.resource_type == "schema"))

    {:ok, _schema} =
      Schema.create(%{tenant_id: ctx.target.id, name: "shop/Order", body: @order},
        authorize?: false,
        tenant: ctx.target.id
      )

    {:ok, preview} = Importer.validate(zip, ctx.target.id, leave_out_schemas: ["shop/Order"])
    assert preview.valid
    assert preview.summary.api_definitions.create == 1
  end

  test "releases travel with their definition, unless it is refused, and once", ctx do
    definition = definition!(ctx.source)
    {:ok, _release} = Versions.release(ctx.source.id, definition.id, "1.0.0")
    {:ok, entries} = ctx.source |> export!() |> :zip.unzip([:memory])

    # Refusing Shop2 (a reverse site the tenant has not got) leaves Shop,
    # whose name begins its name, alone.
    refused =
      Exporter.to_yaml(%{
        "format_version" => 14,
        "resource_type" => "api_definition",
        "name" => "Shop2",
        "namespace" => "shop2",
        "reverse_site" => "Storefront",
        "document" => %{
          "openapi" => "3.1.0",
          "info" => %{"title" => "Shop2", "version" => "1"},
          "paths" => %{}
        },
        "releases" => []
      })

    {:ok, {_name, zip}} =
      :zip.create(~c"x.zip", [{~c"api_definitions/Shop2.yaml", refused} | entries], [:memory])

    import!(zip, ctx, :create_only)

    shop = list(ApiDefinition, ctx.target)["Shop"]

    {:ok, [release]} =
      ApiDefinitionRelease.list_for_definition(ctx.target.id, shop.id,
        authorize?: false,
        tenant: ctx.target.id
      )

    assert release.version == "1.0.0"
    assert release.imported
    assert Map.keys(release.schemas) == ["shop/Order"]

    # Again: the same release is there, nothing is written or reported.
    results = import!(zip, ctx, :create_or_update)
    refute Enum.any?(results.api_definitions.errors, &(&1 =~ "release"))
  end

  test "the Active version travels and is made active once its release is written", ctx do
    definition = definition!(ctx.source)
    {:ok, _release} = Versions.release(ctx.source.id, definition.id, "1.0.0")
    {:ok, _release} = Versions.release(ctx.source.id, definition.id, "2.0.0")

    {:ok, _definition} =
      ApiDefinition.make_active(definition, "1.0.0", authorize?: false, tenant: ctx.source.id)

    zip = export!(ctx.source)
    {:ok, contents} = Archive.extract_archive(zip)
    assert [%{"active_version" => "1.0.0"}] = contents.api_definitions

    {:ok, preview} = Importer.validate(zip, ctx.target.id)
    assert Enum.any?(preview.warnings, &(&1 =~ "release 1.0.0 becomes its Active version"))

    # A definition new here still has its releases told.
    assert Enum.any?(
             preview.warnings,
             &(&1 =~ "API definition Shop: the file holds releases 2.0.0, 1.0.0; 2 new here")
           )

    results = import!(zip, ctx, :create_only)
    assert results.api_definitions.failed == 0, inspect(results.api_definitions.errors)
    assert list(ApiDefinition, ctx.target)["Shop"].active_version == "1.0.0"
  end

  test "an Active version the definition has no release of here is left, with a warning",
       ctx do
    definition!(ctx.source)
    {:ok, entries} = ctx.source |> export!() |> :zip.unzip([:memory])

    entries =
      Enum.map(entries, fn
        {~c"api_definitions/" ++ _rest = name, yaml} ->
          {:ok, doc} = YamlElixir.read_from_string(yaml)
          {name, doc |> Map.put("active_version", "3.0.0") |> Exporter.to_yaml()}

        entry ->
          entry
      end)

    {:ok, {_name, zip}} = :zip.create(~c"x.zip", entries, [:memory])

    {:ok, preview} = Importer.validate(zip, ctx.target.id)
    assert Enum.any?(preview.warnings, &(&1 =~ "neither the file nor this tenant has"))

    results = import!(zip, ctx, :create_only)
    assert results.api_definitions.created == 1
    assert results.api_definitions.failed == 0
    assert list(ApiDefinition, ctx.target)["Shop"].active_version == nil
  end
end
