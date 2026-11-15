defmodule AlterneraProxy.Pipelines.ApiDefinitions.ImportTest do
  @moduledoc """
  Importing an OpenAPI file into an API definition
  (`ApiDefinitions.Import`): its components.schemas go into the registry
  under the namespace with references rewritten, 3.0 converts to 3.1,
  schemas that refer to each other in a cycle import, a re-import updates
  only what changed and names what the file dropped, and a refusal rolls
  everything back. Also the resource's own save checks and revisions.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.Import
  alias AlterneraProxy.Pipelines.ApiDefinitions.OpenApi
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.TestHelpers

  @v30 """
  openapi: 3.0.3
  info:
    title: Orders
    version: "1.0"
  paths:
    /orders/{id}:
      get:
        operationId: getOrder
        parameters:
          - name: id
            in: path
            required: true
            schema:
              type: string
        responses:
          "200":
            description: An order
            content:
              application/json:
                schema:
                  $ref: "#/components/schemas/Order"
  components:
    schemas:
      Order:
        type: object
        properties:
          id:
            type: string
          note:
            type: string
            nullable: true
          total:
            type: number
            minimum: 0
            exclusiveMinimum: true
            example: 12.5
          lines:
            type: array
            items:
              $ref: "#/components/schemas/Line"
      Line:
        type: object
        properties:
          order:
            $ref: "#/components/schemas/Order"
  """

  setup do
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    {:ok, tenant: tenant, user: user}
  end

  defp import_new(ctx, text, attrs \\ %{}) do
    attrs = Map.merge(%{name: "Orders", namespace: "orders", hosts: ["api.example.com"]}, attrs)
    Import.run(ctx.tenant.id, ctx.user, text, {:new, attrs})
  end

  defp schema(ctx, name),
    do: Schema.get_by_name!(ctx.tenant.id, name, actor: ctx.user, tenant: ctx.tenant.id)

  test "a 3.0 file imports as 3.1 with its schemas in the registry", ctx do
    assert {:ok, result} = import_new(ctx, @v30)
    assert result.version == :v30
    assert result.created == ["orders/Line", "orders/Order"]
    assert result.dropped == []

    definition = result.definition
    assert definition.document["openapi"] == "3.1.0"
    refute Map.has_key?(definition.document, "components")

    ref =
      get_in(definition.document, [
        "paths",
        "/orders/{id}",
        "get",
        "responses",
        "200",
        "content",
        "application/json",
        "schema",
        "$ref"
      ])

    assert ref == "registry:orders/Order"

    order = schema(ctx, "orders/Order")
    assert order.body["properties"]["note"]["type"] == ["string", "null"]
    assert order.body["properties"]["total"]["exclusiveMinimum"] == 0
    refute Map.has_key?(order.body["properties"]["total"], "minimum")
    assert order.body["properties"]["total"]["examples"] == [12.5]
    assert order.body["properties"]["lines"]["items"] == %{"$ref" => "registry:orders/Line"}

    assert schema(ctx, "orders/Line").body["properties"]["order"]["$ref"] ==
             "registry:orders/Order"

    assert definition.revision == 1
    assert definition.schema_revisions == %{"orders/Order" => 1, "orders/Line" => 1}
  end

  test "a re-import updates what changed and names what the file dropped", ctx do
    {:ok, %{definition: definition}} = import_new(ctx, @v30)

    {:ok, _extra} =
      Schema.create(%{tenant_id: ctx.tenant.id, name: "orders/Old", body: %{"type" => "string"}},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    changed = String.replace(@v30, "description: An order", "description: The order")

    changed =
      String.replace(
        changed,
        "    Order:\n      type: object",
        "    Order:\n      type: object\n      description: Changed"
      )

    assert {:ok, result} =
             Import.run(ctx.tenant.id, ctx.user, changed, {:existing, definition})

    assert result.updated == ["orders/Order"]
    assert result.unchanged == ["orders/Line"]
    assert result.created == []
    assert result.dropped == ["orders/Old"]
    assert result.definition.revision == 2
    assert result.definition.schema_revisions["orders/Order"] == 2
    assert schema(ctx, "orders/Old").body == %{"type" => "string"}
  end

  test "a refused schema rolls the whole import back", ctx do
    bad = String.replace(@v30, "    Line:\n      type: object", "    Line:\n      type: nope")
    assert {:error, [message]} = import_new(ctx, bad)
    assert message =~ "Schema orders/Line"

    assert {:ok, []} =
             Schema.list_for_tenant(ctx.tenant.id, actor: ctx.user, tenant: ctx.tenant.id)

    assert {:ok, []} = ApiDefinitions.list(ctx.tenant.id, ctx.user)
  end

  test "a file that is not OpenAPI, or a bad namespace, is refused", ctx do
    assert {:error, [message]} = import_new(ctx, ~s({"swagger": "2.0"}))
    assert message =~ "not OpenAPI 3.0 or 3.1"

    assert {:error, [message]} = import_new(ctx, "[1, 2")
    assert message =~ "neither JSON nor YAML" or message =~ "not an object"

    assert {:error, [message]} = import_new(ctx, @v30, %{namespace: "bad name"})
    assert message =~ "Namespace"
  end

  describe "the resource" do
    defp create_definition(ctx, attrs) do
      %{
        tenant_id: ctx.tenant.id,
        name: "Shop",
        namespace: "shop",
        hosts: ["shop.example.com"],
        document: %{"openapi" => "3.1.0", "info" => %{"title" => "Shop", "version" => "1"}}
      }
      |> Map.merge(attrs)
      |> ApiDefinition.create(actor: ctx.user, tenant: ctx.tenant.id)
    end

    test "checks hosts, the document and its references", ctx do
      assert {:error, error} = create_definition(ctx, %{hosts: []})
      assert Exception.message(error) =~ "name a reverse site or list at least one host"

      assert {:error, error} = create_definition(ctx, %{hosts: ["*"]})
      assert Exception.message(error) =~ "is not a host"

      assert {:error, error} = create_definition(ctx, %{document: %{"openapi" => "3.0.1"}})
      assert Exception.message(error) =~ "OpenAPI 3.0"

      document = %{
        "openapi" => "3.1.0",
        "info" => %{"title" => "Shop", "version" => "1"},
        "paths" => %{
          "/x" => %{"get" => %{"responses" => %{"200" => %{"$ref" => "registry:nope"}}}}
        }
      }

      assert {:error, error} = create_definition(ctx, %{document: document})
      assert Exception.message(error) =~ "do not exist: nope"
    end

    test "a document change takes the next revision, a name change does not", ctx do
      {:ok, definition} =
        create_definition(ctx, %{hosts: ["shop.example.com", "*.shop.example.com"]})

      assert definition.revision == 1

      {:ok, definition} =
        ApiDefinition.update(definition, %{name: "Shop API"},
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      assert definition.revision == 1

      document = put_in(definition.document, ["info", "version"], "2")

      {:ok, definition} =
        ApiDefinition.update(definition, %{document: document},
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      assert definition.revision == 2

      assert {:ok, %{"document" => %{"info" => %{"version" => "1"}}}} =
               ApiDefinitions.revision_snapshot(ctx.tenant.id, definition.id, 1)

      assert {:ok, %{} = pins} = ApiDefinitions.current_revisions(ctx.tenant.id)
      assert pins[definition.id] == 2
    end

    test "a schema a definition refers to cannot be deleted", ctx do
      {:ok, %{definition: _definition}} = import_new(ctx, @v30)
      order = schema(ctx, "orders/Order")
      assert {:error, error} = Schema.destroy(order, actor: ctx.user, tenant: ctx.tenant.id)
      assert Exception.message(error) =~ "API definition Orders"
    end
  end

  describe "merge" do
    test "puts the registry schemas a document reaches back under components" do
      document = %{
        "openapi" => "3.1.0",
        "paths" => %{"/a" => %{"get" => %{"x" => %{"$ref" => "registry:orders/Order"}}}}
      }

      bodies = %{
        "orders/Order" => %{"properties" => %{"c" => %{"$ref" => "registry:common/Money"}}},
        "common/Money" => %{"type" => "number"}
      }

      lookup = &Map.fetch(bodies, &1)
      {merged, missing} = OpenApi.merge(document, "orders", lookup)

      assert missing == []
      assert merged["paths"]["/a"]["get"]["x"]["$ref"] == "#/components/schemas/Order"

      assert merged["components"]["schemas"]["Order"]["properties"]["c"]["$ref"] ==
               "#/components/schemas/common.Money"

      assert merged["components"]["schemas"]["common.Money"] == %{"type" => "number"}
    end
  end
end
