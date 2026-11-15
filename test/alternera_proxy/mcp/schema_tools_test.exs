defmodule AlterneraProxy.Mcp.SchemaToolsTest do
  @moduledoc "The MCP tools of the schema registry (`Mcp.SchemaTools`)."

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.SchemaTools
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    {:ok, tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp run(action, args, ctx) do
    SchemaTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  test "a schema is saved, listed, read, changed and deleted", ctx do
    body = %{"type" => "object", "required" => ["id"]}

    assert {:ok, %{created: true, revision: 1, reference: %{"$ref" => "registry:orders/Order"}}} =
             run(:save_schema, %{name: "orders/Order", body: body}, ctx)

    assert {:ok, %{count: 1, schemas: [%{name: "orders/Order", used_by: []}]}} =
             run(:list_schemas, %{}, ctx)

    assert {:ok, %{body: ^body}} = run(:get_schema, %{name: "orders/Order"}, ctx)

    assert {:ok, %{created: false, revision: 2}} =
             run(:save_schema, %{name: "orders/Order", body: %{"type" => "array"}}, ctx)

    assert {:ok, %{created: false, revision: 2, description: "Orders"}} =
             run(:save_schema, %{name: "orders/Order", description: "Orders"}, ctx)

    # Labels change without a revision; a save that leaves them out keeps them.
    assert {:ok, %{revision: 2, labels: %{"area" => "orders"}}} =
             run(:save_schema, %{name: "orders/Order", labels: %{"area" => "orders"}}, ctx)

    assert {:ok, %{labels: %{"area" => "orders"}}} =
             run(:save_schema, %{name: "orders/Order", description: "Orders!"}, ctx)

    assert {:error, error} = run(:save_schema, %{name: "orders/Order", labels: %{"a" => 1}}, ctx)
    assert Exception.message(error) =~ "each label is a key and a value of text"

    assert {:ok, %{deleted: true}} = run(:delete_schema, %{name: "orders/Order"}, ctx)
    assert {:error, error} = run(:get_schema, %{name: "orders/Order"}, ctx)
    assert Exception.message(error) =~ "No schema named"
  end

  test "a new schema needs a body, and a bad one is refused with its reason", ctx do
    assert {:error, error} = run(:save_schema, %{name: "Order"}, ctx)
    assert Exception.message(error) =~ "needs a body"

    assert {:error, error} = run(:save_schema, %{name: "Order", body: %{"type" => "nope"}}, ctx)
    assert Exception.message(error) =~ "is not a type"
  end

  test "a delete is refused while another schema refers to it", ctx do
    {:ok, _line} = run(:save_schema, %{name: "Line", body: %{"type" => "object"}}, ctx)

    {:ok, _order} =
      run(:save_schema, %{name: "Order", body: %{"items" => %{"$ref" => "registry:Line"}}}, ctx)

    assert {:ok, %{used_by: ["schema Order"]}} = run(:get_schema, %{name: "Line"}, ctx)
    assert {:error, error} = run(:delete_schema, %{name: "Line"}, ctx)
    assert Exception.message(error) =~ "in use by schema Order"
  end
end
