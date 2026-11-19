defmodule AlterneraProxy.Mcp.ApiExampleToolsTest do
  @moduledoc "The MCP tools of API examples (`Mcp.ApiExampleTools`)."

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.ApiDefinitionTools
  alias AlterneraProxy.Mcp.ApiExampleTools
  alias AlterneraProxy.TestHelpers

  @document """
  openapi: 3.0.3
  info: {title: Shop, version: "1"}
  paths:
    /orders/{id}:
      get:
        parameters:
          - {name: id, in: path, required: true, schema: {type: string}}
        responses:
          "200":
            description: ok
            content:
              application/json:
                schema:
                  type: object
                  properties:
                    total: {type: integer}
  """

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)
    ctx = %{tenant: tenant, actor: actor}

    {:ok, _imported} =
      run(
        ApiDefinitionTools,
        :import_api_definition,
        %{name: "Shop", namespace: "shop", hosts: ["shop.example.com"], text: @document},
        ctx
      )

    {:ok, ctx}
  end

  defp run(module \\ ApiExampleTools, action, args, ctx) do
    module
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  @scenario """
  summary: An order
  request:
    path: {id: o-1}
  responses:
    - status: "200"
      mediaType: application/json
      value: {total: "nine"}
  """

  test "an example is saved, listed with its misfit, read, changed and deleted", ctx do
    key = %{definition: "Shop", operation: "GET /orders/{id}", key: "an_order"}

    assert {:ok, saved} = run(:save_api_example, Map.put(key, :source, @scenario), ctx)
    assert saved.summary == "An order"
    assert saved.statuses == ["200"]
    assert [_misfit] = saved.misfits

    assert {:ok, %{count: 1, api_examples: [%{key: "an_order"}]}} =
             run(:list_api_examples, %{definition: "Shop"}, ctx)

    assert {:ok, %{count: 0}} =
             run(:list_api_examples, %{definition: "Shop", operation: "GET /other"}, ctx)

    assert {:ok, %{source: @scenario}} = run(:get_api_example, key, ctx)

    assert {:ok, %{examples: %{"GET /orders/{id}" => ["an_order"]}}} =
             run(ApiDefinitionTools, :get_api_definition, %{name: "Shop"}, ctx)

    fitting = String.replace(@scenario, ~s("nine"), "9")
    assert {:ok, changed} = run(:save_api_example, Map.put(key, :source, fitting), ctx)
    refute Map.has_key?(changed, :misfits)

    assert {:ok, %{deleted: %{key: "an_order"}}} = run(:delete_api_example, key, ctx)
    assert {:ok, %{count: 0}} = run(:list_api_examples, %{definition: "Shop"}, ctx)
  end

  test "an example of no operation, or of no definition, is refused", ctx do
    assert {:error, error} =
             run(
               :save_api_example,
               %{definition: "Shop", operation: "GET /nowhere", key: "a", source: @scenario},
               ctx
             )

    assert Exception.message(error) =~ "The example was not saved"

    assert {:error, error} =
             run(:get_api_example, %{definition: "Nope", operation: "GET /x", key: "a"}, ctx)

    assert Exception.message(error) =~ "No API definition named Nope"
  end

  test "a new example's key is one the example tab takes", ctx do
    args = %{definition: "Shop", operation: "GET /orders/{id}", source: @scenario}

    assert {:error, error} = run(:save_api_example, Map.put(args, :key, "open orders/v2"), ctx)
    assert Exception.message(error) =~ "A key is letters, digits"
    assert {:ok, %{count: 0}} = run(:list_api_examples, %{definition: "Shop"}, ctx)
  end

  test "a save on a stale read is refused", ctx do
    key = %{definition: "Shop", operation: "GET /orders/{id}", key: "an_order"}
    assert {:ok, first} = run(:save_api_example, Map.put(key, :source, @scenario), ctx)

    fitting = String.replace(@scenario, ~s("nine"), "9")

    assert {:ok, second} =
             run(
               :save_api_example,
               Map.merge(key, %{source: fitting, expected_updated_at: first.updated_at}),
               ctx
             )

    assert {:error, error} =
             run(
               :save_api_example,
               Map.merge(key, %{source: @scenario, expected_updated_at: first.updated_at}),
               ctx
             )

    assert Exception.message(error) =~ "The example was not saved"
    assert {:ok, %{source: ^fitting}} = run(:get_api_example, key, ctx)
    assert DateTime.compare(second.updated_at, first.updated_at) == :gt
  end

  test "an example made from the schemas fits and is not saved", ctx do
    assert {:ok, %{source: source} = made} =
             run(:generate_api_example, %{definition: "Shop", operation: "GET /orders/{id}"}, ctx)

    refute Map.has_key?(made, :misfits)
    assert source =~ "total: 1"
    assert {:ok, %{count: 0}} = run(:list_api_examples, %{definition: "Shop"}, ctx)

    assert {:error, error} =
             run(:generate_api_example, %{definition: "Shop", operation: "GET /x"}, ctx)

    assert Exception.message(error) =~ "No operation GET /x in Shop"
  end

  test "a log viewer reads examples and cannot save one", ctx do
    viewer = %{ctx | actor: TestHelpers.member_with_key(ctx.tenant, :log_viewer)}

    assert {:ok, %{count: 0}} = run(:list_api_examples, %{definition: "Shop"}, viewer)

    assert {:error, %Ash.Error.Forbidden{}} =
             run(
               :save_api_example,
               %{definition: "Shop", operation: "GET /orders/{id}", key: "a", source: @scenario},
               viewer
             )
  end
end
