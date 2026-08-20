defmodule ReactiveProxy.Testing.Assertions.Evaluator do
  @moduledoc """
  Coordinates assertion evaluation for tests.

  Handles evaluation of assertion groups with AND/OR logic, NOT operators,
  nested groups, and individual assertions. Similar in structure to the
  Advanced Search query evaluator.

  Supports variable substitution in assertion values using `{{VARIABLE}}` syntax.

  ## Structure

  Assertions are organized in a tree structure with groups and individual assertions:

      %{
        "combinator" => "and",  # "and" or "or"
        "not" => false,         # negate this group
        "enabled" => true,      # whether this group is active
        "assertions" => [
          %{"type" => "response_time", "operator" => "less_than", "value" => 500, ...}
        ],
        "groups" => [
          %{
            "combinator" => "or",
            "assertions" => [...],
            "groups" => [...]
          }
        ]
      }

  ## Evaluation Logic

  - **AND combinator**: All enabled assertions/groups must pass
  - **OR combinator**: At least one enabled assertion/group must pass
  - **NOT operator**: Negates the result of the group
  - **Disabled items**: Skipped during evaluation
  - **Empty groups**: Treated as passing
  """

  require Logger

  alias ReactiveProxy.Testing.Assertions
  alias ReactiveProxy.Testing.Assertions.IgnoreFields
  alias ReactiveProxy.Testing.VariableSubstitutor

  # Map assertion types to their evaluator modules
  @evaluators %{
    # Response assertions
    "response_time" => Assertions.ResponseTimeAssertion,
    "status_code" => Assertions.StatusCodeAssertion,
    "response_header" => Assertions.ResponseHeaderAssertion,
    "response_body" => Assertions.ResponseBodyAssertion,
    # Request assertions
    "request_query" => Assertions.RequestQueryAssertion,
    "request_body" => Assertions.RequestBodyAssertion,
    "request_header" => Assertions.RequestHeaderAssertion,
    "request_method" => Assertions.RequestMethodAssertion
  }

  @doc """
  Evaluates all assertions in a test against the request and response.

  Returns a tuple of `{status, results}` where:
  - status is `:success` if all assertions pass, `:failure` otherwise
  - results is a detailed map of evaluation results

  ## Options

  - `:variables` - A map of variables for `{{VARIABLE}}` substitution in assertion values
  - `:global_ignore_fields` - Tenant-wide JSON paths dropped from both sides of
    every body `equals` assertion (see `ReactiveProxy.Testing.Assertions.IgnoreFields`).
    Folded into the structure up front, so nothing below this function needs to
    know tenant-level rules exist.

  ## Examples

      iex> assertions = %{
      ...>   "combinator" => "and",
      ...>   "assertions" => [
      ...>     %{"type" => "response_time", "operator" => "less_than", "value" => 500, "enabled" => true}
      ...>   ]
      ...> }
      iex> evaluate(assertions, %{}, %{response_time_us: 250})
      {:success, %{total: 1, passed: 1, failed: 0, ...}}
  """
  def evaluate(assertions_structure, request, response, opts \\ [])

  def evaluate(assertions_structure, request, response, opts) when is_map(assertions_structure) do
    start_time = System.monotonic_time(:microsecond)
    variables = Keyword.get(opts, :variables, %{})

    structure =
      IgnoreFields.apply_global(
        assertions_structure,
        Keyword.get(opts, :global_ignore_fields, [])
      )

    result = evaluate_group(structure, request, response, variables)

    evaluation_duration = System.monotonic_time(:microsecond) - start_time

    {status, details} =
      case result do
        {:ok, group_result} ->
          {:success, Map.put(group_result, :evaluation_duration_us, evaluation_duration)}

        {:error, group_result} ->
          {:failure, Map.put(group_result, :evaluation_duration_us, evaluation_duration)}
      end

    Logger.debug(
      "[Assertions.Evaluator] Evaluation completed in #{evaluation_duration}µs: #{status}"
    )

    {status, details}
  end

  def evaluate(nil, _request, _response, _opts) do
    # No assertions configured
    {:success, %{total: 0, passed: 0, failed: 0, assertions: [], groups: []}}
  end

  def evaluate(assertions, request, response, opts) do
    # Handle case where assertions might be a plain list (legacy format)
    # Wrap in a group structure
    structure = %{
      "combinator" => "and",
      "enabled" => true,
      "assertions" => if(is_list(assertions), do: assertions, else: []),
      "groups" => []
    }

    evaluate(structure, request, response, opts)
  end

  @doc """
  Evaluates a single assertion group recursively.

  A group can contain:
  - Individual assertions
  - Nested groups
  - An AND or OR combinator
  - A NOT flag

  Returns `{:ok, result}` if the group passes, `{:error, result}` if it fails.
  """
  def evaluate_group(group, request, response, variables \\ %{}) do
    combinator = Map.get(group, "combinator", "and")
    not_flag = Map.get(group, "not", false)
    enabled = Map.get(group, "enabled", true)

    # If group is disabled, skip it (treat as passing)
    if enabled do
      # Evaluate all individual assertions in this group
      assertion_results =
        group
        |> Map.get("assertions", [])
        |> Enum.map(fn assertion ->
          evaluate_single_assertion(assertion, request, response, variables)
        end)

      # Evaluate all nested groups recursively
      group_results =
        group
        |> Map.get("groups", [])
        |> Enum.map(fn nested_group ->
          evaluate_group(nested_group, request, response, variables)
        end)

      # Combine assertion and group results
      all_results = assertion_results ++ group_results

      # Count passes and failures
      passed_count =
        Enum.count(all_results, fn
          {:ok, _} -> true
          _ -> false
        end)

      failed_count =
        Enum.count(all_results, fn
          {:error, _} -> true
          _ -> false
        end)

      total_count = passed_count + failed_count

      # Determine if group passes based on combinator
      group_passes? =
        case combinator do
          "and" ->
            # All must pass (or no results = pass)
            failed_count == 0

          "or" ->
            # At least one must pass (or no results = pass)
            passed_count > 0 or total_count == 0

          _ ->
            Logger.warning(
              "[Assertions.Evaluator] Unknown combinator '#{combinator}', treating as AND"
            )

            failed_count == 0
        end

      # Apply NOT operator if present
      final_result = if not_flag, do: !group_passes?, else: group_passes?

      # Extract detailed results
      assertion_details =
        assertion_results
        |> Enum.map(fn
          {:ok, result} -> Map.put(result, :passed, true)
          {:error, result} -> Map.put(result, :passed, false)
        end)

      group_details =
        group_results
        |> Enum.map(fn
          {:ok, result} -> Map.put(result, :passed, true)
          {:error, result} -> Map.put(result, :passed, false)
        end)

      result_map = %{
        type: :group,
        combinator: combinator,
        not: not_flag,
        enabled: true,
        passed: final_result,
        total: total_count,
        passed_count: passed_count,
        failed_count: failed_count,
        assertions: assertion_details,
        groups: group_details
      }

      if final_result do
        {:ok, result_map}
      else
        {:error, result_map}
      end
    else
      {:ok,
       %{
         type: :group,
         combinator: combinator,
         not: not_flag,
         enabled: false,
         passed: true,
         skipped: true,
         total: 0,
         passed_count: 0,
         failed_count: 0,
         assertions: [],
         groups: []
       }}
    end
  end

  @doc """
  Evaluates a single assertion.

  Returns `{:ok, result}` if the assertion passes, `{:error, result}` if it fails.
  """
  def evaluate_single_assertion(assertion, request, response, variables \\ %{}) do
    type = Map.get(assertion, "type")
    enabled = Map.get(assertion, "enabled", true)
    assertion_id = Map.get(assertion, "id")
    description = Map.get(assertion, "description", "")

    # Substitute variables in assertion values
    substituted_assertion = substitute_assertion_variables(assertion, variables)

    # Skip disabled assertions (treat as passing)
    if enabled do
      evaluator = Map.get(@evaluators, type)

      if evaluator do
        case evaluator.evaluate(substituted_assertion, request, response) do
          {:ok, details} ->
            {:ok,
             %{
               type: :assertion,
               assertion_type: type,
               assertion_id: assertion_id,
               description: description,
               enabled: true,
               passed: true,
               details: details
             }}

          {:error, reason} ->
            # Extract expected/actual from assertion config and reason
            {expected, actual, reason_text} =
              extract_expected_actual(substituted_assertion, reason)

            {:error,
             %{
               type: :assertion,
               assertion_type: type,
               assertion_id: assertion_id,
               description: description,
               enabled: true,
               passed: false,
               reason: reason_text,
               expected: expected,
               actual: actual,
               operator: Map.get(assertion, "operator")
             }}
        end
      else
        # Unknown assertion type
        Logger.warning("[Assertions.Evaluator] Unknown assertion type: #{type}")

        {:error,
         %{
           type: :assertion,
           assertion_type: type,
           assertion_id: assertion_id,
           description: description,
           enabled: true,
           passed: false,
           reason: "Unknown assertion type: #{type}"
         }}
      end
    else
      {:ok,
       %{
         type: :assertion,
         assertion_type: type,
         assertion_id: assertion_id,
         description: description,
         enabled: false,
         passed: true,
         skipped: true
       }}
    end
  end

  @doc """
  Returns a map of available assertion types to their evaluator modules.
  """
  def available_assertion_types do
    @evaluators
  end

  @doc """
  Returns metadata about available assertion types for the UI.

  Returns a list of maps with:
  - type: the assertion type identifier
  - label: human-readable label
  - description: what the assertion validates
  - operators: list of supported operators
  """
  def assertion_types_metadata do
    @evaluators
    |> Enum.map(fn {type, module} ->
      %{
        type: type,
        label: get_type_label(module),
        description: get_type_description(module),
        operators: get_supported_operators(module)
      }
    end)
  end

  # Helper functions to safely call optional callbacks

  defp get_type_label(module) do
    if function_exported?(module, :type_label, 0) do
      module.type_label()
    else
      # Fallback: convert module name to label
      module
      |> to_string()
      |> String.split(".")
      |> List.last()
      |> String.replace("Assertion", "")
      |> String.replace(~r/([A-Z])/, " \\1")
      |> String.trim()
    end
  end

  defp get_type_description(module) do
    if function_exported?(module, :type_description, 0) do
      module.type_description()
    else
      "Validates #{get_type_label(module)}"
    end
  end

  defp get_supported_operators(module) do
    if function_exported?(module, :supported_operators, 0) do
      module.supported_operators()
    else
      []
    end
  end

  # Variable substitution helpers

  defp substitute_assertion_variables(assertion, variables) when map_size(variables) == 0 do
    assertion
  end

  defp substitute_assertion_variables(assertion, variables) do
    assertion
    |> maybe_substitute_field("value", variables)
    |> maybe_substitute_field("expected_value", variables)
    |> maybe_substitute_field("pattern", variables)
    |> maybe_substitute_field("header_name", variables)
    |> maybe_substitute_field("contains", variables)
  end

  defp maybe_substitute_field(assertion, field, variables) do
    case Map.get(assertion, field) do
      nil ->
        assertion

      value when is_binary(value) ->
        Map.put(assertion, field, VariableSubstitutor.substitute(value, variables))

      _ ->
        assertion
    end
  end

  # Extract expected/actual values from assertion config and error reason.
  # Supports both structured error maps (with :reason, :expected, :actual keys)
  # and plain string errors (legacy format).
  # Returns {expected, actual, reason_text}.
  defp extract_expected_actual(_assertion, %{} = error_map) do
    expected = Map.get(error_map, :expected)
    actual = Map.get(error_map, :actual)
    reason = Map.get(error_map, :reason, "Assertion failed")
    {expected, actual, reason}
  end

  defp extract_expected_actual(assertion, reason) when is_binary(reason) do
    expected = Map.get(assertion, "value") || Map.get(assertion, "expected_value")

    # Try to extract actual value from common reason patterns
    actual =
      cond do
        # "Expected status code 200, got 500"
        match = Regex.run(~r/got (\S+)$/, reason) ->
          List.last(match)

        # "Expected header value 'foo', got 'bar'"
        match = Regex.run(~r/got '([^']*)'/, reason) ->
          List.last(match)

        # "Expected header value \"foo\", got \"bar\""
        match = Regex.run(~r/got "([^"]*)"/, reason) ->
          List.last(match)

        true ->
          nil
      end

    {expected, actual, reason}
  end

  defp extract_expected_actual(assertion, _reason) do
    {Map.get(assertion, "value"), nil, "Assertion failed"}
  end
end
