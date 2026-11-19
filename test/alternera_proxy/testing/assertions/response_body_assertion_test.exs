defmodule AlterneraProxy.Testing.Assertions.ResponseBodyAssertionTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.Assertions.ResponseBodyAssertion

  describe "evaluate/3 with equals operator (without normalization)" do
    test "passes when body matches exactly" do
      config = %{"operator" => "equals", "value" => "Hello, World!"}
      response = %{response_text_body: "Hello, World!"}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.actual == "Hello, World!"
      assert result.expected == "Hello, World!"
      assert result.passed == true
    end

    test "fails when body does not match" do
      config = %{"operator" => "equals", "value" => "Expected"}
      response = %{response_text_body: "Actual"}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason.reason =~ "does not match"
      assert reason.expected == "Expected"
      assert reason.actual == "Actual"
    end

    test "is case-sensitive" do
      config = %{"operator" => "equals", "value" => "Hello"}
      response = %{response_text_body: "hello"}

      assert {:error, _reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
    end
  end

  describe "evaluate/3 with equals operator (with JSON normalization)" do
    test "passes when JSON content matches despite different formatting" do
      config = %{
        "operator" => "equals",
        "value" => ~s({"user":"john","id":123}),
        "normalize_json" => true
      }

      # Different whitespace and key order, but same content
      response = %{response_text_body: ~s({\n  "id": 123,\n  "user": "john"\n})}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.passed == true
      assert result.normalized == true
    end

    test "passes when JSON arrays match despite different formatting" do
      config = %{
        "operator" => "equals",
        "value" => ~s([1,2,3]),
        "normalize_json" => true
      }

      response = %{response_text_body: ~s([ 1, 2, 3 ])}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.passed == true
    end

    test "fails when JSON content is different" do
      config = %{
        "operator" => "equals",
        "value" => ~s({"user":"john"}),
        "normalize_json" => true
      }

      response = %{response_text_body: ~s({"user":"jane"})}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason.reason =~ "does not match"
      assert reason.expected == ~s({"user":"john"})
      assert reason.actual == ~s({"user":"jane"})
    end

    test "fails when response body is not valid JSON" do
      config = %{
        "operator" => "equals",
        "value" => ~s({"valid":"json"}),
        "normalize_json" => true
      }

      response = %{response_text_body: "not valid json"}

      assert {:error, %{reason: reason, actual: "not valid json"}} =
               ResponseBodyAssertion.evaluate(config, %{}, response)

      assert reason == "Failed to parse JSON: the actual response body is not valid JSON"
    end

    test "a stored scalar expected value is valid JSON" do
      config = %{"operator" => "equals", "value" => 42, "normalize_json" => true}

      assert {:ok, %{passed: true}} =
               ResponseBodyAssertion.evaluate(config, %{}, %{response_text_body: "42"})
    end

    test "fails when expected value is not valid JSON" do
      config = %{
        "operator" => "equals",
        "value" => "not valid json",
        "normalize_json" => true
      }

      response = %{response_text_body: ~s({"valid":"json"})}

      assert {:error, %{reason: reason, expected: "not valid json"}} =
               ResponseBodyAssertion.evaluate(config, %{}, response)

      assert reason == "Failed to parse JSON: the expected value is not valid JSON"
    end
  end

  describe "evaluate/3 with contains operator" do
    test "passes when body contains substring" do
      config = %{"operator" => "contains", "value" => "success"}
      response = %{response_text_body: "The operation was a success"}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.passed == true
      assert result.expected =~ "contains 'success'"
    end

    test "fails when body does not contain substring" do
      config = %{"operator" => "contains", "value" => "error"}
      response = %{response_text_body: "Everything is fine"}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason.reason =~ "does not contain"
      assert reason.reason =~ "error"
      assert reason.actual == "Everything is fine"
    end

    test "is case-sensitive" do
      config = %{"operator" => "contains", "value" => "SUCCESS"}
      response = %{response_text_body: "The operation was a success"}

      assert {:error, _reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
    end

    test "works with special characters" do
      config = %{"operator" => "contains", "value" => "{\"status\":\"ok\"}"}
      response = %{response_text_body: ~s(Response: {"status":"ok"})}

      assert {:ok, _result} = ResponseBodyAssertion.evaluate(config, %{}, response)
    end
  end

  describe "evaluate/3 with not_contains operator" do
    test "passes when the body lacks the substring" do
      config = %{"operator" => "not_contains", "value" => "password"}
      response = %{response_text_body: ~s({"user":"ann"})}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.passed == true
    end

    test "fails when the body holds the substring" do
      config = %{"operator" => "not_contains", "value" => "password"}
      response = %{response_text_body: ~s({"user":"ann","password":"x"})}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason.reason =~ "password"
    end
  end

  describe "evaluate/3 with json_path_equals operator" do
    test "passes when JSONPath extracts matching value" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.user.email",
        "value" => "john@example.com"
      }

      response = %{
        response_text_body: ~s({"user":{"email":"john@example.com","name":"John"}})
      }

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.passed == true
      assert result.actual == "john@example.com"
      assert result.path == "$.user.email"
    end

    test "passes when extracting nested array element" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.users[0].name",
        "value" => "Alice"
      }

      response = %{
        response_text_body: ~s({"users":[{"name":"Alice"},{"name":"Bob"}]})
      }

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.actual == "Alice"
    end

    test "normalizes integer values" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.count",
        "value" => "42"
      }

      response = %{response_text_body: ~s({"count":42})}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.actual == 42
    end

    test "normalizes boolean values" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.active",
        "value" => "true"
      }

      response = %{response_text_body: ~s({"active":true})}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.actual == true
    end

    test "normalizes float values" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.price",
        "value" => "19.99"
      }

      response = %{response_text_body: ~s({"price":19.99})}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.actual == 19.99
    end

    test "fails when JSONPath value does not match" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.status",
        "value" => "active"
      }

      response = %{response_text_body: ~s({"status":"inactive"})}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason.reason =~ "mismatch"
      assert reason.reason =~ "$.status"
      assert reason.expected == "active"
      assert reason.actual == "inactive"
      assert reason.path == "$.status"
    end

    test "fails when JSONPath not found in body" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.missing.field",
        "value" => "anything"
      }

      response = %{response_text_body: ~s({"user":"john"})}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason =~ "not found"
      assert reason =~ "$.missing.field"
    end

    test "fails when response body is not valid JSON" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.user",
        "value" => "john"
      }

      response = %{response_text_body: "not json"}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason =~ "not valid JSON"
    end
  end

  describe "evaluate/3 with missing or invalid data" do
    test "fails when response body is not available" do
      config = %{"operator" => "equals", "value" => "test"}
      response = %{}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason =~ "Response body not available"
    end

    test "fails when response body is nil" do
      config = %{"operator" => "equals", "value" => "test"}
      response = %{response_text_body: nil}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason =~ "Response body not available"
    end

    test "uses binary body if text body is not available" do
      config = %{"operator" => "contains", "value" => "test"}
      response = %{response_binary_body: "test data"}

      assert {:ok, _result} = ResponseBodyAssertion.evaluate(config, %{}, response)
    end

    test "fails with unknown operator" do
      config = %{"operator" => "regex_match", "value" => ".*"}
      response = %{response_text_body: "test"}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason =~ "Unknown operator"
    end
  end

  describe "validate_config/1 for equals operator" do
    test "accepts valid equals configuration" do
      config = %{"operator" => "equals", "value" => "test"}
      assert :ok = ResponseBodyAssertion.validate_config(config)
    end

    test "accepts equals with normalization flag" do
      config = %{
        "operator" => "equals",
        "value" => ~s({"test":"value"}),
        "normalize_json" => true
      }

      assert :ok = ResponseBodyAssertion.validate_config(config)
    end

    test "rejects equals without value" do
      config = %{"operator" => "equals"}
      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "value is required"
    end

    test "rejects equals with non-string value" do
      config = %{"operator" => "equals", "value" => 123}
      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "must be a string"
    end
  end

  describe "validate_config/1 for json_schema operator" do
    test "takes a registry reference, which the caller resolves" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{"type" => "object", "properties" => %{"a" => %{"$ref" => "registry:A"}}}
      }

      assert :ok = ResponseBodyAssertion.validate_config(config)
    end
  end

  describe "evaluate/3 with a registry reference" do
    @referring %{"type" => "object", "properties" => %{"a" => %{"$ref" => "registry:orders/A"}}}

    test "fails, naming the schema, when nothing resolved it, rather than matching anything" do
      config = %{"operator" => "json_schema", "schema" => @referring}

      assert {:error, reason} =
               ResponseBodyAssertion.evaluate(config, %{}, %{response_text_body: ~s({"a":1})})

      assert reason == "Schema error: it names registry:orders/A, which was not read"
    end

    test "fails with the read error the caller left" do
      config = %{
        "operator" => "json_schema",
        "schema" => @referring,
        "schema_error" => "no schema named orders/A in the registry"
      }

      assert {:error, "Schema error: no schema named orders/A in the registry"} =
               ResponseBodyAssertion.evaluate(config, %{}, %{response_text_body: ~s({"a":1})})
    end

    test "runs once the schema is embedded" do
      schema =
        Map.put(@referring, "$defs", %{
          "registry:orders/A" => %{"$id" => "registry:orders/A", "type" => "string"}
        })

      config = %{"operator" => "json_schema", "schema" => schema}

      assert {:ok, _} =
               ResponseBodyAssertion.evaluate(config, %{}, %{response_text_body: ~s({"a":"x"})})

      assert {:error, "Validation failed: " <> _} =
               ResponseBodyAssertion.evaluate(config, %{}, %{response_text_body: ~s({"a":1})})
    end
  end

  describe "validate_config/1 for contains operator" do
    test "accepts valid contains configuration" do
      config = %{"operator" => "contains", "value" => "substring"}
      assert :ok = ResponseBodyAssertion.validate_config(config)
    end

    test "rejects contains without value" do
      config = %{"operator" => "contains"}
      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "value is required"
    end
  end

  describe "validate_config/1 for json_path_equals operator" do
    test "accepts valid json_path_equals configuration" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.user.email",
        "value" => "test@example.com"
      }

      assert :ok = ResponseBodyAssertion.validate_config(config)
    end

    test "rejects json_path_equals without path" do
      config = %{"operator" => "json_path_equals", "value" => "test"}
      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "path is required"
    end

    test "rejects json_path_equals with empty path" do
      config = %{"operator" => "json_path_equals", "path" => "", "value" => "test"}
      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "path is required"
    end

    test "rejects json_path_equals without value" do
      config = %{"operator" => "json_path_equals", "path" => "$.user"}
      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "value is required"
    end

    test "rejects json_path_equals with path not starting with $" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "user.email",
        "value" => "test"
      }

      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "must start with '$'"
    end

    test "rejects json_path_equals with non-string path" do
      config = %{"operator" => "json_path_equals", "path" => 123, "value" => "test"}
      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "must be a string"
    end
  end

  describe "validate_config/1 general validation" do
    test "rejects missing operator" do
      config = %{"value" => "test"}
      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "operator is required"
    end

    test "rejects invalid operator" do
      config = %{"operator" => "unknown", "value" => "test"}
      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "operator must be one of"
    end
  end

  describe "metadata functions" do
    test "supported_operators/0 returns list of operators" do
      operators = ResponseBodyAssertion.supported_operators()
      assert is_list(operators)
      assert "equals" in operators
      assert "contains" in operators
      assert "not_contains" in operators
      assert "json_path_equals" in operators
      assert "json_schema" in operators
      assert length(operators) == 5
    end
  end

  describe "edge cases" do
    test "handles empty body with equals" do
      config = %{"operator" => "equals", "value" => ""}
      response = %{response_text_body: ""}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.passed == true
    end

    test "handles empty string with contains" do
      config = %{"operator" => "contains", "value" => ""}
      response = %{response_text_body: "anything"}

      # Empty string is technically contained in any string
      assert {:ok, _result} = ResponseBodyAssertion.evaluate(config, %{}, response)
    end

    test "handles large JSON bodies with normalization" do
      large_json = ~s({"data":[#{Enum.map_join(1..100, ",", fn i -> ~s({"id":#{i}}) end)}]})
      config = %{"operator" => "equals", "value" => large_json, "normalize_json" => true}
      response = %{response_text_body: large_json}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.passed == true
    end

    test "handles deeply nested JSONPath" do
      config = %{
        "operator" => "json_path_equals",
        "path" => "$.a.b.c.d.e",
        "value" => "deep"
      }

      response = %{response_text_body: ~s({"a":{"b":{"c":{"d":{"e":"deep"}}}}})}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.actual == "deep"
    end
  end

  describe "evaluate/3 with json_schema operator" do
    test "passes when response matches simple object schema" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "user" => %{"type" => "string"},
            "id" => %{"type" => "integer"}
          },
          "required" => ["user", "id"]
        }
      }

      response = %{response_text_body: ~s({"user":"john","id":123})}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.passed == true
      assert result.validated == true
    end

    test "passes when response matches array schema" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "array",
          "items" => %{"type" => "integer"}
        }
      }

      response = %{response_text_body: ~s([1,2,3,4,5])}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.passed == true
    end

    test "passes when response matches nested object schema" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "user" => %{
              "type" => "object",
              "properties" => %{
                "name" => %{"type" => "string"},
                "email" => %{"type" => "string"}
              },
              "required" => ["name", "email"]
            },
            "id" => %{"type" => "integer"}
          },
          "required" => ["user", "id"]
        }
      }

      response = %{
        response_text_body: ~s({"user":{"name":"John","email":"john@example.com"},"id":123})
      }

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.passed == true
    end

    test "fails when required field is missing" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "user" => %{"type" => "string"},
            "id" => %{"type" => "integer"}
          },
          "required" => ["user", "id"]
        }
      }

      response = %{response_text_body: ~s({"user":"john"})}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason =~ "Validation failed"
      assert reason =~ "$: missing id"
    end

    test "fails when field type is wrong" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "user" => %{"type" => "string"},
            "id" => %{"type" => "integer"}
          }
        }
      }

      response = %{response_text_body: ~s({"user":"john","id":"not-a-number"})}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason =~ "Validation failed"
      assert reason =~ "$.id: type must be integer"
      refute reason =~ "not-a-number"
    end

    test "fails, without raising, when the schema is missing or not an object" do
      response = %{response_text_body: ~s({"user":"john"})}

      assert {:error, reason} =
               ResponseBodyAssertion.evaluate(%{"operator" => "json_schema"}, %{}, response)

      assert reason =~ "schema is required"

      assert {:error, reason} =
               ResponseBodyAssertion.evaluate(
                 %{"operator" => "json_schema", "schema" => "type: object"},
                 %{},
                 response
               )

      assert reason =~ "must be a map"
    end

    test "fails when the schema does not build" do
      config = %{"operator" => "json_schema", "schema" => %{"type" => "nope"}}
      response = %{response_text_body: ~s({"user":"john"})}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason =~ "the schema is not valid"
    end

    test "fails when response is not valid JSON" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{"user" => %{"type" => "string"}}
        }
      }

      response = %{response_text_body: "not valid json"}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason =~ "not valid JSON"
    end

    test "passes with additional properties when not restricted" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "user" => %{"type" => "string"}
          },
          "required" => ["user"]
        }
      }

      # Extra field "id" should be allowed by default
      response = %{response_text_body: ~s({"user":"john","id":123})}

      assert {:ok, result} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert result.passed == true
    end

    test "fails with additional properties when restricted" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "user" => %{"type" => "string"}
          },
          "required" => ["user"],
          "additionalProperties" => false
        }
      }

      # Extra field "id" should not be allowed
      response = %{response_text_body: ~s({"user":"john","id":123})}

      assert {:error, reason} = ResponseBodyAssertion.evaluate(config, %{}, response)
      assert reason =~ "Validation failed"
      assert reason =~ "not allowed"
    end
  end

  describe "validate_config/1 with json_schema operator" do
    test "succeeds with valid schema" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{"user" => %{"type" => "string"}}
        }
      }

      assert :ok = ResponseBodyAssertion.validate_config(config)
    end

    test "fails when schema is missing" do
      config = %{"operator" => "json_schema"}

      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "schema is required"
    end

    test "fails when schema is not a map" do
      config = %{
        "operator" => "json_schema",
        "schema" => "not a map"
      }

      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "must be a map"
    end

    test "fails when schema has no type property" do
      config = %{
        "operator" => "json_schema",
        "schema" => %{"properties" => %{}}
      }

      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "must have a 'type' property"
    end

    test "fails when the schema does not build" do
      config = %{"operator" => "json_schema", "schema" => %{"type" => "nope"}}

      assert {:error, reason} = ResponseBodyAssertion.validate_config(config)
      assert reason =~ "the schema is not valid"
    end
  end
end
