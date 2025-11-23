defmodule ReactiveProxy.Testing.IgnoreRuleMatcher do
  @moduledoc """
  Checks if a diff should be ignored based on test's ignore rules.

  This module evaluates diff results against a test's `ignored_diff_patterns` configuration
  to determine if the diff should be skipped (not creating an update candidate).

  ## Ignore Rules Structure

  The `ignored_diff_patterns` field on a test can contain:

  ```elixir
  %{
    "body" => %{
      "ignore_all" => false,
      "ignore_value_changes" => false,        # Ignore when existing fields have different values
      "ignore_structural_changes" => false,   # Ignore when object fields are added or removed
      "ignore_array_length_changes" => false, # Ignore when arrays have different number of items
      "ignored_field_patterns" => [
        %{"path" => "$.metadata.timestamp", "reason" => "Dynamic field"}
      ],
      "ignored_size_change_threshold" => 100
    },
    "headers" => %{
      "ignore_all" => false,                  # Ignore all header changes
      "ignore_value_changes" => false,        # Ignore when header values change (not added/removed)
      "ignored" => [
        %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
      ],
      "ignored_patterns" => [
        %{"pattern" => "x-trace-*", "reason" => "All trace headers are dynamic"}
      ]
    },
    "status_code" => %{
      "ignore_changes" => false,
      "allowed_status_codes" => [200, 201, 204],  # Changes between these are OK
      "ignored_transitions" => [%{"from" => 200, "to" => 201}]
    }
  }
  ```

  ## Usage

      iex> test = %Test{ignored_diff_patterns: %{"body" => %{"ignore_all" => true}}}
      iex> diff_result = %{response_diff: "...", headers_diff: %{}, status_code_changed: false}
      iex> IgnoreRuleMatcher.should_ignore_candidate?(test, diff_result)
      true

  """

  require Logger

  @doc """
  Checks if a diff candidate should be ignored based on the test's ignore rules.

  Returns `true` if ALL changes in the diff are covered by ignore rules,
  meaning no update candidate should be created.

  ## Parameters

    - `test` - The Test struct with `ignored_diff_patterns` field
    - `diff_result` - The diff result from `ResponseDiffer.generate_diff/2`

  ## Returns

    - `true` if all changes are ignored
    - `false` if any change is not covered by ignore rules

  """
  @spec should_ignore_candidate?(map(), map()) :: boolean()
  def should_ignore_candidate?(test, diff_result) do
    rules = get_ignore_rules(test)

    # If no ignore rules are configured, don't ignore anything
    if rules == %{} do
      false
    else
      body_ignored = body_diff_ignored?(rules, diff_result)
      headers_ignored = headers_diff_ignored?(rules, diff_result)
      status_ignored = status_diff_ignored?(rules, diff_result)

      # Only ignore if ALL categories of changes are ignored
      result = body_ignored and headers_ignored and status_ignored

      if result do
        Logger.debug(
          "[IgnoreRuleMatcher] Ignoring candidate - all changes covered by ignore rules"
        )
      end

      result
    end
  end

  @doc """
  Checks if body diff changes should be ignored.

  ## Ignore Conditions

    - `ignore_all` is set to true
    - `ignore_value_changes` is true AND only value changes exist (no added/removed fields)
    - `ignore_structural_changes` is true AND only structural changes exist (no value changes)
    - Both `ignore_value_changes` and `ignore_structural_changes` are true
    - Size change is below the threshold
    - All changed fields match ignored field patterns
    - No actual body changes exist

  """
  @spec body_diff_ignored?(map(), map()) :: boolean()
  def body_diff_ignored?(rules, diff_result) do
    body_rules = Map.get(rules, "body", %{})
    diff_summary = Map.get(diff_result, :diff_summary, %{})
    response_diff = Map.get(diff_result, :response_diff, "")

    cond do
      # If ignore_all is true, ignore all body changes
      body_rules["ignore_all"] == true ->
        true

      # If there's no body diff, nothing to ignore
      is_nil(response_diff) or response_diff == "" or response_diff == "Binary content unchanged" ->
        true

      # If the diff text contains no actual changes (no + or - lines), bodies are identical
      no_actual_diff_changes?(response_diff) ->
        true

      # Check granular ignore options (value changes vs structural changes)
      granular_body_changes_ignored?(body_rules, diff_summary) ->
        true

      # Check size change threshold
      below_size_threshold?(body_rules, diff_summary) ->
        true

      # Check if all changed fields are in ignored patterns
      all_fields_ignored?(body_rules, response_diff, diff_summary) ->
        true

      # Body changes exist and are not ignored
      true ->
        false
    end
  end

  @doc """
  Checks if granular body changes are ignored based on granular ignore options.

  Returns true if all changes in the diff are covered by the enabled ignore options:
  - `ignore_value_changes` covers fields_changed (existing fields with different values)
  - `ignore_structural_changes` covers fields_added/removed (object fields added or removed)
  - `ignore_array_length_changes` covers array_items_added/removed (array items added or removed)

  All three options together cover everything. Any combination works if it covers all present changes.
  """
  @spec granular_body_changes_ignored?(map(), map()) :: boolean()
  def granular_body_changes_ignored?(body_rules, diff_summary) do
    ignore_value_changes = body_rules["ignore_value_changes"] == true
    ignore_structural_changes = body_rules["ignore_structural_changes"] == true
    ignore_array_length_changes = body_rules["ignore_array_length_changes"] == true

    # If no granular options are enabled, this function can't ignore anything
    if not ignore_value_changes and not ignore_structural_changes and
         not ignore_array_length_changes do
      false
    else
      # Extract change counts (try both atom and string keys for compatibility)
      fields_added =
        Map.get(diff_summary, :fields_added) || Map.get(diff_summary, "fields_added", 0)

      fields_removed =
        Map.get(diff_summary, :fields_removed) || Map.get(diff_summary, "fields_removed", 0)

      fields_changed =
        Map.get(diff_summary, :fields_changed) || Map.get(diff_summary, "fields_changed", 0)

      array_items_added =
        Map.get(diff_summary, :array_items_added) || Map.get(diff_summary, "array_items_added", 0)

      array_items_removed =
        Map.get(diff_summary, :array_items_removed) ||
          Map.get(diff_summary, "array_items_removed", 0)

      content_type =
        Map.get(diff_summary, :content_type) || Map.get(diff_summary, "content_type", "unknown")

      # For text content: 1 line added + 1 line removed = value change (not structural)
      # This handles single-line text where the value changed (e.g., "11" -> "134039")
      is_text_value_change =
        content_type == "text" and fields_added == 1 and fields_removed == 1 and
          fields_changed == 0

      # Determine what types of changes exist
      has_value_changes = fields_changed > 0 or is_text_value_change

      has_structural_changes =
        (fields_added > 0 or fields_removed > 0) and not is_text_value_change

      has_array_length_changes = array_items_added > 0 or array_items_removed > 0

      # If no changes are detected in the summary, we can't claim to cover them
      # (the diff might still have content that we can't categorize)
      if not has_value_changes and not has_structural_changes and not has_array_length_changes do
        false
      else
        # Check if each type of change is covered
        value_changes_covered = not has_value_changes or ignore_value_changes
        structural_changes_covered = not has_structural_changes or ignore_structural_changes
        array_length_changes_covered = not has_array_length_changes or ignore_array_length_changes

        # All changes must be covered for the diff to be ignored
        value_changes_covered and structural_changes_covered and array_length_changes_covered
      end
    end
  end

  @doc """
  Checks if header diff changes should be ignored.

  ## Ignore Conditions

    - `ignore_all` is set to true (ignores all header changes)
    - `ignore_value_changes` is true AND only value changes exist (no added/removed headers)
    - All changed headers are in the ignored list
    - All changed headers match ignored patterns (wildcards)
    - No header changes exist

  """
  @spec headers_diff_ignored?(map(), map()) :: boolean()
  def headers_diff_ignored?(rules, diff_result) do
    header_rules = Map.get(rules, "headers", %{})
    headers_diff = Map.get(diff_result, :headers_diff, %{})

    # If no header changes, nothing to check
    if headers_diff == %{} or headers_diff == nil do
      true
    else
      cond do
        # If ignore_all is true, ignore all header changes
        header_rules["ignore_all"] == true ->
          true

        # If ignore_value_changes is true, check if all changes are value changes
        header_rules["ignore_value_changes"] == true and
            all_headers_are_value_changes?(headers_diff) ->
          true

        true ->
          # Fall back to individual header checks
          ignored_headers = Map.get(header_rules, "ignored", [])
          ignored_patterns = Map.get(header_rules, "ignored_patterns", [])

          changed_headers = Map.keys(headers_diff)

          # Check if ALL changed headers are covered by ignore rules
          Enum.all?(changed_headers, fn header ->
            change_info = Map.get(headers_diff, header, %{})
            change_type = get_change_type(change_info)

            header_explicitly_ignored?(header, change_type, ignored_headers) or
              header_matches_pattern?(header, ignored_patterns)
          end)
      end
    end
  end

  # Helper to check if all header changes are value changes (not added/removed)
  defp all_headers_are_value_changes?(headers_diff) do
    Enum.all?(headers_diff, fn {_header, change_info} ->
      change_type = get_change_type(change_info)
      change_type == "changed"
    end)
  end

  @doc """
  Checks if status code diff changes should be ignored.

  ## Ignore Conditions

    - `ignore_changes` is set to true
    - Both old and new status codes are in `allowed_status_codes` list
    - The specific transition (from -> to) is in ignored_transitions
    - Status code did not change

  """
  @spec status_diff_ignored?(map(), map()) :: boolean()
  def status_diff_ignored?(rules, diff_result) do
    status_rules = Map.get(rules, "status_code", %{})
    status_changed = Map.get(diff_result, :status_code_changed, false)

    cond do
      # If status didn't change, nothing to ignore
      not status_changed ->
        true

      # If ignore_changes is true, ignore all status changes
      status_rules["ignore_changes"] == true ->
        true

      # Check if both old and new status are in allowed list
      both_status_codes_allowed?(status_rules, diff_result) ->
        true

      # Check if this specific transition is ignored
      transition_ignored?(status_rules, diff_result) ->
        true

      # Status changed and is not ignored
      true ->
        false
    end
  end

  # Check if both the old and new status codes are in the allowed list
  defp both_status_codes_allowed?(status_rules, diff_result) do
    allowed_codes = Map.get(status_rules, "allowed_status_codes", [])

    if allowed_codes == [] do
      false
    else
      old_status = Map.get(diff_result, :status_code_old)
      new_status = Map.get(diff_result, :status_code_new)

      old_status in allowed_codes and new_status in allowed_codes
    end
  end

  @doc """
  Adds an ignore rule to a test's ignored_diff_patterns.

  ## Parameters

    - `test` - The Test struct
    - `rule_type` - One of "body", "headers", or "status_code"
    - `rule` - The rule to add (structure depends on rule_type)

  ## Returns

    - Updated ignored_diff_patterns map

  """
  @spec add_ignore_rule(map(), String.t(), map()) :: map()
  def add_ignore_rule(test, rule_type, rule) do
    current_rules = get_ignore_rules(test)

    case rule_type do
      "body" ->
        add_body_ignore_rule(current_rules, rule)

      "headers" ->
        add_header_ignore_rule(current_rules, rule)

      "status_code" ->
        add_status_ignore_rule(current_rules, rule)

      _ ->
        current_rules
    end
  end

  @doc """
  Removes an ignore rule from a test's ignored_diff_patterns.

  ## Parameters

    - `test` - The Test struct
    - `rule_type` - One of "body", "headers", or "status_code"
    - `identifier` - The identifier for the rule to remove (path for body, name for headers)

  ## Returns

    - Updated ignored_diff_patterns map

  """
  @spec remove_ignore_rule(map(), String.t(), String.t()) :: map()
  def remove_ignore_rule(test, rule_type, identifier) do
    current_rules = get_ignore_rules(test)

    case rule_type do
      "body" ->
        remove_body_ignore_rule(current_rules, identifier)

      "headers" ->
        remove_header_ignore_rule(current_rules, identifier)

      "status_code" ->
        remove_status_ignore_rule(current_rules, identifier)

      _ ->
        current_rules
    end
  end

  # Private helper functions

  defp get_ignore_rules(%{ignored_diff_patterns: rules}) when is_map(rules), do: rules
  defp get_ignore_rules(_), do: %{}

  # Check if the diff text contains no actual changes (no + or - lines)
  # This detects when bodies are identical but the diff still contains unchanged content
  defp no_actual_diff_changes?(response_diff) when is_binary(response_diff) do
    lines = String.split(response_diff, "\n")

    # Count lines that indicate actual changes
    has_additions = Enum.any?(lines, fn line -> String.starts_with?(line, "+ ") end)
    has_removals = Enum.any?(lines, fn line -> String.starts_with?(line, "- ") end)

    # If there are no additions or removals, the bodies are identical
    not has_additions and not has_removals
  end

  defp no_actual_diff_changes?(_), do: false

  defp below_size_threshold?(body_rules, diff_summary) do
    threshold = body_rules["ignored_size_change_threshold"]
    size_change = abs(Map.get(diff_summary, :size_change_bytes, 0))

    threshold != nil and is_number(threshold) and size_change <= threshold
  end

  defp all_fields_ignored?(body_rules, response_diff, diff_summary) do
    ignored_patterns = Map.get(body_rules, "ignored_field_patterns", [])

    # If no patterns are configured, fields are not ignored
    if ignored_patterns == [] do
      false
    else
      # For JSON content, try to identify changed fields from the diff
      content_type = Map.get(diff_summary, :content_type, "unknown")

      if content_type == "json" do
        # Extract field paths from the diff and check against patterns
        changed_fields = extract_changed_fields_from_diff(response_diff)

        if changed_fields == [] do
          # Couldn't extract fields, don't ignore
          false
        else
          # Check if all changed fields match ignored patterns
          Enum.all?(changed_fields, fn field ->
            field_matches_ignored_pattern?(field, ignored_patterns)
          end)
        end
      else
        # For non-JSON content, we can't do field-level matching
        false
      end
    end
  end

  defp extract_changed_fields_from_diff(diff_text) when is_binary(diff_text) do
    # Extract field names from diff lines that start with + or -
    # This is a simple heuristic for JSON diffs
    diff_text
    |> String.split("\n")
    |> Enum.filter(fn line ->
      String.starts_with?(line, "+ ") or String.starts_with?(line, "- ")
    end)
    |> Enum.flat_map(fn line ->
      # Try to extract JSON key from line like '+ "key": value' or '- "key": value'
      case Regex.run(~r/^\s*[+-]\s*"([^"]+)":\s*/, line) do
        [_, key] -> [key]
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  defp extract_changed_fields_from_diff(_), do: []

  defp field_matches_ignored_pattern?(field, ignored_patterns) do
    Enum.any?(ignored_patterns, fn pattern_config ->
      pattern = pattern_config["path"] || ""
      matches_json_path_pattern?(field, pattern)
    end)
  end

  defp matches_json_path_pattern?(field, pattern) do
    # Support basic JSON path patterns:
    # - Exact match: "fieldname" or "$.fieldname"
    # - Nested match: "$.parent.child"
    # - Wildcard: "$.*.timestamp" or "$[*].id"
    pattern_normalized = normalize_json_path(pattern)
    field_normalized = normalize_json_path(field)

    cond do
      # Exact match
      pattern_normalized == field_normalized ->
        true

      # Pattern ends with the field (for nested paths)
      String.ends_with?(pattern_normalized, ".#{field_normalized}") ->
        true

      # Wildcard matching
      String.contains?(pattern_normalized, "*") ->
        wildcard_to_regex(pattern_normalized)
        |> Regex.match?(field_normalized)

      true ->
        false
    end
  end

  defp normalize_json_path(path) when is_binary(path) do
    path
    |> String.trim_leading("$.")
    |> String.trim_leading("$")
  end

  defp normalize_json_path(_), do: ""

  defp wildcard_to_regex(pattern) do
    pattern
    |> Regex.escape()
    |> String.replace("\\*", ".*")
    |> then(&Regex.compile!("^#{&1}$"))
  end

  defp get_change_type(%{change: change}) when is_binary(change), do: change
  defp get_change_type(%{"change" => change}) when is_binary(change), do: change
  defp get_change_type(_), do: "changed"

  defp header_explicitly_ignored?(header, change_type, ignored_headers) do
    header_lower = String.downcase(to_string(header))

    Enum.any?(ignored_headers, fn ignored ->
      ignored_name = String.downcase(ignored["name"] || "")
      change_types = ignored["change_types"] || ["added", "removed", "changed"]

      ignored_name == header_lower and change_type in change_types
    end)
  end

  defp header_matches_pattern?(header, ignored_patterns) do
    header_lower = String.downcase(to_string(header))

    Enum.any?(ignored_patterns, fn pattern_config ->
      pattern = pattern_config["pattern"] || ""
      pattern_lower = String.downcase(pattern)

      cond do
        # Wildcard pattern (e.g., "x-trace-*")
        String.contains?(pattern_lower, "*") ->
          regex =
            pattern_lower
            |> Regex.escape()
            |> String.replace("\\*", ".*")
            |> then(&Regex.compile!("^#{&1}$"))

          Regex.match?(regex, header_lower)

        # Exact match
        true ->
          pattern_lower == header_lower
      end
    end)
  end

  defp transition_ignored?(status_rules, diff_result) do
    ignored_transitions = Map.get(status_rules, "ignored_transitions", [])
    old_status = Map.get(diff_result, :status_code_old)
    new_status = Map.get(diff_result, :status_code_new)

    Enum.any?(ignored_transitions, fn transition ->
      from = transition["from"]
      to = transition["to"]

      from == old_status and to == new_status
    end)
  end

  # Rule modification helpers

  defp add_body_ignore_rule(rules, rule) do
    body_rules = Map.get(rules, "body", %{})

    updated_body =
      cond do
        rule["ignore_all"] == true ->
          Map.put(body_rules, "ignore_all", true)

        rule["ignore_value_changes"] == true ->
          Map.put(body_rules, "ignore_value_changes", true)

        rule["ignore_structural_changes"] == true ->
          Map.put(body_rules, "ignore_structural_changes", true)

        rule["ignore_array_length_changes"] == true ->
          Map.put(body_rules, "ignore_array_length_changes", true)

        rule["path"] != nil ->
          current_patterns = Map.get(body_rules, "ignored_field_patterns", [])
          new_pattern = %{"path" => rule["path"], "reason" => rule["reason"] || "User ignored"}
          Map.put(body_rules, "ignored_field_patterns", current_patterns ++ [new_pattern])

        rule["size_threshold"] != nil ->
          Map.put(body_rules, "ignored_size_change_threshold", rule["size_threshold"])

        true ->
          body_rules
      end

    Map.put(rules, "body", updated_body)
  end

  defp add_header_ignore_rule(rules, rule) do
    header_rules = Map.get(rules, "headers", %{})

    updated_headers =
      cond do
        rule["ignore_all"] == true ->
          Map.put(header_rules, "ignore_all", true)

        rule["ignore_value_changes"] == true ->
          Map.put(header_rules, "ignore_value_changes", true)

        rule["pattern"] != nil ->
          current_patterns = Map.get(header_rules, "ignored_patterns", [])

          new_pattern = %{
            "pattern" => rule["pattern"],
            "reason" => rule["reason"] || "User ignored"
          }

          Map.put(header_rules, "ignored_patterns", current_patterns ++ [new_pattern])

        rule["name"] != nil ->
          current_ignored = Map.get(header_rules, "ignored", [])

          new_ignored = %{
            "name" => rule["name"],
            "change_types" => rule["change_types"] || ["added", "removed", "changed"],
            "reason" => rule["reason"] || "User ignored"
          }

          Map.put(header_rules, "ignored", current_ignored ++ [new_ignored])

        true ->
          header_rules
      end

    Map.put(rules, "headers", updated_headers)
  end

  defp add_status_ignore_rule(rules, rule) do
    status_rules = Map.get(rules, "status_code", %{})

    updated_status =
      cond do
        rule["ignore_changes"] == true ->
          Map.put(status_rules, "ignore_changes", true)

        rule["add_allowed_status_code"] != nil ->
          current_allowed = Map.get(status_rules, "allowed_status_codes", [])
          new_code = rule["add_allowed_status_code"]

          if new_code in current_allowed do
            status_rules
          else
            Map.put(status_rules, "allowed_status_codes", current_allowed ++ [new_code])
          end

        rule["set_allowed_status_codes"] != nil ->
          # Replace the entire list
          Map.put(status_rules, "allowed_status_codes", rule["set_allowed_status_codes"])

        rule["from"] != nil and rule["to"] != nil ->
          current_transitions = Map.get(status_rules, "ignored_transitions", [])

          new_transition = %{
            "from" => rule["from"],
            "to" => rule["to"],
            "reason" => rule["reason"] || "User ignored"
          }

          Map.put(status_rules, "ignored_transitions", current_transitions ++ [new_transition])

        true ->
          status_rules
      end

    Map.put(rules, "status_code", updated_status)
  end

  defp remove_body_ignore_rule(rules, identifier) do
    body_rules = Map.get(rules, "body", %{})

    updated_body =
      cond do
        identifier == "ignore_all" ->
          Map.put(body_rules, "ignore_all", false)

        identifier == "ignore_value_changes" ->
          Map.put(body_rules, "ignore_value_changes", false)

        identifier == "ignore_structural_changes" ->
          Map.put(body_rules, "ignore_structural_changes", false)

        identifier == "ignore_array_length_changes" ->
          Map.put(body_rules, "ignore_array_length_changes", false)

        identifier == "size_threshold" ->
          Map.delete(body_rules, "ignored_size_change_threshold")

        true ->
          # Remove by path
          current_patterns = Map.get(body_rules, "ignored_field_patterns", [])
          filtered = Enum.reject(current_patterns, fn p -> p["path"] == identifier end)
          Map.put(body_rules, "ignored_field_patterns", filtered)
      end

    Map.put(rules, "body", updated_body)
  end

  defp remove_header_ignore_rule(rules, identifier) do
    header_rules = Map.get(rules, "headers", %{})

    updated_headers =
      cond do
        identifier == "ignore_all" ->
          Map.put(header_rules, "ignore_all", false)

        identifier == "ignore_value_changes" ->
          Map.put(header_rules, "ignore_value_changes", false)

        # Check if it's a pattern (contains wildcard)
        String.contains?(identifier, "*") ->
          current_patterns = Map.get(header_rules, "ignored_patterns", [])
          filtered = Enum.reject(current_patterns, fn p -> p["pattern"] == identifier end)
          Map.put(header_rules, "ignored_patterns", filtered)

        true ->
          # It's a header name
          current_ignored = Map.get(header_rules, "ignored", [])
          filtered = Enum.reject(current_ignored, fn h -> h["name"] == identifier end)
          Map.put(header_rules, "ignored", filtered)
      end

    Map.put(rules, "headers", updated_headers)
  end

  defp remove_status_ignore_rule(rules, identifier) do
    status_rules = Map.get(rules, "status_code", %{})

    updated_status =
      cond do
        identifier == "ignore_changes" ->
          Map.put(status_rules, "ignore_changes", false)

        identifier == "allowed_status_codes" ->
          # Clear the entire allowed status codes list
          Map.delete(status_rules, "allowed_status_codes")

        String.starts_with?(identifier, "allowed:") ->
          # Remove a specific status code from allowed list (format: "allowed:200")
          code_str = String.replace_prefix(identifier, "allowed:", "")
          code = String.to_integer(code_str)
          current = Map.get(status_rules, "allowed_status_codes", [])
          filtered = Enum.reject(current, fn c -> c == code end)

          if filtered == [] do
            Map.delete(status_rules, "allowed_status_codes")
          else
            Map.put(status_rules, "allowed_status_codes", filtered)
          end

        true ->
          # Parse "from->to" format for transitions
          case String.split(identifier, "->") do
            [from_str, to_str] ->
              from = String.to_integer(from_str)
              to = String.to_integer(to_str)
              current = Map.get(status_rules, "ignored_transitions", [])
              filtered = Enum.reject(current, fn t -> t["from"] == from and t["to"] == to end)
              Map.put(status_rules, "ignored_transitions", filtered)

            _ ->
              status_rules
          end
      end

    Map.put(rules, "status_code", updated_status)
  end
end
