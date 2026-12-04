defmodule Alternera.Plugin.Provisional.JsonSchemaTest do
  @moduledoc """
  `Plugin.Provisional.JsonSchema`, the JSON Schema checks shared by Validate
  JSON and the `json_schema` test assertions: the dialect `$schema` names,
  errors that never show a value, and the compiled-schema cache.
  """
  # async: false — the cache is the application's shared `:pipelines_cache`
  # table, and the bound test fills and empties it.
  use ExUnit.Case, async: false

  alias Alternera.Plugin.Provisional.JsonSchema

  defp cached_schemas do
    :ets.match(:pipelines_cache, {{:plugin_cache, "json_schema", :_}, :"$1", :_}) |> length()
  end

  defp messages(schema, value) do
    assert {:error, errors} = JsonSchema.validate(schema, value)
    Enum.map(errors, &"#{&1.path}: #{&1.message}")
  end

  describe "dialects" do
    test "no $schema is draft 7: an array under items is a tuple" do
      schema = %{"items" => [%{"type" => "string"}]}

      assert JsonSchema.check(schema) == :ok
      assert messages(schema, [1]) == ["$[0]: type must be string"]
      assert :ok = JsonSchema.validate(schema, ["a", 1])
    end

    test "2020-12 reads its own keywords and refuses the draft 7 array form" do
      uri = "https://json-schema.org/draft/2020-12/schema"
      schema = %{"$schema" => uri, "prefixItems" => [%{"type" => "string"}]}

      assert messages(schema, [1]) == ["$[0]: type must be string"]

      assert {:error, reason} =
               JsonSchema.check(%{"$schema" => uri, "items" => [%{"type" => "string"}]})

      assert reason =~ "#/items is not a schema"
    end

    test "2019-09 is read as 2020-12" do
      schema = %{
        "$schema" => "https://json-schema.org/draft/2019-09/schema",
        "dependentRequired" => %{"a" => ["b"]}
      }

      assert messages(schema, %{"a" => 1}) == ["$: missing b (required with a)"]
    end

    test "draft 7 by any spelling of its URI" do
      for uri <- [
            "http://json-schema.org/draft-07/schema#",
            "https://json-schema.org/draft-07/schema",
            "http://json-schema.org/draft-07/schema/"
          ] do
        assert messages(%{"$schema" => uri, "type" => "string"}, 1) == ["$: type must be string"]
      end
    end

    test "draft 4 keeps its boolean exclusiveMinimum" do
      schema = %{
        "$schema" => "http://json-schema.org/draft-04/schema#",
        "minimum" => 5,
        "exclusiveMinimum" => true
      }

      assert {:error, [_ | _]} = JsonSchema.validate(schema, 5)
      assert :ok = JsonSchema.validate(schema, 6)
    end

    test "an embedded resource's 2019-09 $schema is read as 2020-12; data keeps its own" do
      uri = "https://json-schema.org/draft/2019-09/schema"

      schema = %{
        "$schema" => uri,
        "$defs" => %{
          "name" => %{"$id" => "https://example.com/name", "$schema" => uri, "type" => "string"}
        },
        "properties" => %{
          "name" => %{"$ref" => "https://example.com/name"},
          "meta" => %{"const" => %{"$schema" => uri}}
        }
      }

      assert JsonSchema.check(schema) == :ok
      assert messages(schema, %{"name" => 1}) == ["$.name: type must be string"]
      assert :ok = JsonSchema.validate(schema, %{"meta" => %{"$schema" => uri}})
    end

    test "draft 6 is read" do
      schema = %{"$schema" => "http://json-schema.org/draft-06/schema#", "type" => "string"}
      assert messages(schema, 1) == ["$: type must be string"]
    end

    test "an unknown $schema is refused" do
      assert {:error, reason} = JsonSchema.check(%{"$schema" => "http://example.com/s"})
      assert reason =~ "unknown $schema"
    end
  end

  describe "a schema that does not build" do
    test "run/2 answers why, validate/2 raises, and nothing is cached" do
      schema = %{"type" => "nope", "title" => "never cached"}
      before = cached_schemas()

      assert {:invalid_schema, reason} = JsonSchema.run(schema, 1)
      assert reason =~ "is not a type"

      assert_raise ArgumentError, ~r/the schema is not valid/, fn ->
        JsonSchema.validate(schema, 1)
      end

      assert cached_schemas() == before
    end

    test "run/2 checks a schema that builds" do
      assert :ok = JsonSchema.run(%{"type" => "string"}, "a")
      assert {:error, [%{path: "$"}]} = JsonSchema.run(%{"type" => "string"}, 1)
    end
  end

  describe "refused schemas" do
    test "a remote $ref is refused, never fetched" do
      assert Application.get_env(:xema, :loader) in [nil, Xema.NoLoader]

      assert {:error, reason} =
               JsonSchema.check(%{"$ref" => "http://169.254.169.254/schema.json"})

      assert reason =~ "$ref"
    end

    test "a $ref to a definition that is not there" do
      assert {:error, reason} = JsonSchema.check(%{"$ref" => "#/definitions/nope"})
      assert reason =~ "#/definitions/nope"
    end

    test "a type that does not exist and a pattern that does not compile" do
      assert {:error, reason} = JsonSchema.check(%{"type" => "nope"})
      assert reason =~ "\"nope\" is not a type"

      assert {:error, reason} = JsonSchema.check(%{"pattern" => "("})
      assert reason =~ "invalid pattern"
    end

    test "$ref inside the schema resolves" do
      schema = %{
        "definitions" => %{"name" => %{"type" => "string"}},
        "properties" => %{"a" => %{"$ref" => "#/definitions/name"}}
      }

      assert messages(schema, %{"a" => 1}) == ["$.a: type must be string"]
    end
  end

  describe "formats" do
    test "a known format is asserted" do
      assert messages(%{"format" => "email"}, "nope") == ["$: is not a valid email"]
      assert messages(%{"format" => "date-time"}, "nope") == ["$: is not a valid date-time"]
      assert :ok = JsonSchema.validate(%{"format" => "email"}, "a@example.com")
    end

    test "an unknown format is ignored, not refused" do
      assert JsonSchema.check(%{"format" => "int64"}) == :ok
      assert :ok = JsonSchema.validate(%{"format" => "int64"}, "anything")
    end
  end

  describe "patterns" do
    # As docs/validate.md says: a pattern is read as JavaScript reads one.
    test "\\d and \\w match ASCII only; \\p{Nd} and \\p{L} match other scripts" do
      assert messages(%{"pattern" => "^\\d+$"}, "٤٢") == ["$: does not match ^\\d+$"]
      assert messages(%{"pattern" => "^\\w+$"}, "café") == ["$: does not match ^\\w+$"]
      assert :ok = JsonSchema.validate(%{"pattern" => "^\\d+$"}, "42")
      assert :ok = JsonSchema.validate(%{"pattern" => "^\\p{Nd}+$"}, "٤٢")
      assert :ok = JsonSchema.validate(%{"pattern" => "^\\p{L}+$"}, "café")
    end
  end

  describe "errors" do
    test "every keyword names where and what, never the value" do
      secret = "secret-value"

      cases = [
        {%{"type" => "integer"}, secret, "$: type must be integer"},
        {%{"required" => ["a", "b"]}, %{"x" => secret}, "$: missing a, b"},
        {%{"enum" => ["a"]}, secret, "$: is not one of the allowed values"},
        {%{"const" => "a"}, secret, "$: is not the required value"},
        {%{"pattern" => "^a"}, secret, "$: does not match ^a"},
        {%{"maxLength" => 3}, secret, "$: maxLength 3"},
        {%{"minimum" => 5}, 2, "$: minimum 5"},
        {%{"multipleOf" => 3}, 4, "$: multipleOf 3"},
        {%{"multipleOf" => 0.25}, 0.3, "$: multipleOf 0.25"},
        {%{"minProperties" => 2}, %{"a" => secret}, "$: minProperties 2"},
        {%{"maxItems" => 1}, [secret, secret], "$: maxItems 1"},
        {%{"uniqueItems" => true}, [secret, secret], "$: items must be unique"},
        {%{"not" => %{"type" => "string"}}, secret, "$: matches the schema under not"},
        {%{"anyOf" => [%{"type" => "integer"}, %{"type" => "null"}]}, secret,
         "$: matches none of anyOf"},
        {%{"oneOf" => [%{"type" => "string"}, %{"minLength" => 1}]}, secret,
         "$: matches more than one of oneOf"},
        {%{"contains" => %{"type" => "integer"}}, [secret],
         "$: has too few items matching contains"},
        {%{"dependencies" => %{"a" => ["b"]}}, %{"a" => secret},
         "$: missing b (required with a)"},
        {%{"additionalProperties" => false}, %{"x" => secret}, "$.x: is not allowed"},
        {%{"propertyNames" => %{"maxLength" => 2}}, %{"abc" => secret},
         "$.abc: name does not match propertyNames"}
      ]

      for {schema, value, expected} <- cases do
        got = messages(schema, value)
        assert got == [expected], "#{inspect(schema)}: #{inspect(got)}"
        refute Enum.any?(got, &String.contains?(&1, secret))
      end
    end

    test "allOf and then report their members' failures" do
      all_of = %{
        "allOf" => [%{"required" => ["a"]}, %{"properties" => %{"b" => %{"type" => "string"}}}]
      }

      assert messages(all_of, %{"b" => 1}) == ["$: missing a", "$.b: type must be string"]

      if_then = %{"if" => %{"required" => ["a"]}, "then" => %{"required" => ["b"]}}
      assert messages(if_then, %{"a" => 1}) == ["$: missing b"]
    end

    test "a member or branch that fails in several places reports each" do
      member = %{
        "required" => ["a"],
        "properties" => %{"b" => %{"type" => "string"}, "c" => %{"type" => "string"}}
      }

      expected = ["$: missing a", "$.b: type must be string", "$.c: type must be string"]

      assert messages(%{"allOf" => [member]}, %{"b" => 1, "c" => 2}) == expected

      if_then = %{"if" => %{"required" => ["x"]}, "then" => member}
      assert messages(if_then, %{"x" => 1, "b" => 1, "c" => 2}) == expected

      if_else = %{"if" => %{"required" => ["x"]}, "else" => member}
      assert messages(if_else, %{"b" => 1, "c" => 2}) == expected
    end

    test "nested members are named by their path" do
      schema = %{
        "type" => "object",
        "required" => ["texts"],
        "properties" => %{"texts" => %{"type" => "array", "items" => %{"type" => "string"}}}
      }

      assert messages(schema, %{"texts" => ["ok", 1, 2]}) == [
               "$.texts[1]: type must be string",
               "$.texts[2]: type must be string"
             ]
    end

    test "a member the body names is shown as * when long or with a control character" do
      schema = %{"type" => "object", "additionalProperties" => %{"type" => "string"}}
      long = String.duplicate("k", 200)

      assert {:error, errors} =
               JsonSchema.validate(schema, %{long => 1, "bad\nname" => 2, "ok" => 3})

      paths = Enum.map(errors, & &1.path)
      assert "$.ok" in paths
      assert Enum.count(paths, &(&1 == "$.*")) == 2
      refute Enum.any?(paths, &String.contains?(&1, long))
    end

    test "drafts 4 and 6 keep the same rules" do
      schema = %{
        "$schema" => "http://json-schema.org/draft-04/schema#",
        "properties" => %{"a" => %{"type" => "integer"}}
      }

      assert messages(schema, %{"a" => "secret-value"}) == ["$.a: type must be integer"]
    end
  end

  test "summary shows the first errors and how many were left out" do
    errors = for n <- 1..12, do: %{path: "$[#{n}]", message: "type must be string"}

    assert JsonSchema.summary(Enum.take(errors, 2)) ==
             "$[1]: type must be string; $[2]: type must be string"

    assert JsonSchema.summary(errors) =~ ~r/\$\[10\]: type must be string \(and 2 more\)$/
    assert JsonSchema.summary(errors, 1) == "$[1]: type must be string (and 11 more)"
  end

  describe "cache" do
    test "two schemas are each checked against their own build" do
      strict = %{"type" => "object", "required" => ["a"]}
      loose = %{"type" => "object"}

      assert :ok = JsonSchema.validate(loose, %{})
      assert {:error, [_ | _]} = JsonSchema.validate(strict, %{})
      assert :ok = JsonSchema.validate(loose, %{})
      assert :ok = JsonSchema.validate(strict, %{"a" => 1})
    end

    test "the cache holds at most 512 schemas" do
      for n <- 1..600 do
        assert :ok = JsonSchema.validate(%{"type" => "object", "title" => "s#{n}"}, %{})
      end

      assert cached_schemas() <= 512
      assert cached_schemas() > 0
    end
  end
end
