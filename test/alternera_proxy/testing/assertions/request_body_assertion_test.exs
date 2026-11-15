defmodule AlterneraProxy.Testing.Assertions.RequestBodyAssertionTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.Assertions.RequestBodyAssertion

  describe "evaluate/3 with equals operator" do
    test "passes when body matches exactly" do
      config = %{"operator" => "equals", "value" => "test body"}
      request = %{body: "test body"}

      assert {:ok, message} = RequestBodyAssertion.evaluate(config, request, %{})
      assert message =~ "matches expected value"
    end

    test "is case-sensitive for exact matching" do
      config = %{"operator" => "equals", "value" => "Test Body"}
      request = %{body: "test body"}

      assert {:error, _reason} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "passes with whitespace in body" do
      config = %{"operator" => "equals", "value" => "test\n  body"}
      request = %{body: "test\n  body"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "passes with JSON when normalize_json is false" do
      json_body = ~s({"name":"John","age":30})
      config = %{"operator" => "equals", "value" => json_body, "normalize_json" => false}
      request = %{body: json_body}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "passes with JSON normalization for equivalent JSON" do
      config = %{
        "operator" => "equals",
        "value" => ~s({"name": "John", "age": 30}),
        "normalize_json" => true
      }

      request = %{body: ~s({"age":30,"name":"John"})}

      assert {:ok, message} = RequestBodyAssertion.evaluate(config, request, %{})
      assert message =~ "normalized"
    end

    test "passes with JSON normalization ignoring whitespace" do
      config = %{
        "operator" => "equals",
        "value" => ~s({"name":"John","age":30}),
        "normalize_json" => true
      }

      request = %{body: "{\n  \"name\": \"John\",\n  \"age\": 30\n}"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "fails when body does not match" do
      config = %{"operator" => "equals", "value" => "expected body"}
      request = %{body: "actual body"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason.reason =~ "does not match"
      assert reason.expected == "expected body"
      assert reason.actual == "actual body"
    end

    test "fails when body is empty" do
      config = %{"operator" => "equals", "value" => "expected"}
      request = %{body: ""}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "not available or empty"
    end

    test "fails when body is nil" do
      config = %{"operator" => "equals", "value" => "expected"}
      request = %{body: nil}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "not available or empty"
    end

    test "fails when value is not provided" do
      config = %{"operator" => "equals"}
      request = %{body: "test"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "value is required"
    end

    test "fails with invalid JSON when normalize_json is true" do
      config = %{
        "operator" => "equals",
        "value" => "not valid json",
        "normalize_json" => true
      }

      request = %{body: "also not json"}

      assert {:error, %{reason: reason}} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "Failed to parse JSON"
    end
  end

  describe "evaluate/3 with is_empty operator" do
    test "passes when there is no body at all" do
      config = %{"operator" => "is_empty"}

      assert {:ok, message} = RequestBodyAssertion.evaluate(config, %{}, %{})
      assert message =~ "empty as expected"
    end

    test "passes for an empty or whitespace-only body" do
      config = %{"operator" => "is_empty"}

      assert {:ok, _} = RequestBodyAssertion.evaluate(config, %{body: ""}, %{})
      assert {:ok, _} = RequestBodyAssertion.evaluate(config, %{body: "   \n"}, %{})
    end

    test "passes for a bare JSON null" do
      config = %{"operator" => "is_empty"}

      assert {:ok, _} = RequestBodyAssertion.evaluate(config, %{body: "null"}, %{})
    end

    test "fails when a payload was sent, and says what it was" do
      config = %{"operator" => "is_empty"}

      assert {:error, reason} =
               RequestBodyAssertion.evaluate(config, %{body: ~s({"a":1})}, %{})

      assert reason =~ "Expected no request body"
      # inspect/1, so the exact bytes are unambiguous in the failure line.
      assert reason =~ ~s(got "{\\"a\\":1}")
    end

    test "truncates a long body in the failure reason" do
      config = %{"operator" => "is_empty"}
      body = String.duplicate("x", 500)

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, %{body: body}, %{})
      assert reason =~ "..."
      assert String.length(reason) < 200
    end

    test "an empty object is a payload, not an empty body" do
      config = %{"operator" => "is_empty"}

      assert {:error, _} = RequestBodyAssertion.evaluate(config, %{body: "{}"}, %{})
    end
  end

  describe "evaluate/3 with not_empty operator" do
    test "passes when a payload is present" do
      config = %{"operator" => "not_empty"}

      assert {:ok, message} = RequestBodyAssertion.evaluate(config, %{body: ~s({"a":1})}, %{})
      assert message =~ "present as expected"
    end

    test "fails when the body is missing, blank or null" do
      config = %{"operator" => "not_empty"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, %{}, %{})
      assert reason =~ "Expected a request body"
      assert {:error, _} = RequestBodyAssertion.evaluate(config, %{body: ""}, %{})
      assert {:error, _} = RequestBodyAssertion.evaluate(config, %{body: "  "}, %{})
      assert {:error, _} = RequestBodyAssertion.evaluate(config, %{body: "null"}, %{})
    end
  end

  describe "evaluate/3 with contains operator" do
    test "passes when body contains substring" do
      config = %{"operator" => "contains", "value" => "test"}
      request = %{body: "this is a test body"}

      assert {:ok, message} = RequestBodyAssertion.evaluate(config, request, %{})
      assert message =~ "contains"
      assert message =~ "test"
    end

    test "is case-sensitive for substring matching" do
      config = %{"operator" => "contains", "value" => "Test"}
      request = %{body: "this is a test body"}

      assert {:error, _reason} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "passes with substring at start" do
      config = %{"operator" => "contains", "value" => "start"}
      request = %{body: "start of the body"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "passes with substring at end" do
      config = %{"operator" => "contains", "value" => "end"}
      request = %{body: "body at the end"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "passes when checking for JSON field" do
      config = %{"operator" => "contains", "value" => ~s("email")}
      request = %{body: ~s({"name":"John","email":"john@example.com"})}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "fails when body does not contain substring" do
      config = %{"operator" => "contains", "value" => "missing"}
      request = %{body: "this is a test body"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason.reason =~ "does not contain"
      assert reason.reason =~ "missing"
      assert reason.actual == "this is a test body"
    end

    test "fails when value is not provided" do
      config = %{"operator" => "contains"}
      request = %{body: "test"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "value is required"
    end

    test "fails when value is not a string" do
      config = %{"operator" => "contains", "value" => 123}
      request = %{body: "test"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "must be a string"
    end
  end

  describe "evaluate/3 with matches operator" do
    test "passes when body matches regex pattern" do
      config = %{"operator" => "matches", "value" => "test.*body"}
      request = %{body: "this is a test body"}

      assert {:ok, message} = RequestBodyAssertion.evaluate(config, request, %{})
      assert message =~ "matches pattern"
    end

    test "passes with complex regex pattern" do
      config = %{"operator" => "matches", "value" => ~s("id":\\s*\\d+)}
      request = %{body: ~s({"id": 123, "name": "John"})}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "passes with email validation pattern" do
      config = %{
        "operator" => "matches",
        "value" => "[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\\.[a-zA-Z]{2,}"
      }

      request = %{body: "Contact: user@example.com"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "fails when body does not match pattern" do
      config = %{"operator" => "matches", "value" => "^exact$"}
      request = %{body: "not exact at all"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason.reason =~ "does not match"
      assert reason.actual == "not exact at all"
    end

    test "fails with invalid regex pattern" do
      config = %{"operator" => "matches", "value" => "[invalid(regex"}
      request = %{body: "test"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "Invalid regex"
    end

    test "fails when value is not provided" do
      config = %{"operator" => "matches"}
      request = %{body: "test"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "value is required"
    end
  end

  describe "evaluate/3 with json_path_equals operator" do
    test "passes when JSONPath value matches expected" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.name",
        "value" => "John"
      }

      request = %{body: ~s({"name":"John","age":30})}

      assert {:ok, message} = RequestBodyAssertion.evaluate(config, request, %{})
      assert message =~ "JSONPath"
      assert message =~ "matches"
    end

    test "passes with nested JSONPath" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.user.role",
        "value" => "admin"
      }

      request = %{body: ~s({"user":{"name":"John","role":"admin"}})}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "passes with array access" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.users[0].name",
        "value" => "John"
      }

      request = %{body: ~s({"users":[{"name":"John"},{"name":"Jane"}]})}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "passes with numeric value" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.age",
        "value" => "30"
      }

      request = %{body: ~s({"name":"John","age":30})}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "fails when JSONPath value does not match" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.name",
        "value" => "Jane"
      }

      request = %{body: ~s({"name":"John","age":30})}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "John"
      assert reason =~ "Jane"
    end

    test "fails when JSONPath does not match any values" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.missing",
        "value" => "value"
      }

      request = %{body: ~s({"name":"John"})}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "did not match any values"
    end

    test "fails when body is not valid JSON" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.name",
        "value" => "John"
      }

      request = %{body: "not json"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "not valid JSON"
    end

    test "fails when path is not provided" do
      config = %{
        "operator" => "json_path_equals",
        "value" => "John"
      }

      request = %{body: ~s({"name":"John"})}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "path is required"
    end

    test "fails when value is not provided" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.name"
      }

      request = %{body: ~s({"name":"John"})}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "value is required"
    end
  end

  describe "evaluate/3 with json_schema operator" do
    test "passes when body matches schema" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "name" => %{"type" => "string"},
            "age" => %{"type" => "number"}
          },
          "required" => ["name"]
        }
      }

      request = %{body: ~s({"name":"John","age":30})}

      assert {:ok, message} = RequestBodyAssertion.evaluate(config, request, %{})
      assert message =~ "validates against JSON Schema"
    end

    test "passes with complex nested schema" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "user" => %{
              "type" => "object",
              "properties" => %{
                "name" => %{"type" => "string"},
                "email" => %{"type" => "string", "format" => "email"}
              },
              "required" => ["name", "email"]
            }
          }
        }
      }

      request = %{body: ~s({"user":{"name":"John","email":"john@example.com"}})}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "passes with array schema" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "array",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "id" => %{"type" => "number"}
            }
          }
        }
      }

      request = %{body: ~s([{"id":1},{"id":2}])}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "fails when body does not match schema" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "age" => %{"type" => "number"}
          },
          "required" => ["age"]
        }
      }

      request = %{body: ~s({"name":"John"})}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "Schema validation failed: $: missing age"
    end

    test "fails when body type does not match schema" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "age" => %{"type" => "number"}
          }
        }
      }

      request = %{body: ~s({"age":"not a number"})}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "Schema validation failed: $.age: type must be number"
      refute reason =~ "not a number"
    end

    test "fails when body is not valid JSON" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{"type" => "object"}
      }

      request = %{body: "not json"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "not valid JSON"
    end

    test "fails when the schema does not build" do
      config = %{"operator" => "json_schema", "schema" => %{"type" => "nope"}}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, %{body: ~s({})}, %{})
      assert reason =~ "the schema is not valid"
    end

    test "fails when schema is not provided" do
      config = %{"operator" => "json_schema"}
      request = %{body: ~s({"name":"John"})}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "schema is required"
    end

    test "fails when schema is not a map" do
      config = %{
        "operator" => "json_schema",
        "schema" => "not a schema"
      }

      request = %{body: ~s({"name":"John"})}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "schema must be a map"
    end
  end

  describe "evaluate/3 with invalid configuration" do
    test "defaults to equals operator when not specified" do
      config = %{"value" => "test"}
      request = %{body: "test"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "fails with unknown operator" do
      config = %{"operator" => "unknown", "value" => "test"}
      request = %{body: "test"}

      assert {:error, reason} = RequestBodyAssertion.evaluate(config, request, %{})
      assert reason =~ "Unknown operator"
    end
  end

  describe "evaluate/3 with the builder's matches_regex spelling" do
    test "behaves as matches" do
      config = %{"operator" => "matches_regex", "value" => ~s("id":\\s*\\d+)}

      assert {:ok, _} =
               RequestBodyAssertion.evaluate(config, %{body: ~s({"id": 123})}, %{})

      assert {:error, _} =
               RequestBodyAssertion.evaluate(config, %{body: ~s({"id": "abc"})}, %{})
    end
  end

  describe "supported_operators/0" do
    test "lists both the builder's spelling and the historical alias" do
      operators = RequestBodyAssertion.supported_operators()
      assert "equals" in operators
      assert "contains" in operators
      assert "matches_regex" in operators
      assert "matches" in operators
      assert "json_path_equals" in operators
      assert "json_schema" in operators
      assert "is_empty" in operators
      assert "not_empty" in operators
      assert length(operators) == 8
    end
  end

  describe "body field detection" do
    test "reads from :body field" do
      config = %{"operator" => "equals", "value" => "test"}
      request = %{body: "test"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "reads from :text_body field" do
      config = %{"operator" => "equals", "value" => "test"}
      request = %{text_body: "test"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "reads from :request_text_body field" do
      config = %{"operator" => "equals", "value" => "test"}
      request = %{request_text_body: "test"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "prioritizes :request_text_body over :text_body" do
      config = %{"operator" => "equals", "value" => "priority"}
      request = %{request_text_body: "priority", text_body: "other"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end
  end

  describe "edge cases" do
    test "handles empty JSON object" do
      config = %{"operator" => "equals", "value" => "{}", "normalize_json" => true}
      request = %{body: "{}"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "handles empty JSON array" do
      config = %{"operator" => "equals", "value" => "[]", "normalize_json" => true}
      request = %{body: "[]"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "handles multiline string body" do
      body = "line1\nline2\nline3"
      config = %{"operator" => "contains", "value" => "line2"}
      request = %{body: body}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end

    test "handles special characters in body" do
      config = %{"operator" => "contains", "value" => "$special.chars"}
      request = %{body: "body with $special.chars included"}

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, request, %{})
    end
  end

  describe "equals with ignore_fields" do
    # The failure that motivated this: an auto-generated request_body assertion
    # comparing whole JSON, where only a server-set timestamp had moved on.
    defp evaluate_body(config, body) do
      RequestBodyAssertion.evaluate(config, %{body: body}, nil)
    end

    @expected ~s({"engineering_revision":"1","created_date":"2026-08-20T10:46:26Z"})
    @actual ~s({"engineering_revision":"1","created_date":"2026-08-20T10:46:51Z"})

    test "normalize_json names the side that is not JSON" do
      config = %{"operator" => "equals", "value" => @expected, "normalize_json" => true}

      assert {:error, %{reason: reason, actual: "not json", expected: @expected}} =
               evaluate_body(config, "not json")

      assert reason == "Failed to parse JSON: the request body is not valid JSON"

      config = %{"operator" => "equals", "value" => "not json", "normalize_json" => true}

      assert {:error, %{reason: reason, actual: @actual, expected: "not json"}} =
               evaluate_body(config, @actual)

      assert reason == "Failed to parse JSON: the expected value is not valid JSON"
    end

    test "the drifting field fails without ignore_fields" do
      config = %{"type" => "request_body", "operator" => "equals", "value" => @expected}

      assert {:error, %{reason: reason}} = evaluate_body(config, @actual)
      assert reason =~ "does not match"
    end

    test "ignoring the drifting field makes it pass" do
      config = %{
        "type" => "request_body",
        "operator" => "equals",
        "value" => @expected,
        "ignore_fields" => "$.created_date"
      }

      assert {:ok, _} = evaluate_body(config, @actual)
    end

    test "ignore_fields alone forces the JSON path without normalize_json" do
      # Key order differs AND the ignored field drifts: proof the comparison
      # went through parse-and-strip rather than a raw string compare.
      config = %{
        "type" => "request_body",
        "operator" => "equals",
        "value" => ~s({"created_date":"2026-08-20T10:46:26Z","engineering_revision":"1"}),
        "ignore_fields" => "$.created_date"
      }

      assert {:ok, _} = evaluate_body(config, @actual)
    end

    test "a real difference still fails while a field is ignored" do
      config = %{
        "type" => "request_body",
        "operator" => "equals",
        "value" => @expected,
        "ignore_fields" => "$.created_date"
      }

      assert {:error, %{reason: _}} =
               evaluate_body(config, ~s({"engineering_revision":"2","created_date":"x"}))
    end

    test "array wildcards strip per element" do
      config = %{
        "type" => "request_body",
        "operator" => "equals",
        "value" => ~s({"items":[{"id":"1","n":"a"},{"id":"2","n":"b"}]}),
        "ignore_fields" => "$.items[*].id"
      }

      assert {:ok, _} =
               evaluate_body(config, ~s({"items":[{"id":"9","n":"a"},{"id":"8","n":"b"}]}))
    end
  end

  describe "an assertion value stored as a decoded term" do
    # The Executions tab's "Update assertion" action used to JSON-decode the
    # accepted body and store the MAP. `Jason.decode/1` on a map raises
    # ArgumentError — not a DecodeError, so no `with`/`case` clause caught it —
    # and the crash took the whole mock evaluation down with it. Tests saved
    # that way are still out there, so the evaluator has to cope.
    test "a map value compares against the request body instead of crashing" do
      config = %{
        "operator" => "equals",
        "normalize_json" => true,
        "value" => %{"referencedObject" => [%{"source" => "3DSpace", "type" => "VPMReference"}]}
      }

      body = ~s({"referencedObject":[{"source":"3DSpace","type":"VPMReference"}]})

      assert {:ok, _message} = RequestBodyAssertion.evaluate(config, %{body: body}, %{})
    end

    test "a map value that does not match reports a normal failure" do
      config = %{
        "operator" => "equals",
        "normalize_json" => true,
        "value" => %{"referencedObject" => [%{"type" => "VPMReference"}]}
      }

      body = ~s({"referencedObject":[{"type":"Drawing"}]})

      assert {:error, %{reason: reason}} =
               RequestBodyAssertion.evaluate(config, %{body: body}, %{})

      assert reason =~ "does not match expected JSON"
    end

    test "a list value is handled the same way" do
      config = %{"operator" => "equals", "normalize_json" => true, "value" => [1, 2, 3]}

      assert {:ok, _} = RequestBodyAssertion.evaluate(config, %{body: "[1,2,3]"}, %{})
    end
  end
end
