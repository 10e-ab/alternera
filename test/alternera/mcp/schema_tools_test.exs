defmodule Alternera.Mcp.SchemaToolsTest do
  @moduledoc "The MCP tools of the schema registry (`Mcp.SchemaTools`)."

  use Alternera.DataCase, async: true

  alias Alternera.Mcp.SchemaTools
  alias Alternera.Mcp.VersionTools
  alias Alternera.TestHelpers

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
    source = "# an order\ntype: object\nrequired: [id]\n"

    assert {:ok, %{created: true, revision: 1, reference: %{"$ref" => "registry:orders/Order"}}} =
             run(:save_schema, %{name: "orders/Order", source: source}, ctx)

    assert {:ok,
            %{count: 1, schemas: [%{name: "orders/Order", used_by: [], revision: 1} = listed]}} =
             run(:list_schemas, %{}, ctx)

    # A list row holds no text and no reference: the name says how to refer.
    refute Map.has_key?(listed, :source)
    refute Map.has_key?(listed, :reference)

    assert {:ok, %{source: ^source}} = run(:get_schema, %{name: "orders/Order"}, ctx)

    assert {:ok, %{created: false, revision: 2}} =
             run(:save_schema, %{name: "orders/Order", source: "type: array\n"}, ctx)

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

  test "a new schema needs a source, and a bad one is refused with its reason", ctx do
    assert {:error, error} = run(:save_schema, %{name: "shop/Order"}, ctx)
    assert Exception.message(error) =~ "needs a source"

    assert {:error, error} =
             run(:save_schema, %{name: "shop/Order", source: ~s({"type": "nope"})}, ctx)

    assert Exception.message(error) =~ "is not a type"
  end

  test "a delete is refused while another schema refers to it", ctx do
    {:ok, _line} = run(:save_schema, %{name: "shop/Line", source: "type: object\n"}, ctx)

    {:ok, _order} =
      run(
        :save_schema,
        %{name: "shop/Order", source: "items:\n  $ref: registry:shop/Line\n"},
        ctx
      )

    assert {:ok, %{used_by: ["schema shop/Order"]}} = run(:get_schema, %{name: "shop/Line"}, ctx)
    assert {:error, error} = run(:delete_schema, %{name: "shop/Line"}, ctx)
    assert Exception.message(error) =~ "in use by schema shop/Order"
  end

  test "a schema's versions are listed and compared", ctx do
    {:ok, %{id: id}} =
      run(:save_schema, %{name: "shop/Order", source: "type: object\n"}, ctx)

    {:ok, _} = run(:save_schema, %{name: "shop/Order", source: "type: array\n"}, ctx)

    assert {:ok, %{count: 2, versions: [newer, older]}} =
             VersionTools
             |> Ash.ActionInput.for_action(:list_schema_versions, %{schema_id: id},
               actor: ctx.actor,
               tenant: ctx.tenant.id
             )
             |> Ash.run_action()

    assert newer.changes["body"] == %{"type" => "array"}
    assert older.changes["body"] == %{"type" => "object"}

    assert {:ok, %{changed: diff}} =
             VersionTools
             |> Ash.ActionInput.for_action(
               :compare_versions,
               %{version_a_id: older.id, version_b_id: newer.id, resource_type: "schema"},
               actor: ctx.actor,
               tenant: ctx.tenant.id
             )
             |> Ash.run_action()

    assert inspect(diff) =~ "body"
  end

  test "format_yaml formats a text, comments kept, and saves nothing", ctx do
    text = "# an order\ntype:   object\nproperties:\n    id:\n        type: string\n"

    assert {:ok, %{changed: true, text: formatted}} = run(:format_yaml, %{text: text}, ctx)
    assert formatted == "# an order\ntype: object\nproperties:\n  id:\n    type: string\n"

    assert {:ok, %{changed: false, text: ^formatted}} =
             run(:format_yaml, %{text: formatted}, ctx)

    assert {:error, error} = run(:format_yaml, %{text: "a: [1,\n"}, ctx)
    assert inspect(error) =~ "does not read"

    viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)
    assert {:ok, %{text: ^formatted}} = run(:format_yaml, %{text: text}, %{ctx | actor: viewer})
  end

  test "a developer saves and deletes a schema; a log viewer may not", ctx do
    developer = %{ctx | actor: TestHelpers.member_with_key(ctx.tenant, :developer)}
    viewer = %{ctx | actor: TestHelpers.member_with_key(ctx.tenant, :log_viewer)}
    args = %{name: "orders/Order", source: "type: object\n"}

    assert {:error, %Ash.Error.Forbidden{}} = run(:save_schema, args, viewer)
    assert {:ok, %{created: true}} = run(:save_schema, args, developer)
    assert {:error, %Ash.Error.Forbidden{}} = run(:delete_schema, %{name: "orders/Order"}, viewer)
    assert {:ok, %{deleted: true}} = run(:delete_schema, %{name: "orders/Order"}, developer)
  end
end
