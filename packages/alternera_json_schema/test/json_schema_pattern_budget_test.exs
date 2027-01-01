defmodule Alternera.JsonSchemaPatternBudgetTest do
  @moduledoc """
  A draft 4 or 6 schema (read by `JsonXema`, whose matches read a match
  that ran out of backtracking as no match) refuses a value on which one of
  its patterns backtracks too far, instead of letting it pass under `not`
  or past `patternProperties`.
  """
  use ExUnit.Case, async: true

  alias Alternera.JsonSchema

  @draft_04 "http://json-schema.org/draft-04/schema#"
  @draft_06 "http://json-schema.org/draft-06/schema#"

  # Exponential backtracking for `^(a+)+$`: a long run of `a` that ends in
  # a character the pattern cannot match.
  @evil String.duplicate("a", 40) <> "!"

  for draft <- [@draft_04, @draft_06] do
    test "a pattern under not, in #{draft}" do
      schema = %{"$schema" => unquote(draft), "not" => %{"pattern" => "^(a+)+$"}}

      assert {:error, [%{path: "$", message: "backtracks too far to check against ^(a+)+$"}]} =
               JsonSchema.validate(schema, @evil)

      assert :ok = JsonSchema.validate(schema, "hello")
      assert {:error, _errors} = JsonSchema.validate(schema, "aaa")
    end

    test "a member name patternProperties cannot decide, in #{draft}" do
      schema = %{
        "$schema" => unquote(draft),
        "type" => "object",
        "patternProperties" => %{"^(x+)+$" => %{"maxLength" => 1}}
      }

      name = String.duplicate("x", 40) <> "!"

      path = "$." <> name

      assert {:error, [%{path: ^path, message: "backtracks too far" <> _}]} =
               JsonSchema.validate(schema, %{name => "too long"})

      assert :ok = JsonSchema.validate(schema, %{"other" => "too long"})
      assert {:error, _errors} = JsonSchema.validate(schema, %{"xx" => "too long"})
    end

    test "a pattern nested under properties and items, in #{draft}" do
      schema = %{
        "$schema" => unquote(draft),
        "properties" => %{
          "list" => %{"items" => %{"not" => %{"pattern" => "^(a+)+$"}}}
        }
      }

      assert {:error, [%{path: "$.list[1]"}]} =
               JsonSchema.validate(schema, %{"list" => ["ok", @evil]})

      assert :ok = JsonSchema.validate(schema, %{"list" => ["ok", "fine"]})
    end
  end

  test "an ordinary pattern on a long text is decided" do
    schema = %{"$schema" => @draft_04, "pattern" => "^[a-z]+$"}
    assert :ok = JsonSchema.validate(schema, String.duplicate("a", 100_000))
  end
end
