defmodule AlterneraProxy.Pipelines.SchemaRegistry.ClosureTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @registry %{
    "orders/Order" => %{
      "type" => "object",
      "required" => ["id"],
      "properties" => %{
        "lines" => %{"type" => "array", "items" => %{"$ref" => "registry:orders/Line"}},
        "parent" => %{"$ref" => "registry:orders/Order"}
      }
    },
    "orders/Line" => %{
      "$schema" => "http://json-schema.org/draft-07/schema#",
      "type" => "object",
      "required" => ["sku"]
    }
  }

  defp lookup(registry \\ @registry), do: &Map.fetch(registry, &1)

  test "a schema with no reference comes back unchanged" do
    schema = %{"type" => "object", "const" => %{"$ref" => "registry:nope"}}
    assert Closure.resolve(schema, lookup()) == {:ok, schema}
  end

  test "references are reached through each other, cycles included" do
    schema = %{"$ref" => "registry:orders/Order"}
    assert {:ok, resolved} = Closure.resolve(schema, lookup())

    assert Map.keys(resolved["definitions"]) |> Enum.sort() ==
             ["registry:orders/Line", "registry:orders/Order"]

    assert {:error, errors} =
             JsonSchema.validate(resolved, %{"id" => 1, "lines" => [%{}], "parent" => %{}})

    assert Enum.map(errors, &"#{&1.path}: #{&1.message}") == [
             "$.lines[0]: missing sku",
             "$.parent: missing id"
           ]
  end

  test "a 2020-12 root embeds under $defs, beside its own" do
    schema = %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$defs" => %{"mine" => %{"type" => "string"}},
      "properties" => %{
        "order" => %{"$ref" => "registry:orders/Order"},
        "name" => %{"$ref" => "#/$defs/mine"}
      }
    }

    assert {:ok, resolved} = Closure.resolve(schema, lookup())
    assert Map.has_key?(resolved["$defs"], "mine")
    assert Map.has_key?(resolved["$defs"], "registry:orders/Order")
    assert {:error, [%{path: "$.order"}]} = JsonSchema.validate(resolved, %{"order" => %{}})
  end

  test "a missing name, a draft 4 root and too many schemas are refused" do
    assert {:error, "no schema named nope in the registry"} =
             Closure.resolve(%{"$ref" => "registry:nope"}, lookup())

    draft_4 = %{
      "$schema" => "http://json-schema.org/draft-04/schema#",
      "$ref" => "registry:orders/Order"
    }

    assert {:error, reason} = Closure.resolve(draft_4, lookup())
    assert reason =~ "draft 4 or 6"

    chain =
      Map.new(0..Closure.max_schemas(), fn n ->
        {"s#{n}", %{"items" => %{"$ref" => "registry:s#{n + 1}"}}}
      end)

    assert {:error, reason} = Closure.resolve(%{"$ref" => "registry:s0"}, lookup(chain))
    assert reason =~ "more than"
  end

  test "references skip data keywords but not a member named like one" do
    schema = %{
      "properties" => %{
        "const" => %{"$ref" => "registry:orders/Line"},
        "x" => %{"enum" => [%{"$ref" => "registry:nope"}]}
      }
    }

    assert Closure.references(schema) == ["orders/Line"]
  end

  test "names" do
    assert Closure.valid_name?("Order")
    assert Closure.valid_name?("orders/v1.Order-x_y")
    refute Closure.valid_name?("orders//Order")
    refute Closure.valid_name?("/Order")
    refute Closure.valid_name?("a b")
    refute Closure.valid_name?("")
  end
end
