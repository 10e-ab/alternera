defmodule AlterneraProxy.Plugin.Provisional.JsonSchemaDocTest do
  @moduledoc """
  `JsonSchema.validate_doc/2`: a body checked through its document, piece
  by piece, answers as `validate/2` of the decoded body does, errors and
  their order included, and falls back to `:whole` where it cannot split.
  """
  # async: false — the compiled schemas go into the application's shared
  # `:pipelines_cache` table, which JsonSchemaTest's bound test empties.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias AlterneraProxy.Plugin.JsonDoc
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @walks [[], [small_piece_bytes: 0]]

  defp both(schema, text, tmp_dir) do
    whole = JsonSchema.validate(schema, Jason.decode!(text))
    {:ok, inline} = JsonDoc.open(text)

    path = Path.join(tmp_dir, "body-#{System.unique_integer([:positive])}.json")
    File.write!(path, text)
    {:ok, filed} = JsonDoc.open({:file, path, byte_size(text)})

    # As small pieces are checked (whole), and walked down to every value.
    for doc <- [inline, filed], opts <- @walks do
      assert JsonSchema.validate_doc(schema, doc, opts) == whole
    end

    whole
  end

  @item %{
    "type" => "object",
    "required" => ["id", "name"],
    "properties" => %{
      "id" => %{"type" => "integer", "minimum" => 1},
      "name" => %{"type" => "string", "maxLength" => 5},
      "tags" => %{"type" => "array", "items" => %{"type" => "string"}, "maxItems" => 2},
      "gone" => false
    },
    "additionalProperties" => false
  }

  @schema %{
    "type" => "object",
    "required" => ["items"],
    "properties" => %{
      "items" => %{"type" => "array", "items" => @item, "minItems" => 1, "maxItems" => 3},
      "meta" => %{"type" => "object", "additionalProperties" => %{"type" => "number"}}
    }
  }

  describe "the same answer as the decode" do
    @describetag :tmp_dir

    test "a valid body", %{tmp_dir: dir} do
      text = ~s({"items": [{"id": 1, "name": "a", "tags": ["x"]}], "meta": {"n": 2}})
      assert both(@schema, text, dir) == :ok
    end

    test "errors at every level", %{tmp_dir: dir} do
      text = """
      {"items": [
        {"id": 0, "name": "toolong", "tags": ["x", 1, "z"], "extra": true},
        {"name": 3, "gone": 1},
        {"id": 2, "name": "b"},
        "not an object"
      ],
       "meta": {"n": "s", "m": 1},
       "meta": {"n": "last wins"}}
      """

      assert {:error, errors} = both(@schema, text, dir)
      paths = Enum.map(errors, & &1.path)
      assert "$.items[0].extra" in paths
      assert "$.items[1].gone" in paths
      assert "$.items[3]" in paths
      assert "$.meta.n" in paths
      refute "$.meta.m" in paths
    end

    test "the root's own keywords", %{tmp_dir: dir} do
      assert {:error, _} = both(@schema, ~s({"meta": {}}), dir)
      assert {:error, _} = both(@schema, ~s({"items": []}), dir)
      assert {:error, _} = both(%{"type" => "array", "maxItems" => 1}, ~s([1, 2]), dir)
      assert {:error, _} = both(%{"type" => "array", "maxItems" => 1.0}, ~s([1, 2]), dir)
      assert {:error, _} = both(%{"minItems" => 3.0, "maxItems" => 5}, ~s([1, 2]), dir)
      assert {:error, _} = both(%{"type" => "array"}, ~s({"a": 1}), dir)

      assert {:error, _} =
               both(%{"type" => "object", "properties" => %{"a" => %{}}}, ~s([1]), dir)
    end

    test "names, counts and dependencies", %{tmp_dir: dir} do
      schema = %{
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "type" => "object",
        "propertyNames" => %{"maxLength" => 3},
        "minProperties" => 3,
        "dependentRequired" => %{"a" => ["b"]}
      }

      assert {:error, errors} = both(schema, ~s({"a": 1, "long": 2}), dir)
      assert length(errors) >= 3
    end

    test "references into the root's definitions", %{tmp_dir: dir} do
      schema = %{
        "$defs" => %{"pos" => %{"type" => "integer", "minimum" => 0}},
        "type" => "array",
        "items" => %{"$ref" => "#/$defs/pos"}
      }

      assert {:error, [%{path: "$[1]"}]} = both(schema, ~s([1, -1, 2]), dir)
    end

    test "references by the $id of a definition, as the registry and OpenAPI embed them",
         %{tmp_dir: dir} do
      schema = %{
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "$defs" => %{
          "openapi:Item" => %{
            "$id" => "openapi:Item",
            "type" => "object",
            "required" => ["id"]
          }
        },
        "type" => "array",
        "items" => %{"$ref" => "openapi:Item"}
      }

      {:ok, doc} = JsonDoc.open(~s([{"id": 1}, {}]))
      refute JsonSchema.validate_doc(schema, doc) == :whole
      assert {:error, [%{path: "$[1]"}]} = both(schema, ~s([{"id": 1}, {}]), dir)
    end

    test "a keyword it does not split is checked on the piece", %{tmp_dir: dir} do
      schema = %{
        "type" => "array",
        "items" => %{"anyOf" => [%{"type" => "string"}, %{"enum" => [1, 2]}]}
      }

      assert {:error, [%{path: "$[2]"}]} = both(schema, ~s(["a", 1, 3]), dir)
    end
  end

  describe "generated schemas and values" do
    @describetag :tmp_dir

    property "answer as the decode", %{tmp_dir: dir} do
      check all(schema <- schema_gen(2), is_map(schema), value <- value_gen(), max_runs: 500) do
        text = Jason.encode!(value, pretty: true)
        whole = JsonSchema.validate(schema, value)
        {:ok, doc} = JsonDoc.open(text)
        path = Path.join(dir, "gen.json")
        File.write!(path, text)
        {:ok, filed} = JsonDoc.open({:file, path, byte_size(text)})

        for doc <- [doc, filed], opts <- @walks do
          case JsonSchema.validate_doc(schema, doc, opts) do
            :whole -> :ok
            split -> assert split == whole, "schema #{inspect(schema)} on #{text}"
          end
        end
      end
    end
  end

  defp value_gen do
    leaf = one_of([integer(-3..3), boolean(), constant(nil), member_of(["a", "bb", "cccccc"])])

    tree(leaf, fn child ->
      one_of([
        list_of(child, max_length: 4),
        small_map(~w(a b c long_name), child)
      ])
    end)
  end

  defp small_map(keys, gen),
    do: list_of(tuple({member_of(keys), gen}), max_length: 3) |> map(&Map.new/1)

  defp schema_gen(0), do: leaf_schema_gen()

  defp schema_gen(depth) do
    sub = schema_gen(depth - 1)

    one_of([
      leaf_schema_gen(),
      constant(true),
      constant(false),
      fixed_map(%{
        "type" => member_of(["object", "array", ["object", "null"]]),
        "properties" => small_map(~w(a b c), sub),
        "additionalProperties" => one_of([constant(true), constant(false), sub]),
        "required" => list_of(member_of(~w(a b c)), max_length: 2) |> map(&Enum.uniq/1),
        "maxProperties" => integer(0..3)
      }),
      fixed_map(%{"items" => sub, "minItems" => integer(0..3), "maxItems" => integer(1..4)}),
      fixed_map(%{"type" => constant("array"), "items" => sub}),
      fixed_map(%{"propertyNames" => fixed_map(%{"maxLength" => integer(1..4)})}),
      fixed_map(%{"anyOf" => list_of(sub, min_length: 1, max_length: 2)})
    ])
  end

  defp leaf_schema_gen do
    one_of([
      fixed_map(%{"type" => member_of(~w(integer string boolean null object array))}),
      fixed_map(%{"minimum" => integer(-2..2)}),
      fixed_map(%{"maxLength" => integer(0..3)}),
      fixed_map(%{"enum" => list_of(integer(-3..3), max_length: 3)}),
      constant(%{})
    ])
  end

  describe "the whole body" do
    test "for a schema it cannot split at the root" do
      {:ok, doc} = JsonDoc.open(~s([1, 1]))
      assert JsonSchema.validate_doc(%{"uniqueItems" => true}, doc) == :whole
      assert JsonSchema.validate_doc(%{"contains" => %{"const" => 2}}, doc) == :whole
      assert JsonSchema.validate_doc(%{"x-vendor" => true}, doc) == :whole
    end

    test "for a piece that does not split and is over the piece limit" do
      {:ok, doc} = JsonDoc.open(~s({"a": ["xxxxxxxxxx"], "b": 1}))
      schema = %{"type" => "object", "properties" => %{"a" => %{"uniqueItems" => true}}}

      assert JsonSchema.validate_doc(schema, doc, max_piece_bytes: 8) == :whole
      assert JsonSchema.validate_doc(schema, doc, max_piece_bytes: 64) == :ok
    end

    test "never for a piece the walk can take, whatever the small-piece size" do
      record = ~s({"id": 1, "name": "#{String.duplicate("n", 80)}"})
      {:ok, doc} = JsonDoc.open("[" <> Enum.join(List.duplicate(record, 3), ",") <> "]")

      schema = %{
        "type" => "array",
        "items" => %{"type" => "object", "properties" => %{"id" => %{"type" => "integer"}}}
      }

      assert JsonSchema.validate_doc(schema, doc, max_piece_bytes: 64) == :ok
    end

    test "for a scalar body, a reference outside the definitions and drafts 4 and 6" do
      {:ok, scalar} = JsonDoc.open("1")
      assert JsonSchema.validate_doc(%{"type" => "integer"}, scalar) == :whole

      {:ok, doc} = JsonDoc.open(~s({"a": {"b": 1}}))

      recursive = %{"type" => "object", "additionalProperties" => %{"$ref" => "#"}}
      assert JsonSchema.validate_doc(recursive, doc) == :whole

      draft4 = %{"$schema" => "http://json-schema.org/draft-04/schema#", "type" => "object"}
      assert JsonSchema.validate_doc(draft4, doc) == :whole
    end
  end
end
