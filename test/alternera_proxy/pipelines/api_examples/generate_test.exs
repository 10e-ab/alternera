defmodule AlterneraProxy.Pipelines.ApiExamples.GenerateTest do
  @moduledoc "Generate examples on a definition (`ApiExamples.Generate`)."

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.ApiDefinitionTools
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.ApiExamples.Generate
  alias AlterneraProxy.TestHelpers

  @document """
  openapi: 3.0.3
  info: {title: Shop, version: "1"}
  paths:
    /orders:
      get:
        responses:
          "200":
            description: ok
            content:
              application/json:
                schema:
                  type: array
                  items: {type: object, required: [id], properties: {id: {type: string}}}
    /orders/{id}:
      get:
        parameters:
          - {name: id, in: path, required: true, schema: {type: string}}
        responses:
          "200": {description: ok}
  """

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    {:ok, _imported} =
      ApiDefinitionTools
      |> Ash.ActionInput.for_action(
        :import_api_definition,
        %{name: "Shop", namespace: "shop", hosts: ["shop.example.com"], text: @document},
        actor: actor,
        tenant: tenant.id
      )
      |> Ash.run_action()

    {:ok, definitions} = ApiDefinitions.list(tenant.id, actor)
    [definition] = Enum.filter(definitions, &(&1.name == "Shop"))

    {:ok, tenant: tenant, actor: actor, definition: definition}
  end

  test "an example is made for each operation with none, the others are left", ctx do
    opts = [actor: ctx.actor, tenant: ctx.tenant.id]

    {:ok, _own} =
      ApiExample.create(
        %{
          tenant_id: ctx.tenant.id,
          api_definition_id: ctx.definition.id,
          operation: "GET /orders/{id}",
          key: "mine",
          source: "responses:\n  - status: '200'\n"
        },
        opts
      )

    {:ok, examples} = ApiExample.for_definition(ctx.definition.id, opts)

    assert {:ok, %{operations: ["GET /orders"], with_examples: 1}} =
             Generate.plan(ctx.definition, examples)

    assert {:ok, %{created: [created], failed: []}} = Generate.run(ctx.definition, opts)
    assert created.operation == "GET /orders"
    assert created.key == Generate.key()

    assert created.body["responses"] == [
             %{
               "status" => "200",
               "mediaType" => "application/json",
               "value" => [%{"id" => "string"}]
             }
           ]

    assert {:ok, %{created: [], failed: []}} = Generate.run(ctx.definition, opts)
  end

  test "a run makes only the confirmed plan's operations", ctx do
    opts = [actor: ctx.actor, tenant: ctx.tenant.id]

    assert {:ok, %{created: [created], failed: []}} =
             Generate.run(ctx.definition, opts ++ [operations: ["GET /orders/{id}", "GET /gone"]])

    assert created.operation == "GET /orders/{id}"
  end

  test "a log viewer cannot generate", ctx do
    viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)

    assert {:ok, %{created: [], failed: [_, _]}} =
             Generate.run(ctx.definition, actor: viewer, tenant: ctx.tenant.id)
  end
end
