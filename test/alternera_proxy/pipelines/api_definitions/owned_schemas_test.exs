defmodule AlterneraProxy.Pipelines.ApiDefinitions.OwnedSchemasTest do
  @moduledoc """
  An API definition owns the registry schemas under its namespace: a new
  schema needs a namespace, a namespace without a definition gets one that
  only holds schemas (no hosts, no operations), an import makes its own,
  a definition's namespace cannot move away from its schemas, and the
  migration gives namespaces stored before this a definition.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Repo
  alias AlterneraProxy.TestHelpers

  @migration "priv/repo/migrations/20261116150000_api_definitions_own_schema_namespaces.exs"

  setup do
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    {:ok, tenant: tenant, user: user, opts: [actor: user, tenant: tenant.id]}
  end

  defp schema(ctx, name),
    do:
      Schema.create(
        %{tenant_id: ctx.tenant.id, name: name, body: %{"type" => "object"}},
        ctx.opts
      )

  defp definitions(ctx) do
    {:ok, definitions} = ApiDefinition.list_for_tenant(ctx.tenant.id, ctx.opts)
    definitions
  end

  test "a schema in a new namespace gets a definition that only holds schemas", ctx do
    assert {:ok, _} = schema(ctx, "common/HealthResponse")
    assert {:ok, _} = schema(ctx, "common/PingResponse")

    assert [definition] = definitions(ctx)
    assert definition.name == "common"
    assert definition.namespace == "common"
    assert definition.hosts == []
    refute ApiDefinitions.operations?(definition.document)

    assert ApiDefinitions.schema_names(ctx.tenant.id, "common") ==
             ["common/HealthResponse", "common/PingResponse"]
  end

  test "a schema without a namespace is refused", ctx do
    assert {:error, error} = schema(ctx, "Order")
    assert Exception.message(error) =~ "needs a namespace"
    assert definitions(ctx) == []
  end

  test "a namespace whose name a definition already has gets '<namespace> schemas'", ctx do
    {:ok, _} = schema(ctx, "orders/Order")
    [orders] = definitions(ctx)
    {:ok, _} = ApiDefinition.update(orders, %{name: "shop"}, ctx.opts)
    {:ok, _} = schema(ctx, "x/Thing")

    {:ok, _} =
      ApiDefinition.update(
        hd(Enum.filter(definitions(ctx), &(&1.namespace == "x"))),
        %{name: "y"},
        ctx.opts
      )

    {:ok, _} = schema(ctx, "shop/Line")

    assert definitions(ctx) |> Enum.find(&(&1.namespace == "shop")) |> Map.fetch!(:name) ==
             "shop schemas"
  end

  test "a definition with operations still needs hosts", ctx do
    assert {:error, error} =
             ApiDefinition.create(
               %{
                 tenant_id: ctx.tenant.id,
                 name: "Shop",
                 namespace: "shop",
                 document: %{
                   "openapi" => "3.1.0",
                   "info" => %{"title" => "Shop", "version" => "1"},
                   "paths" => %{"/x" => %{"get" => %{"responses" => %{}}}}
                 }
               },
               ctx.opts
             )

    assert Exception.message(error) =~ "at least one host"
  end

  test "a namespace cannot change while schemas are under it", ctx do
    {:ok, _} = schema(ctx, "orders/Order")
    [orders] = definitions(ctx)

    assert {:error, error} = ApiDefinition.update(orders, %{namespace: "shop"}, ctx.opts)
    assert Exception.message(error) =~ "orders/Order"
  end

  @orders_api %{
    name: "Orders API",
    namespace: "orders",
    hosts: ["shop.example.com"],
    document: %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Orders", "version" => "1"},
      "paths" => %{"/orders" => %{"get" => %{"responses" => %{}}}}
    }
  }

  test "an API in a library's namespace becomes that library, keeping its id", ctx do
    {:ok, _} = schema(ctx, "orders/Order")
    [library] = definitions(ctx)

    {:ok, api} = ApiDefinition.create(Map.put(@orders_api, :tenant_id, ctx.tenant.id), ctx.opts)

    assert api.id == library.id
    assert api.name == "Orders API"
    assert api.hosts == ["shop.example.com"]
    # The description made for the first schema is not the API's.
    assert api.description == nil
    assert api.revision > library.revision
    assert [_one] = definitions(ctx)
  end

  test "a library the user described keeps its description when adopted", ctx do
    {:ok, library} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "orders",
          namespace: "orders",
          description: "Order shapes",
          document: ApiDefinitions.schemas_document("orders")
        },
        ctx.opts
      )

    {:ok, api} = ApiDefinition.create(Map.put(@orders_api, :tenant_id, ctx.tenant.id), ctx.opts)
    assert api.id == library.id
    assert api.description == "Order shapes"
  end

  test "a second library or an API's namespace is refused, not adopted", ctx do
    {:ok, _} = schema(ctx, "orders/Order")
    {:ok, api} = ApiDefinition.create(Map.put(@orders_api, :tenant_id, ctx.tenant.id), ctx.opts)

    # Another API in the namespace: an API is never adopted.
    assert {:error, _taken} =
             ApiDefinition.create(
               %{@orders_api | name: "Other"} |> Map.put(:tenant_id, ctx.tenant.id),
               ctx.opts
             )

    {:ok, _} = schema(ctx, "common/Error")

    # Another library in a library's namespace.
    assert {:error, _taken} =
             ApiDefinition.create(
               %{
                 tenant_id: ctx.tenant.id,
                 name: "Common two",
                 namespace: "common",
                 document: ApiDefinitions.schemas_document("common")
               },
               ctx.opts
             )

    assert Enum.map(definitions(ctx), & &1.id) |> Enum.member?(api.id)
  end

  test "deleting a definition deletes its schemas, unless used elsewhere", ctx do
    {:ok, _order} = schema(ctx, "orders/Order")

    {:ok, line} =
      Schema.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "orders/Line",
          body: %{"items" => %{"$ref" => "registry:orders/Order"}}
        },
        ctx.opts
      )

    {:ok, api} = ApiDefinition.create(Map.put(@orders_api, :tenant_id, ctx.tenant.id), ctx.opts)

    # A schema elsewhere refers to one of them: refused, naming it.
    {:ok, user_of} =
      Schema.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "billing/Invoice",
          body: %{"items" => %{"$ref" => "registry:orders/Line"}}
        },
        ctx.opts
      )

    assert {:error, error} = Ash.destroy(api, ctx.opts)
    assert Exception.message(error) =~ "orders/Line is in use by"
    assert Exception.message(error) =~ "billing/Invoice"

    # Only uses inside the definition left (orders/Line refers to
    # orders/Order): both go with it.
    :ok = Ash.destroy(user_of, ctx.opts)
    assert :ok = Ash.destroy(api, ctx.opts)

    assert ApiDefinitions.schema_names(ctx.tenant.id, "orders") == []
    refute Enum.any?(definitions(ctx), &(&1.namespace == "orders"))
    assert line.name == "orders/Line"
  end

  test "the first schemas of a new namespace saved at once make one library", ctx do
    tasks =
      for name <- ~w(race/A race/B race/C race/D) do
        Task.async(fn -> schema(ctx, name) end)
      end

    assert Enum.all?(Task.await_many(tasks), &match?({:ok, _}, &1))
    assert [%{namespace: "race"}] = definitions(ctx)
  end

  test "an import makes its own definition for its namespace", ctx do
    file = """
    openapi: 3.1.0
    info: {title: Shop, version: "1"}
    paths:
      /orders:
        get:
          responses:
            "200":
              description: ok
              content:
                application/json:
                  schema: {$ref: "#/components/schemas/Order"}
    components:
      schemas:
        Order: {type: object}
    """

    assert {:ok, _result} =
             ApiDefinitions.Import.run(
               ctx.tenant.id,
               ctx.user,
               file,
               {:new, %{name: "Shop", namespace: "shop", hosts: ["shop.example.com"]}}
             )

    assert [%{name: "Shop", namespace: "shop"}] = definitions(ctx)
  end

  test "the migration gives a stored namespace without a definition one", ctx do
    # Rows as they were before the rule: a namespaced schema with no
    # definition, and one without a namespace.
    for name <- ["legacy/Order", "Plain"] do
      Repo.query!(
        "INSERT INTO pipeline_schemas (tenant_id, name, body, source, revision)
         VALUES ($1, $2, '{}'::jsonb, '{}', 1)",
        [Ecto.UUID.dump!(ctx.tenant.id), name]
      )
    end

    # The migration is a script under priv/, not compiled with the app: its
    # module is named at run time, so the compiler does not look for it
    # (CI compiles tests with --warnings-as-errors). It is loaded already
    # when the test run migrated the database.
    migration =
      Module.concat(["AlterneraProxy.Repo.Migrations", "ApiDefinitionsOwnSchemaNamespaces"])

    unless Code.ensure_loaded?(migration), do: Code.require_file(@migration)

    Repo.query!(migration.up_sql())

    assert [definition] = definitions(ctx)
    assert definition.namespace == "legacy"
    assert definition.hosts == []
    assert definition.revision == 1
    assert ApiDefinitions.revision_snapshot(ctx.tenant.id, definition.id, 1) |> elem(0) == :ok

    # Run again: nothing more.
    Repo.query!(migration.up_sql())
    assert length(definitions(ctx)) == 1
  end
end
