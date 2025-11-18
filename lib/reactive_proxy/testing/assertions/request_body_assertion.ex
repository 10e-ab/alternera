defmodule ReactiveProxy.Testing.Assertions.RequestBodyAssertion do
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

  - `equals`: Body must exactly match the expected value (supports JSON normalization)
  - `contains`: Body must contain the substring
  - `matches`: Body must match regex pattern
  - `json_path_equals`: Extract value via JSONPath and compare to expected value
  - `json_schema`: Validate request body against a JSON Schema

  ## Configuration Examples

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
  @behaviour ReactiveProxy.Testing.Assertions.Assertion

  @impl true
  def evaluate(config, request, _response) do
    actual_body = get_request_body(request)
    operator = Map.get(config, "operator", "equals")

    cond do
      actual_body == nil or actual_body == "" ->
        {:error, "Request body not available or empty"}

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

    cond do
      expected_value == nil ->
        {:error, "value is required for 'equals' operator"}

      normalize_json ->
        compare_json_bodies(actual_body, expected_value)

      actual_body == expected_value ->
        {:ok, "Request body matches expected value"}

      true ->
        {:error, "Request body does not match expected value"}
    end
  end

  # Compare JSON bodies with normalization
  defp compare_json_bodies(actual, expected) do
    with {:ok, actual_json} <- Jason.decode(actual),
         {:ok, expected_json} <- Jason.decode(expected),
         {:ok, actual_normalized} <- Jason.encode(actual_json),
         {:ok, expected_normalized} <- Jason.encode(expected_json) do
      if actual_normalized == expected_normalized do
        {:ok, "Request body matches expected JSON (normalized)"}
      else
        {:error, "Request body JSON does not match expected JSON"}
      end
    else
      {:error, %Jason.DecodeError{}} ->
        {:error, "Invalid JSON in request body or expected value"}

      {:error, reason} ->
        {:error, "JSON comparison error: #{inspect(reason)}"}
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
        {:error, "Request body does not contain '#{substring}'"}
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
            if Regex.match?(regex, actual_body) do
              {:ok, "Request body matches pattern '#{pattern}'"}
            else
              {:error, "Request body does not match pattern '#{pattern}'"}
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
        case Jason.decode(actual_body) do
          {:ok, json_body} ->
            evaluate_json_path(json_body, path, expected_value)

          {:error, %Jason.DecodeError{}} ->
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
    try do
      case Jason.decode(body) do
        {:ok, json_body} ->
          # Remove unsupported $schema field if present
          # JsonXema supports draft-04, draft-06, and draft-07
          cleaned_schema =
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

          # Create JsonXema schema struct
          xema_schema = JsonXema.new(cleaned_schema)

          # Validate the data against the schema
          case JsonXema.validate(xema_schema, json_body) do
            :ok ->
              {:ok, "Request body validates against JSON Schema"}

            {:error, errors} ->
              error_messages = format_schema_errors(errors)
              {:error, "Schema validation failed: #{error_messages}"}
          end

        {:error, %Jason.DecodeError{}} ->
          {:error, "Request body is not valid JSON"}

        {:error, reason} ->
          {:error, "JSON parsing error: #{inspect(reason)}"}
      end
    rescue
      e ->
        Logger.error("JSON Schema validation exception: #{inspect(e)}")
        Logger.error("Schema was: #{inspect(schema)}")
        Logger.error("Stacktrace: #{Exception.format_stacktrace(__STACKTRACE__)}")

        error_msg =
          case e do
            %JsonXema.SchemaError{message: msg} ->
              msg_str = if is_binary(msg), do: msg, else: inspect(msg)

              if String.contains?(msg_str, "$schema") do
                "#{msg_str}. JsonXema supports JSON Schema draft-04, draft-06, and draft-07."
              else
                "Schema error: #{msg_str}"
              end

            _ ->
              "Schema validation error: #{Exception.message(e)}"
          end

        {:error, error_msg}
    end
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

  defp format_single_error(%{} = error) do
    # JsonXema returns errors in format like:
    # %{required: ["field"]} or %{properties: %{"field" => %{type: "...", value: "..."}}}
    cond do
      # Handle required field errors
      Map.has_key?(error, :required) ->
        fields = Map.get(error, :required) |> Enum.join(", ")
        "Required field(s) missing: #{fields}"

      # Handle properties errors (type mismatch, additional properties, etc.)
      Map.has_key?(error, :properties) ->
        properties = Map.get(error, :properties)

        property_errors =
          Enum.map(properties, fn {field, field_error} ->
            cond do
              # Type mismatch
              Map.has_key?(field_error, :type) && Map.has_key?(field_error, :value) ->
                expected_type = Map.get(field_error, :type)
                actual_value = Map.get(field_error, :value)

                "Field '#{field}' has wrong type (expected #{expected_type}, got #{inspect(actual_value)})"

              # Additional properties not allowed
              Map.has_key?(field_error, :additionalProperties) ->
                "Field '#{field}' is not allowed (additional properties disabled)"

              # Other property errors
              true ->
                "Field '#{field}': #{inspect(field_error)}"
            end
          end)

        Enum.join(property_errors, "; ")

      # Handle standard path/message format (if present)
      Map.has_key?(error, :path) || Map.has_key?(error, :message) ->
        path = Map.get(error, :path, [])
        message = Map.get(error, :message, "validation error")

        if path == [] do
          message
        else
          path_str = Enum.join(path, ".")
          "Property '#{path_str}': #{message}"
        end

      # Fallback for unknown error formats
      true ->
        inspect(error)
    end
  end

  defp format_single_error(error), do: inspect(error)

  # Helper to get request body from request map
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
    do: ["equals", "contains", "matches", "json_path_equals", "json_schema"]
end
