defmodule AlterneraProxy.Testing.Assertions.RequestBodyAssertion do
  @moduledoc """
  Asserts that HTTP request body meets specified criteria.

  This assertion validates the content of the HTTP request body before
  returning a mock response. Useful for:

  - Verifying exact body content matches
  - Checking if request contains specific text/substring
  - Validating JSON structure via JSONPath expressions
  - Validating against JSON Schema
  - Enforcing request payload contracts

  ## Supported Operators

  - `is_empty`: Request must carry no payload at all
  - `not_empty`: Request must carry a payload
  - `equals`: Body must exactly match the expected value (supports JSON normalization)
  - `contains`: Body must contain the substring
  - `matches`: Body must match regex pattern
  - `json_path_equals`: Extract value via JSONPath and compare to expected value
  - `json_schema`: Validate request body against a JSON Schema

  ## Configuration Examples

      # No payload (methods that must not send one)
      %{
        "type" => "request_body",
        "operator" => "is_empty",
        "description" => "GET must not carry a body"
      }

      # Exact match
      %{
        "type" => "request_body",
        "operator" => "equals",
        "value" => "{\"action\": \"create\"}",
        "normalize_json" => true,
        "description" => "Request must send create action"
      }

      # Contains substring
      %{
        "type" => "request_body",
        "operator" => "contains",
        "value" => "\"email\"",
        "description" => "Request must include email field"
      }

      # Regex pattern match
      %{
        "type" => "request_body",
        "operator" => "matches",
        "value" => "\"id\":\\s*\\d+",
        "description" => "Request must include numeric id"
      }

      # JSONPath extraction and comparison
      %{
        "type" => "request_body",
        "operator" => "json_path_equals",
        "path" => "$.user.role",
        "value" => "admin",
        "description" => "User role must be admin"
      }

      # JSON Schema validation
      %{
        "type" => "request_body",
        "operator" => "json_schema",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "username" => %{"type" => "string"},
            "email" => %{"type" => "string", "format" => "email"}
          },
          "required" => ["username", "email"]
        },
        "description" => "Request must match user creation schema"
      }
  """

  require Logger

  alias AlterneraProxy.RegexCache
  alias AlterneraProxy.Testing.Assertions.IgnoreFields

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  # The assertion builder and the response_* evaluators spell the regex
  # check "matches_regex"; this module historically used "matches". Both are
  # accepted so assertions stored under either keep evaluating.
  @impl true
  def evaluate(config, request, _response) do
    actual_body = get_request_body(request)
    operator = normalize_operator(Map.get(config, "operator", "equals"))

    cond do
      # The emptiness operators are answered BEFORE the guard below: they are
      # the only ones for which "no body" is the passing case, so they cannot
      # sit behind a check that turns an absent body into an error.
      operator == "is_empty" ->
        evaluate_is_empty(actual_body)

      operator == "not_empty" ->
        evaluate_not_empty(actual_body)

      actual_body == nil or actual_body == "" ->
        {:error, "Request body not available or empty"}

      true ->
        evaluate_content_operator(operator, actual_body, config)
    end
  end

  defp normalize_operator("matches_regex"), do: "matches"
  defp normalize_operator(operator), do: operator

  # Everything that needs an actual body to compare against.
  defp evaluate_content_operator(operator, actual_body, config) do
    cond do
      operator == "equals" ->
        evaluate_equals(actual_body, config)

      operator == "contains" ->
        evaluate_contains(actual_body, config)

      operator == "matches" ->
        evaluate_matches(actual_body, config)

      operator == "json_path_equals" ->
        evaluate_json_path_equals(actual_body, config)

      operator == "json_schema" ->
        evaluate_json_schema(actual_body, config)

      true ->
        {:error, "Unknown operator: #{operator}"}
    end
  end

  # Evaluate equals operator
  defp evaluate_equals(actual_body, config) do
    expected_value = Map.get(config, "value")
    normalize_json = Map.get(config, "normalize_json", false)
    ignore_fields = Map.get(config, "ignore_fields", "")
    has_ignore_fields = ignore_fields != "" and ignore_fields != nil

    cond do
      expected_value == nil ->
        {:error, "value is required for 'equals' operator"}

      # Ignored fields can only be removed from parsed JSON, so their presence
      # forces the JSON comparison path exactly as it does for response bodies.
      normalize_json or has_ignore_fields ->
        compare_json_bodies(actual_body, expected_value, ignore_fields, normalize_json)

      actual_body == expected_value ->
        {:ok, "Request body matches expected value"}

      true ->
        {:error,
         %{
           reason: "Request body does not match expected value",
           expected: expected_value,
           actual: actual_body
         }}
    end
  end

  # Compare JSON bodies with normalization, after deleting any ignored fields
  # from BOTH sides. `IgnoreFields` is the same remover the response-body
  # assertion uses, so a path suggested in the review modal strips identically
  # on either side of the exchange.
  defp compare_json_bodies(actual, expected, ignore_fields, normalize_json) do
    with {:ok, actual_decoded} <- tag_parse(:actual, actual),
         {:ok, expected_decoded} <- tag_parse(:expected, expected),
         actual_json = IgnoreFields.strip(actual_decoded, ignore_fields),
         expected_json = IgnoreFields.strip(expected_decoded, ignore_fields),
         {:ok, actual_normalized} <- Jason.encode(actual_json),
         {:ok, expected_normalized} <- Jason.encode(expected_json) do
      if actual_normalized == expected_normalized do
        {:ok, "Request body matches expected JSON (normalized)"}
      else
        {:error,
         %{
           reason: "Request body JSON does not match expected JSON",
           expected: expected,
           actual: actual
         }}
      end
    else
      {:error, :invalid_json, side} ->
        unparseable_json(actual, expected, normalize_json, side)

      {:error, reason} ->
        {:error, "JSON comparison error: #{inspect(reason)}"}
    end
  end

  # An assertion `value` is USUALLY the raw body string, but it can already be a
  # decoded term: the Executions tab's "Update assertion" action used to store
  # the accepted body as a map, and those tests are still out there. Handing a
  # map to `Jason.decode/1` raises ArgumentError (not a DecodeError, so no
  # `with` clause caught it) — which crashed the whole assertion evaluation.
  # Mirrors `ResponseBodyAssertion.parse_json/1`.
  defp parse_json(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} = error -> error
    end
  end

  defp parse_json(value) when is_map(value) or is_list(value), do: {:ok, value}
  defp parse_json(value) when is_number(value) or is_boolean(value), do: {:ok, value}
  defp parse_json(_value), do: {:error, :invalid_json}

  defp tag_parse(side, value) do
    case parse_json(value) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, _} -> {:error, :invalid_json, side}
    end
  end

  # Mirrors `ResponseBodyAssertion`: `normalize_json: true` asks for JSON
  # semantics, so an unparseable body is a real failure. Without it the JSON
  # path was only taken because SOME ignore path is in force — possibly a
  # tenant-wide one folded in by `IgnoreFields.apply_global/2`, which the
  # test's author never configured. A plain-text `equals` assertion must not
  # start failing because of it, so fall back to the literal comparison.
  defp unparseable_json(actual, expected, true, side) do
    which = if side == :actual, do: "the request body", else: "the expected value"

    {:error,
     %{
       reason: "Failed to parse JSON: #{which} is not valid JSON",
       expected: expected,
       actual: actual
     }}
  end

  defp unparseable_json(actual, expected, _normalize_json, _side) do
    if actual == expected do
      {:ok, "Request body matches expected value"}
    else
      {:error,
       %{
         reason: "Request body does not match expected value",
         expected: expected,
         actual: actual
       }}
    end
  end

  # Evaluate contains operator
  defp evaluate_contains(actual_body, config) do
    substring = Map.get(config, "value")

    cond do
      substring == nil ->
        {:error, "value is required for 'contains' operator"}

      not is_binary(substring) ->
        {:error, "value must be a string for 'contains' operator"}

      String.contains?(actual_body, substring) ->
        {:ok, "Request body contains '#{substring}'"}

      true ->
        {:error,
         %{
           reason: "Request body does not contain '#{substring}'",
           expected: "contains '#{substring}'",
           actual: actual_body
         }}
    end
  end

  # Evaluate matches (regex) operator
  defp evaluate_matches(actual_body, config) do
    pattern = Map.get(config, "value")

    cond do
      pattern == nil ->
        {:error, "value is required for 'matches' operator"}

      not is_binary(pattern) ->
        {:error, "value must be a string pattern for 'matches' operator"}

      true ->
        case Regex.compile(pattern) do
          {:ok, regex} ->
            if RegexCache.match_compiled?(regex, actual_body) do
              {:ok, "Request body matches pattern '#{pattern}'"}
            else
              {:error,
               %{
                 reason: "Request body does not match pattern '#{pattern}'",
                 expected: "matches '#{pattern}'",
                 actual: actual_body
               }}
            end

          {:error, reason} ->
            {:error, "Invalid regex pattern: #{inspect(reason)}"}
        end
    end
  end

  # Evaluate json_path_equals operator
  defp evaluate_json_path_equals(actual_body, config) do
    path = Map.get(config, "path")
    expected_value = Map.get(config, "value")

    cond do
      path == nil or path == "" ->
        {:error, "path is required for 'json_path_equals' operator"}

      expected_value == nil ->
        {:error, "value is required for 'json_path_equals' operator"}

      true ->
        case parse_json(actual_body) do
          {:ok, json_body} ->
            evaluate_json_path(json_body, path, expected_value)

          {:error, %Jason.DecodeError{}} ->
            {:error, "Request body is not valid JSON"}

          {:error, :invalid_json} ->
            {:error, "Request body is not valid JSON"}

          {:error, reason} ->
            {:error, "JSON parsing error: #{inspect(reason)}"}
        end
    end
  end

  # Evaluate JSONPath against parsed JSON
  defp evaluate_json_path(json_body, path, expected_value) do
    # Warpath.query returns {:ok, value} for single values, {:ok, nil} when path not found
    case Warpath.query(json_body, path) do
      {:ok, nil} ->
        {:error, "JSONPath '#{path}' did not match any values"}

      {:ok, actual_value} ->
        if matches_value?(actual_value, expected_value) do
          {:ok, "JSONPath '#{path}' value matches expected"}
        else
          {:error,
           "JSONPath '#{path}' returned '#{inspect(actual_value)}' but expected '#{inspect(expected_value)}'"}
        end

      {:error, reason} ->
        {:error, "JSONPath evaluation failed: #{inspect(reason)}"}
    end
  end

  # Compare values (handles different types)
  defp matches_value?(actual, expected) when is_binary(actual) and is_binary(expected),
    do: actual == expected

  defp matches_value?(actual, expected) when is_number(actual) and is_binary(expected),
    do: to_string(actual) == expected

  defp matches_value?(actual, expected) when is_binary(actual) and is_number(expected),
    do: actual == to_string(expected)

  defp matches_value?(actual, expected), do: actual == expected

  # Evaluate json_schema operator
  defp evaluate_json_schema(actual_body, config) do
    schema = Map.get(config, "schema")

    cond do
      schema == nil ->
        {:error, "schema is required for 'json_schema' operator"}

      not is_map(schema) ->
        {:error, "schema must be a map/object"}

      true ->
        validate_against_schema(actual_body, schema)
    end
  end

  # Validate body against JSON Schema
  defp validate_against_schema(body, schema) do
    case parse_json(body) do
      {:ok, json_body} ->
        cleaned_schema = clean_schema_for_jsonxema(schema)
        xema_schema = JsonXema.new(cleaned_schema)
        validate_with_xema(xema_schema, json_body)

      {:error, %Jason.DecodeError{}} ->
        {:error, "Request body is not valid JSON"}

      {:error, :invalid_json} ->
        {:error, "Request body is not valid JSON"}

      {:error, reason} ->
        {:error, "JSON parsing error: #{inspect(reason)}"}
    end
  rescue
    e ->
      stacktrace = __STACKTRACE__
      handle_schema_validation_exception(e, schema, stacktrace)
  end

  # Remove unsupported $schema field if present (JsonXema supports draft-04, draft-06, draft-07)
  defp clean_schema_for_jsonxema(schema) do
    case Map.get(schema, "$schema") do
      nil ->
        schema

      schema_uri when is_binary(schema_uri) ->
        if String.contains?(schema_uri, ["2019-09", "2020-12"]) do
          Logger.debug(
            "Removing unsupported $schema field (#{schema_uri}). JsonXema supports draft-04, draft-06, and draft-07."
          )

          Map.delete(schema, "$schema")
        else
          schema
        end

      _ ->
        schema
    end
  end

  defp validate_with_xema(xema_schema, json_body) do
    case JsonXema.validate(xema_schema, json_body) do
      :ok ->
        {:ok, "Request body validates against JSON Schema"}

      {:error, errors} ->
        error_messages = format_schema_errors(errors)
        {:error, "Schema validation failed: #{error_messages}"}
    end
  end

  defp handle_schema_validation_exception(e, schema, stacktrace) do
    Logger.error("JSON Schema validation exception: #{inspect(e)}")
    Logger.error("Schema was: #{inspect(schema)}")
    Logger.error("Stacktrace: #{Exception.format_stacktrace(stacktrace)}")

    error_msg = format_schema_exception(e)
    {:error, error_msg}
  end

  defp format_schema_exception(%JsonXema.SchemaError{message: msg}) do
    msg_str = if is_binary(msg), do: msg, else: inspect(msg)

    if String.contains?(msg_str, "$schema") do
      "#{msg_str}. JsonXema supports JSON Schema draft-04, draft-06, and draft-07."
    else
      "Schema error: #{msg_str}"
    end
  end

  defp format_schema_exception(e) do
    "Schema validation error: #{Exception.message(e)}"
  end

  # Format schema validation errors into human-readable messages
  defp format_schema_errors(errors) when is_list(errors) do
    errors
    |> Enum.map(&format_single_error/1)
    |> Enum.reject(&(&1 == "" || is_nil(&1)))
    |> Enum.join("; ")
  end

  defp format_schema_errors(%JsonXema.ValidationError{} = error) do
    # Handle JsonXema.ValidationError struct
    format_validation_error(error)
  end

  defp format_schema_errors(%{} = error) do
    format_single_error(error)
  end

  defp format_schema_errors(error) do
    inspect(error)
  end

  # Format JsonXema.ValidationError struct
  defp format_validation_error(%JsonXema.ValidationError{reason: reason}) when is_map(reason) do
    format_single_error(reason)
  end

  defp format_validation_error(%JsonXema.ValidationError{message: message})
       when is_binary(message) do
    message
  end

  defp format_validation_error(error) do
    inspect(error)
  end

  defp format_single_error(%{required: fields}) do
    "Required field(s) missing: #{Enum.join(fields, ", ")}"
  end

  defp format_single_error(%{properties: properties}) do
    Enum.map_join(properties, "; ", &format_property_error/1)
  end

  defp format_single_error(%{path: path, message: message}) do
    format_path_message(path, message)
  end

  defp format_single_error(%{path: path}) do
    format_path_message(path, "validation error")
  end

  defp format_single_error(%{message: message}) do
    format_path_message([], message)
  end

  defp format_single_error(%{} = error), do: inspect(error)
  defp format_single_error(error), do: inspect(error)

  defp format_property_error({field, %{type: expected_type, value: actual_value}}) do
    "Field '#{field}' has wrong type (expected #{expected_type}, got #{inspect(actual_value)})"
  end

  defp format_property_error({field, %{additionalProperties: _}}) do
    "Field '#{field}' is not allowed (additional properties disabled)"
  end

  defp format_property_error({field, field_error}) do
    "Field '#{field}': #{inspect(field_error)}"
  end

  defp format_path_message([], message), do: message

  defp format_path_message(path, message) do
    path_str = Enum.join(path, ".")
    "Property '#{path_str}': #{message}"
  end

  # Helper to get request body from request map
  defp evaluate_is_empty(body) do
    if empty_body?(body) do
      {:ok, "Request body is empty as expected"}
    else
      {:error, "Expected no request body, got #{inspect(truncate(body))}"}
    end
  end

  defp evaluate_not_empty(body) do
    if empty_body?(body) do
      {:error, "Expected a request body, got none"}
    else
      {:ok, "Request body is present as expected"}
    end
  end

  # A body of whitespace or a bare JSON `null` is what "no payload" looks like
  # on the wire often enough that treating it as content would make the
  # assertion useless.
  defp empty_body?(nil), do: true

  defp empty_body?(body) when is_binary(body) do
    String.trim(body) in ["", "null"]
  end

  defp empty_body?(_body), do: false

  defp truncate(body) when is_binary(body) and byte_size(body) > 80 do
    binary_part(body, 0, 80) <> "..."
  end

  defp truncate(body), do: body

  defp get_request_body(request) do
    # Try different possible body field names
    cond do
      body = Map.get(request, :request_text_body) ->
        body

      body = Map.get(request, :text_body) ->
        body

      body = Map.get(request, :body) ->
        body

      true ->
        nil
    end
  end

  @impl true
  def validate_config(_config), do: :ok

  @impl true
  def supported_operators,
    do: [
      "is_empty",
      "not_empty",
      "equals",
      "contains",
      "matches_regex",
      "matches",
      "json_path_equals",
      "json_schema"
    ]
end
