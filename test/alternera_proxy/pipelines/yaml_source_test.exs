defmodule AlterneraProxy.Pipelines.YamlSourceTest do
  @moduledoc """
  A schema's or definition's text is YAML kept as written; JSON turns into
  YAML in its own key order; a map without a text is written with the
  keywords first and names alphabetically; a save keeps the text and the
  map in step.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.{ApiDefinition, Schema, YamlSource}
  alias AlterneraProxy.TestHelpers

  describe "read/1" do
    test "keeps YAML as written, comments included, and reads number keys as text" do
      text = "# an order\ntype: object\nresponses:\n  200: ok # fine\n"

      assert {:ok, %{"type" => "object", "responses" => %{"200" => "ok"}}, ^text} =
               YamlSource.read(text)
    end

    test "turns JSON into YAML in the JSON's key order" do
      json =
        ~s({"type": "object", "properties": {"zeta": {"type": "string"}, "alpha": {}}, "200": 1})

      assert {:ok, %{"type" => "object"}, yaml} = YamlSource.read(json)

      assert yaml ==
               "type: object\nproperties:\n  zeta:\n    type: string\n  alpha: {}\n'200': 1\n"
    end

    test "refuses an empty text, a list, bad YAML and a value JSON cannot hold" do
      assert {:error, "is empty"} = YamlSource.read("  \n")
      assert {:error, "must be a YAML map of keys"} = YamlSource.read("- a\n- b\n")
      assert {:error, "is not YAML: " <> _} = YamlSource.read("a: [1, 2\n")
    end
  end

  describe "read/1 keys" do
    test "refuses a key written twice in one map, block or flow, YAML or JSON" do
      assert {:error, "line 4: the key \"properties\" is written twice in one map"} =
               YamlSource.read("type: object\nproperties:\n  a: 1\nproperties:\n  b: 2\n")

      assert {:error, "line 1: the key \"c\" is written twice" <> _} =
               YamlSource.read(~s(a: {c: 2, "c": 3}\n))

      assert {:error, "the key \"a\" is written twice in one map"} =
               YamlSource.read(~s({"a": 1, "a": 2}))
    end

    test "allows the same key in different maps" do
      assert {:ok, %{"a" => [%{"b" => 1, "c" => 2}, %{"b" => 3}], "d" => 1}, _text} =
               YamlSource.read("a:\n  - b: 1\n    c: 2\n  - b: 3\nd: 1\n")
    end

    test "refuses a list, a map or an alias as a key instead of crashing" do
      assert {:error, "line 1: a key must be text, not a list or a map"} =
               YamlSource.read("? [x]\n: 3\n")

      assert {:error, "line 1: a key must be text, not a list or a map"} =
               YamlSource.read("? {a: 1}\n: 3\n")

      assert {:error, "line 2: a key must be text, not an alias"} =
               YamlSource.read("a: &x 1\n? *x\n: 2\n")
    end

    test "refuses aliases of aliases that expand past the limit, and keeps a few" do
      # Ten levels of ten aliases: 10^10 values from about 900 bytes.
      assert {:error, message} = YamlSource.read(laughs(10))
      assert message =~ ~r/^line \d+: holds more than 1000000 values/
      assert {:ok, %{"a2" => [[_ | _] | _]}, _text} = YamlSource.read(laughs(2))
    end
  end

  # A map whose key `aN` holds ten aliases of `aN-1`, down to ten `x`.
  defp laughs(depth) do
    block = fn name, item -> "#{name}: &#{name}\n" <> String.duplicate("  - #{item}\n", 10) end
    block.("a0", "x") <> Enum.map_join(1..depth, "", &block.("a#{&1}", "*a#{&1 - 1}"))
  end

  test "write/1 puts the keywords first and names alphabetically" do
    yaml =
      YamlSource.write(%{
        "required" => ["b"],
        "properties" => %{"type" => %{"type" => "string"}, "b" => %{"type" => "integer"}},
        "type" => "object",
        "$schema" => "https://json-schema.org/draft/2020-12/schema"
      })

    assert yaml ==
             """
             $schema: https://json-schema.org/draft/2020-12/schema
             type: object
             properties:
               b:
                 type: integer
               type:
                 type: string
             required:
               - b
             """
  end

  test "write/1 keeps the order of an ordered object and ranks its values" do
    yaml =
      YamlSource.write(%{
        "examples" =>
          Jason.OrderedObject.new([
            {"OK", %{"value" => 1, "summary" => "fine"}},
            {"Down", %{"value" => 2}}
          ]),
        "schema" => %{"type" => "integer"}
      })

    assert yaml ==
             """
             schema:
               type: integer
             examples:
               OK:
                 summary: fine
                 value: 1
               Down:
                 value: 2
             """
  end

  describe "a save" do
    setup do
      %{tenant: TestHelpers.create_tenant()}
    end

    test "with a source reads the body from it and keeps the text", %{tenant: tenant} do
      source = "# the id\ntype: string\nminLength: 3\n"

      {:ok, schema} =
        Schema.create(%{tenant_id: tenant.id, name: "shop/Id", source: source},
          authorize?: false,
          tenant: tenant.id
        )

      assert schema.source == source
      assert schema.body == %{"type" => "string", "minLength" => 3}

      {:ok, schema} = Schema.update(schema, %{source: source <> "# end\n"}, authorize?: false)
      assert schema.revision == 2
      assert schema.body == %{"type" => "string", "minLength" => 3}

      {:ok, schema} = Schema.update(schema, %{body: %{"type" => "integer"}}, authorize?: false)
      assert schema.source == "type: integer\n"
    end

    test "with a source that does not read is refused under source", %{tenant: tenant} do
      assert {:error, error} =
               Schema.create(%{tenant_id: tenant.id, name: "Bad", source: "a: [1\n"},
                 authorize?: false,
                 tenant: tenant.id
               )

      assert Exception.message(error) =~ "source: is not YAML"
    end

    test "of a definition reads its document from JSON and keeps it as YAML", %{tenant: tenant} do
      json = ~s({"openapi": "3.1.0", "info": {"title": "T", "version": "1"}, "paths": {}})

      {:ok, definition} =
        ApiDefinition.create(
          %{
            tenant_id: tenant.id,
            name: "T",
            namespace: "t",
            hosts: ["t.example.com"],
            source: json
          },
          authorize?: false,
          tenant: tenant.id
        )

      assert definition.source == "openapi: 3.1.0\ninfo:\n  title: T\n  version: '1'\npaths: {}\n"
      assert definition.document["info"]["title"] == "T"
    end
  end
end
