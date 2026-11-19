defmodule AlterneraProxy.Testing.Assertions.ResponseBodyAssertion do
  @moduledoc """
  Asserts that HTTP response body meets specified criteria.

  This assertion validates the content of the HTTP response body.
  Useful for:

  - Verifying exact body content matches (with JSON normalization)
  - Checking if response contains specific text/substring
  - Validating specific JSON fields via JSONPath expressions

  ## Supported Operators

  - `equals`: Body must exactly match the expected value (supports JSON normalization)
  - `contains`: Body must contain the substring
  - `not_contains`: Body must not contain the substring (a field a pipeline
    removes, by its name)
  - `json_path_equals`: Extract value via JSONPath and compare to expected value
  - `json_schema`: Validate response body against a JSON Schema

  ## Configuration Examples

      # Exact match with JSON normalization
      %{
        "type" => "response_body",
        "operator" => "equals",
        "value" => "{\"user\": \"john\", \"id\": 123}",
        "normalize_json" => true,
        "description" => "Should return exact user JSON"
      }

      # Contains substring
      %{
        "type" => "response_body",
        "operator" => "contains",
        "value" => "success",
        "description" => "Response should contain 'success'"
      }

      # JSONPath extraction and comparison
      %{
        "type" => "response_body",
        "operator" => "json_path_equals",
        "path" => "$.user.email",
        "value" => "john@example.com",
        "description" => "User email should match"
      }

      # JSON Schema validation (2020-12 and drafts 7, 6 and 4; Plugin.Provisional.JsonSchema)
      %{
        "type" => "response_body",
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "user" => %{"type" => "string"},
            "id" => %{"type" => "integer"}
          },
          "required" => ["user", "id"]
        },
        "description" => "Response should match user schema"
      }

  ## Value Format

  - For `equals`: string (full body content)
  - For `contains`: string (substring to find)
  - For `json_path_equals`: map with "path" and "value" keys
  - For `json_schema`: map containing the JSON Schema definition

  ## JSON Normalization

  When `normalize_json` is true for the `equals` operator, both the actual
  response body and expected value are parsed as JSON and re-encoded with
  consistent formatting (sorted keys, no extra whitespace). This prevents
  false negatives due to formatting differences.

  ## Ignore Fields

  When comparing JSON with the `equals` operator and `normalize_json` is true,
  you can specify `ignore_fields` to exclude dynamic fields (like timestamps)
  from comparison. Fields are specified as JSONPath expressions:

      %{
        "type" => "response_body",
        "operator" => "equals",
        "value" => "{\"user\": \"john\", \"timestamp\": \"...\"}",
        "normalize_json" => true,
        "ignore_fields" => "$.timestamp, $.metadata.updated_at"
      }

  Supported patterns:
  - `$.field` - Ignore a top-level field
  - `$.parent.child` - Ignore a nested field
  - `$.items[*].id` - Ignore a field in all array elements
  """

  require Logger

  alias AlterneraProxy.Plugin.Provisional.JsonSchema
  alias AlterneraProxy.Testing.Assertions.IgnoreFields
  alias AlterneraProxy.Testing.Assertions.SchemaReadiness
  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  @impl true
  def evaluate(config, _request, response) do
    actual_body = get_response_body(response)
    operator = Map.get(config, "operator", "equals")

    cond do
      # A schema that was not read is the assertion's own fault, whatever
      # the response holds: said first, so a missing body does not hide it.
      operator == "json_schema" and SchemaReadiness.problem(config) != nil ->
        {:error, "Schema error: #{SchemaReadiness.problem(config)}"}

      actual_body == nil ->
        {:error, "Response body not available"}

      operator == "equals" ->
        evaluate_equals(actual_body, config)

      operator == "contains" ->
        evaluate_contains(actual_body, config)

      operator == "not_contains" ->
        evaluate_not_contains(actual_body, config)

      operator == "json_path_equals" ->
        evaluate_json_path_equals(actual_body, config)

      operator == "json_schema" ->
        evaluate_json_schema(actual_body, config)

      true ->
        {:error, "Unknown operator: #{operator}"}
    end
  end

  @impl true
  def validate_config(config) do
    with {:ok, _} <- validate_operator(config),
         {:ok, _} <- validate_value(config) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def supported_operators do
    ["equals", "contains", "not_contains", "json_path_equals", "json_schema"]
  end

  @impl true
  def type_label do
    "Response Body"
  end

  @impl true
  def type_description do
    "Validates the HTTP response body content"
  end

  # Private evaluation functions

  defp evaluate_equals(actual_body, config) do
    expected = Map.get(config, "value")
    normalize_json = Map.get(config, "normalize_json", false)
    ignore_fields = Map.get(config, "ignore_fields", "")
    has_ignore_fields = ignore_fields != "" and ignore_fields != nil

    cond do
      # If we have ignore_fields, we must parse JSON to remove them
      normalize_json or has_ignore_fields ->
        evaluate_equals_with_json_comparison(actual_body, expected, ignore_fields, normalize_json)

      actual_body == expected ->
        {:ok, %{actual: actual_body, expected: expected, passed: true}}

      true ->
        {:error,
         %{
           reason: "Response body does not match expected value",
           expected: expected,
           actual: actual_body
         }}
    end
  end

  defp evaluate_equals_with_json_comparison(actual_body, expected, ignore_fields, normalize_json) do
    with {:ok, actual_parsed} <- tag_parse(:actual, actual_body),
         {:ok, expected_parsed} <- tag_parse(:expected, expected) do
      # Remove ignored fields from both parsed JSON objects. `IgnoreFields` is
      # the shared remover — the review modal's suggestions are generated
      # against the same path syntax, so what is offered is what gets stripped.
      {actual_filtered, expected_filtered} =
        {IgnoreFields.strip(actual_parsed, ignore_fields),
         IgnoreFields.strip(expected_parsed, ignore_fields)}

      # Compare - either normalized (re-encoded) or direct map comparison
      {match?, comparison_method} =
        if normalize_json do
          # Re-encode to normalize key ordering and whitespace
          with {:ok, normalized_actual} <- encode_json(actual_filtered),
               {:ok, normalized_expected} <- encode_json(expected_filtered) do
            {normalized_actual == normalized_expected, :normalized}
          else
            _ -> {false, :error}
          end
        else
          # Direct map comparison (works for ignore_fields without normalization)
          {actual_filtered == expected_filtered, :direct}
        end

      if match? do
        {:ok,
         %{
           actual: actual_body,
           expected: expected,
           passed: true,
           normalized: normalize_json,
           ignored_fields: if(ignore_fields != "", do: ignore_fields, else: nil)
         }}
      else
        error_msg =
          if comparison_method == :error do
            "Failed to encode JSON for comparison"
          else
            "Response body JSON does not match expected JSON"
          end

        {:error,
         %{
           reason: error_msg,
           expected: expected,
           actual: actual_body
         }}
      end
    else
      {:error, :invalid_json, side} ->
        unparseable_json(actual_body, expected, normalize_json, side)
    end
  end

  defp tag_parse(side, body) do
    case parse_json(body) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, :invalid_json} -> {:error, :invalid_json, side}
    end
  end

  # `normalize_json: true` is an explicit request for JSON semantics, so a body
  # that will not parse is a real failure. Without it, the JSON path was only
  # entered because SOME ignore path is in force — and since
  # `IgnoreFields.apply_global/2` folds the tenant-wide paths into every body
  # assertion, that can be a rule the test's author never saw. Falling back to
  # the literal comparison keeps a plain-text `equals` assertion behaving the
  # way it does with no ignore rules configured; ignoring a JSON path in a body
  # that has no JSON in it is a no-op, not an error.
  defp unparseable_json(actual_body, expected, true, side) do
    which = if side == :actual, do: "the actual response body", else: "the expected value"

    {:error,
     %{
       reason: "Failed to parse JSON: #{which} is not valid JSON",
       expected: expected,
       actual: actual_body
     }}
  end

  defp unparseable_json(actual_body, expected, _normalize_json, _side) do
    if actual_body == expected do
      {:ok, %{actual: actual_body, expected: expected, passed: true, normalized: false}}
    else
      {:error,
       %{
         reason: "Response body does not match expected value",
         expected: expected,
         actual: actual_body
       }}
    end
  end

  defp encode_json(data) do
    case Jason.encode(data, pretty: false) do
      {:ok, encoded} -> {:ok, encoded}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  defp evaluate_contains(actual_body, config) do
    substring = Map.get(config, "value")

    if String.contains?(actual_body, substring) do
      {:ok, %{actual: actual_body, expected: "contains '#{substring}'", passed: true}}
    else
      {:error,
       %{
         reason: "Response body does not contain '#{substring}'",
         expected: "contains '#{substring}'",
         actual: actual_body
       }}
    end
  end

  defp evaluate_not_contains(actual_body, config) do
    substring = Map.get(config, "value")

    if String.contains?(actual_body, substring) do
      {:error,
       %{
         reason: "Response body contains '#{substring}'",
         expected: "does not contain '#{substring}'",
         actual: actual_body
       }}
    else
      {:ok, %{actual: actual_body, expected: "does not contain '#{substring}'", passed: true}}
    end
  end

  defp evaluate_json_path_equals(actual_body, config) do
    json_path = Map.get(config, "path")
    expected_value = Map.get(config, "value")

    with {:ok, parsed_json} <- parse_json(actual_body),
         {:ok, extracted_value} <- extract_json_path(parsed_json, json_path) do
      # Compare extracted value with expected value
      # Convert expected_value to match extracted type if possible
      normalized_expected = normalize_expected_value(extracted_value, expected_value)

      if extracted_value == normalized_expected do
        {:ok,
         %{
           actual: extracted_value,
           expected: expected_value,
           path: json_path,
           passed: true
         }}
      else
        {:error,
         %{
           reason:
             "JSONPath value mismatch at '#{json_path}': expected #{inspect(expected_value)}, got #{inspect(extracted_value)}",
           expected: expected_value,
           actual: extracted_value,
           path: json_path
         }}
      end
    else
      {:error, reason} ->
        json_path_error(reason, actual_body, json_path)
    end
  end

  defp json_path_error(:invalid_json, actual_body, _json_path) do
    # Include a preview of the actual body to help debug why it's not valid JSON
    body_preview = truncate_for_error(actual_body, 200)
    {:error, "Response body is not valid JSON. Body preview: #{body_preview}"}
  end

  defp json_path_error(:path_not_found, _actual_body, json_path),
    do: {:error, "JSONPath '#{json_path}' not found in response body"}

  defp json_path_error(reason, _actual_body, _json_path),
    do: {:error, "JSONPath evaluation failed: #{inspect(reason)}"}

  defp truncate_for_error(nil, _max_len), do: "(nil)"

  defp truncate_for_error(body, max_len) when is_binary(body) do
    if String.length(body) > max_len do
      String.slice(body, 0, max_len) <> "..."
    else
      body
    end
  end

  defp truncate_for_error(other, _max_len), do: inspect(other)

  defp evaluate_json_schema(actual_body, config) do
    # `evaluate/3` answered a schema that was not read
    # (`SchemaReadiness`) before it looked at the body.
    case Map.get(config, "schema") do
      schema when is_map(schema) -> evaluate_json_schema_with(actual_body, schema)
      nil -> {:error, "schema is required for json_schema operator"}
      _other -> {:error, "schema must be a map/object"}
    end
  end

  defp evaluate_json_schema_with(actual_body, schema) do
    with {:ok, parsed_json} <- parse_json(actual_body),
         {:ok, _} <- validate_against_schema(parsed_json, schema) do
      {:ok,
       %{
         passed: true,
         validated: true,
         schema_type: Map.get(schema, "type", "object")
       }}
    else
      {:error, reason} ->
        json_schema_error(reason)
    end
  end

  defp json_schema_error(:invalid_json), do: {:error, "Response body is not valid JSON"}

  defp json_schema_error({:schema_validation_failed, errors}),
    do: {:error, "Validation failed: #{JsonSchema.summary(errors)}"}

  defp json_schema_error({:invalid_schema, reason}),
    do: {:error, "Schema error: the schema is not valid: #{reason}"}

  defp json_schema_error({:raised, name}),
    do: {:error, "Schema error: validation raised #{name}"}

  # Private validation helpers

  defp validate_operator(config) do
    operator = Map.get(config, "operator")

    cond do
      operator == nil ->
        {:error, "operator is required"}

      operator not in supported_operators() ->
        {:error,
         "operator must be one of: #{Enum.join(supported_operators(), ", ")}. Got: #{operator}"}

      true ->
        {:ok, operator}
    end
  end

  defp validate_value(config) do
    operator = Map.get(config, "operator")
    value = Map.get(config, "value")

    cond do
      operator == "json_path_equals" ->
        validate_json_path_value(config)

      operator == "json_schema" ->
        validate_json_schema_value(config)

      value == nil ->
        {:error, "value is required"}

      not is_binary(value) ->
        {:error, "value must be a string"}

      true ->
        {:ok, value}
    end
  end

  defp validate_json_path_value(config) do
    path = Map.get(config, "path")
    value = Map.get(config, "value")

    cond do
      path == nil or path == "" ->
        {:error, "path is required for json_path_equals operator"}

      not is_binary(path) ->
        {:error, "path must be a string"}

      not String.starts_with?(path, "$") ->
        {:error, "JSONPath must start with '$' (e.g., '$.user.email')"}

      value == nil ->
        {:error, "value is required"}

      true ->
        {:ok, %{path: path, value: value}}
    end
  end

  defp validate_json_schema_value(config) do
    schema = Map.get(config, "schema")

    cond do
      schema == nil ->
        {:error, "schema is required for json_schema operator"}

      not is_map(schema) ->
        {:error, "schema must be a map/object"}

      not Map.has_key?(schema, "type") ->
        {:error, "schema must have a 'type' property"}

      # A registry name is checked where the tenant is known
      # (`Testing.AssertionSchemas.save_errors/3`); here it stands in.
      true ->
        case JsonSchema.check(schema) do
          :ok -> {:ok, schema}
          {:error, reason} -> {:error, "the schema is not valid: #{reason}"}
        end
    end
  end

  # Helper functions

  defp get_response_body(response) do
    # Try to get text body first, then binary body
    Map.get(response, :response_text_body) || Map.get(response, :response_binary_body)
  end

  defp parse_json(json_string) when is_binary(json_string) do
    case Jason.decode(json_string) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  defp parse_json(data) when is_map(data) or is_list(data), do: {:ok, data}
  defp parse_json(data) when is_number(data) or is_boolean(data), do: {:ok, data}

  defp parse_json(_), do: {:error, :invalid_json}

  defp extract_json_path(json_data, path) do
    # Use Warpath to extract value from JSON using JSONPath
    # Warpath returns {:ok, value} for single values, {:ok, [values]} for arrays
    # and {:ok, nil} when the path is not found
    case Warpath.query(json_data, path) do
      {:ok, nil} ->
        {:error, :path_not_found}

      {:ok, value} ->
        {:ok, value}

      {:error, reason} ->
        Logger.error("JSONPath extraction failed: #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    e ->
      Logger.error("JSONPath extraction exception: #{inspect(e)}")
      {:error, :path_not_found}
  end

  defp normalize_expected_value(extracted_value, expected_value)
       when is_integer(extracted_value) do
    case expected_value do
      val when is_integer(val) ->
        val

      val when is_binary(val) ->
        case Integer.parse(val) do
          {int, ""} -> int
          _ -> expected_value
        end

      _ ->
        expected_value
    end
  end

  defp normalize_expected_value(extracted_value, expected_value)
       when is_float(extracted_value) do
    case expected_value do
      val when is_float(val) ->
        val

      val when is_binary(val) ->
        case Float.parse(val) do
          {float, ""} -> float
          _ -> expected_value
        end

      _ ->
        expected_value
    end
  end

  defp normalize_expected_value(extracted_value, expected_value)
       when is_boolean(extracted_value) do
    case expected_value do
      val when is_boolean(val) ->
        val

      "true" ->
        true

      "false" ->
        false

      _ ->
        expected_value
    end
  end

  defp normalize_expected_value(_extracted_value, expected_value) do
    # For strings, lists, maps, and other types, use as-is
    expected_value
  end

  # JSON Schema checks: `Plugin.Provisional.JsonSchema`, shared with the
  # Validate JSON step and the request body assertion. Its errors name a
  # path and a constraint, never a value from the body.
  defp validate_against_schema(json_data, schema) do
    case JsonSchema.run(schema, json_data) do
      :ok ->
        {:ok, :valid}

      {:error, errors} ->
        {:error, {:schema_validation_failed, errors}}

      {:invalid_schema, reason} ->
        Logger.warning("json_schema response assertion: the schema is not valid: #{reason}")
        {:error, {:invalid_schema, reason}}
    end
  rescue
    # A validator that raises on a value fails the assertion. The message
    # and the log name the exception only: its text may quote the body.
    error ->
      Logger.error(
        "json_schema response assertion: validation raised #{inspect(error.__struct__)}"
      )

      {:error, {:raised, inspect(error.__struct__)}}
  end
end
