defmodule Alternera.Testing.IgnoreRuleMatcher do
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
      "ignore_whitespace" => false,           # Ignore indentation/spacing-only line changes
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

  alias Alternera.RegexCache
  alias Alternera.Testing.Assertions.IgnoreFields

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
  @spec should_ignore_candidate?(map(), map(), map() | nil) :: boolean()
  def should_ignore_candidate?(test, diff_result, tenant \\ nil) do
    rules = merge_ignore_rules(test, tenant)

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

  When `ignore_whitespace` is enabled the diff text is rewritten first (see
  `strip_whitespace_only_changes/1`), so every condition above is evaluated
  against the remaining, non-whitespace changes.
  """
  @spec body_diff_ignored?(map(), map()) :: boolean()
  def body_diff_ignored?(rules, diff_result) do
    body_rules = Map.get(rules, "body", %{})
    diff_summary = Map.get(diff_result, :diff_summary, %{})

    response_diff =
      diff_result
      |> Map.get(:response_diff, "")
      |> maybe_strip_whitespace_only_changes(body_rules)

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
    ignore_opts = extract_ignore_options(body_rules)

    if no_ignore_options_enabled?(ignore_opts) do
      false
    else
      change_counts = extract_change_counts(diff_summary)
      check_granular_changes_covered(change_counts, ignore_opts)
    end
  end

  defp extract_ignore_options(body_rules) do
    %{
      value: body_rules["ignore_value_changes"] == true,
      structural: body_rules["ignore_structural_changes"] == true,
      array_length: body_rules["ignore_array_length_changes"] == true
    }
  end

  defp no_ignore_options_enabled?(%{value: false, structural: false, array_length: false}),
    do: true

  defp no_ignore_options_enabled?(_), do: false

  defp extract_change_counts(diff_summary) do
    %{
      fields_added: get_count(diff_summary, :fields_added, "fields_added"),
      fields_removed: get_count(diff_summary, :fields_removed, "fields_removed"),
      fields_changed: get_count(diff_summary, :fields_changed, "fields_changed"),
      array_items_added: get_count(diff_summary, :array_items_added, "array_items_added"),
      array_items_removed: get_count(diff_summary, :array_items_removed, "array_items_removed"),
      content_type:
        Map.get(diff_summary, :content_type) || Map.get(diff_summary, "content_type", "unknown")
    }
  end

  defp get_count(summary, atom_key, string_key) do
    Map.get(summary, atom_key) || Map.get(summary, string_key, 0)
  end

  defp check_granular_changes_covered(counts, ignore_opts) do
    changes = categorize_changes(counts)

    if not changes.has_value and not changes.has_structural and not changes.has_array_length do
      false
    else
      changes_covered?(changes, ignore_opts)
    end
  end

  defp categorize_changes(counts) do
    is_text_value_change = text_value_change?(counts)

    %{
      has_value: counts.fields_changed > 0 or is_text_value_change,
      has_structural:
        (counts.fields_added > 0 or counts.fields_removed > 0) and not is_text_value_change,
      has_array_length: counts.array_items_added > 0 or counts.array_items_removed > 0
    }
  end

  defp changes_covered?(changes, ignore_opts) do
    value_covered = not changes.has_value or ignore_opts.value
    structural_covered = not changes.has_structural or ignore_opts.structural
    array_length_covered = not changes.has_array_length or ignore_opts.array_length

    value_covered and structural_covered and array_length_covered
  end

  defp text_value_change?(%{
         content_type: "text",
         fields_added: 1,
         fields_removed: 1,
         fields_changed: 0
       }),
       do: true

  defp text_value_change?(_), do: false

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

  @doc """
  Whether a single JSON body path is covered by the given (already merged)
  ignore rules — either by a structural blanket (`ignore_all`,
  `ignore_structural_changes`) or by an `ignored_field_patterns` entry.

  Used by the body-drift finding (feature 032): drift paths use the same
  ignore-rule syntax, so existing rules apply to them without translation.
  """
  @spec body_path_ignored?(String.t(), map() | nil) :: boolean()
  def body_path_ignored?(path, rules) when is_binary(path) do
    body_rules = Map.get(rules || %{}, "body", %{})

    body_rules["ignore_all"] == true or
      body_rules["ignore_structural_changes"] == true or
      field_matches_ignored_pattern?(path, Map.get(body_rules, "ignored_field_patterns", []))
  end

  @doc """
  Whether a change to the VALUE at a single JSON body path is covered by the
  given (already merged) ignore rules — `ignore_all`, `ignore_value_changes`
  or an `ignored_field_patterns` entry. Unlike `body_path_ignored?/2`, an
  `ignore_structural_changes` blanket does not cover a value change.
  """
  @spec body_value_path_ignored?(String.t(), map() | nil) :: boolean()
  def body_value_path_ignored?(path, rules) when is_binary(path) do
    body_rules = Map.get(rules || %{}, "body", %{})

    body_rules["ignore_all"] == true or
      body_rules["ignore_value_changes"] == true or
      field_matches_ignored_pattern?(path, Map.get(body_rules, "ignored_field_patterns", []))
  end

  @doc """
  Whether an `ignored_field_patterns` entry covers `path`, a path known from
  the root of the body. The functions above also take a pattern that *ends*
  with the path, since a path read out of a diff can lack its start; for a
  whole path that would let a rule for `$.order.id` cover a top-level `id`.
  """
  @spec whole_path_ignored?(String.t(), map() | nil) :: boolean()
  def whole_path_ignored?(path, rules) when is_binary(path) do
    field = normalize_json_path(path)

    (get_in(rules || %{}, ["body", "ignored_field_patterns"]) || [])
    |> Enum.any?(&covers_path?(field, normalize_json_path(&1["path"] || "")))
  end

  @doc """
  Indexes (0-based, into `String.split(diff, "\\n")`) of the changed lines
  of a JSON body diff whose field an `ignored_field_patterns` entry covers,
  so the review can mark them as ignored. Lines that name no key (a bare
  array element, a closing bracket) are never in the set.
  """
  @spec ignored_json_diff_lines(String.t() | nil, map() | nil) :: MapSet.t(non_neg_integer())
  def ignored_json_diff_lines(diff, rules) when is_binary(diff) do
    patterns = get_in(rules || %{}, ["body", "ignored_field_patterns"]) || []

    if patterns == [] do
      MapSet.new()
    else
      for {index, path} <- changed_json_fields_by_line(diff),
          field_matches_ignored_pattern?(path, patterns),
          into: MapSet.new(),
          do: index
    end
  end

  def ignored_json_diff_lines(_diff, _rules), do: MapSet.new()

  @doc """
  The changed fields of a JSON body diff that no `ignored_field_patterns`
  entry covers, as `$.`-rooted paths in diff order — what the review offers
  as one-click ignores.
  """
  @spec uncovered_json_diff_paths(String.t() | nil, map() | nil) :: [String.t()]
  def uncovered_json_diff_paths(diff, rules) when is_binary(diff) do
    patterns = get_in(rules || %{}, ["body", "ignored_field_patterns"]) || []

    for {_index, path} <- changed_json_fields_by_line(diff),
        not field_matches_ignored_pattern?(path, patterns),
        uniq: true,
        do: "$." <> path
  end

  def uncovered_json_diff_paths(_diff, _rules), do: []

  # Private helper functions

  defp get_ignore_rules(%{ignored_diff_patterns: rules}) when is_map(rules), do: rules
  defp get_ignore_rules(_), do: %{}

  @doc """
  Merges test-level and tenant-level ignore rules.

  Tenant-level rules are combined with test-level rules so that ignoring a header
  at the tenant level applies to all tests in that tenant.
  """
  def merge_ignore_rules(test, nil), do: get_ignore_rules(test)

  def merge_ignore_rules(test, tenant) do
    test_rules = get_ignore_rules(test)
    tenant_rules = get_ignore_rules(tenant)

    if tenant_rules == %{} do
      test_rules
    else
      deep_merge_rules(test_rules, tenant_rules)
    end
  end

  defp deep_merge_rules(test_rules, tenant_rules) do
    # Merge each category
    Enum.reduce(["body", "headers", "status_code"], test_rules, fn category, acc ->
      test_cat = Map.get(acc, category, %{})
      tenant_cat = Map.get(tenant_rules, category, %{})

      if tenant_cat == %{} do
        acc
      else
        merged = merge_category_rules(category, test_cat, tenant_cat)
        Map.put(acc, category, merged)
      end
    end)
  end

  defp merge_category_rules("headers", test_rules, tenant_rules) do
    # Merge boolean flags (tenant OR test = true)
    merged =
      test_rules
      |> maybe_merge_bool("ignore_all", tenant_rules)
      |> maybe_merge_bool("ignore_value_changes", tenant_rules)

    # Merge ignored header lists (union)
    test_ignored = Map.get(test_rules, "ignored", [])
    tenant_ignored = Map.get(tenant_rules, "ignored", [])

    merged_ignored =
      (test_ignored ++ tenant_ignored)
      |> Enum.uniq_by(fn r -> r["name"] end)

    merged =
      if merged_ignored != [] do
        Map.put(merged, "ignored", merged_ignored)
      else
        merged
      end

    # Merge ignored patterns (union)
    test_patterns = Map.get(test_rules, "ignored_patterns", [])
    tenant_patterns = Map.get(tenant_rules, "ignored_patterns", [])

    merged_patterns =
      (test_patterns ++ tenant_patterns)
      |> Enum.uniq_by(fn r -> r["pattern"] end)

    if merged_patterns != [] do
      Map.put(merged, "ignored_patterns", merged_patterns)
    else
      merged
    end
  end

  defp merge_category_rules("body", test_rules, tenant_rules) do
    test_rules
    |> maybe_merge_bool("ignore_all", tenant_rules)
    |> maybe_merge_bool("ignore_value_changes", tenant_rules)
    |> maybe_merge_bool("ignore_structural_changes", tenant_rules)
    |> maybe_merge_bool("ignore_array_length_changes", tenant_rules)
    |> maybe_merge_bool("ignore_whitespace", tenant_rules)
    |> merge_list_field("ignored_field_patterns", tenant_rules, "path")
    |> merge_list_field("ignored_xml_element_patterns", tenant_rules, "path")
    |> merge_list_field("ignored_text_line_patterns", tenant_rules, &text_line_pattern_key/1)
  end

  defp merge_category_rules("status_code", test_rules, tenant_rules) do
    merged =
      test_rules
      |> maybe_merge_bool("ignore_changes", tenant_rules)

    # Merge allowed_status_codes (union)
    test_codes = Map.get(test_rules, "allowed_status_codes", [])
    tenant_codes = Map.get(tenant_rules, "allowed_status_codes", [])
    merged_codes = Enum.uniq(test_codes ++ tenant_codes)

    merged =
      if merged_codes != [] do
        Map.put(merged, "allowed_status_codes", merged_codes)
      else
        merged
      end

    # Merge ignored_transitions (union)
    test_trans = Map.get(test_rules, "ignored_transitions", [])
    tenant_trans = Map.get(tenant_rules, "ignored_transitions", [])

    merged_trans =
      (test_trans ++ tenant_trans)
      |> Enum.uniq_by(fn t -> {t["from"], t["to"]} end)

    if merged_trans != [] do
      Map.put(merged, "ignored_transitions", merged_trans)
    else
      merged
    end
  end

  defp merge_category_rules(_, test_rules, _tenant_rules), do: test_rules

  defp text_line_pattern_key(%{"line" => line}) when not is_nil(line), do: {:line, line}
  defp text_line_pattern_key(%{"regex" => regex}) when is_binary(regex), do: {:regex, regex}
  defp text_line_pattern_key(_), do: :unknown

  defp maybe_merge_bool(rules, key, other_rules) do
    if rules[key] == true or other_rules[key] == true do
      Map.put(rules, key, true)
    else
      rules
    end
  end

  defp merge_list_field(rules, key, other_rules, uniq_key) do
    test_list = Map.get(rules, key, [])
    tenant_list = Map.get(other_rules, key, [])

    uniq_fun =
      case uniq_key do
        f when is_function(f, 1) -> f
        k when is_binary(k) -> fn r -> r[k] end
      end

    merged =
      (test_list ++ tenant_list)
      |> Enum.uniq_by(uniq_fun)

    if merged != [] do
      Map.put(rules, key, merged)
    else
      rules
    end
  end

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

  defp maybe_strip_whitespace_only_changes(response_diff, body_rules)
       when is_binary(response_diff) do
    if body_rules["ignore_whitespace"] == true do
      strip_whitespace_only_changes(response_diff)
    else
      response_diff
    end
  end

  defp maybe_strip_whitespace_only_changes(response_diff, _body_rules), do: response_diff

  @doc """
  Rewrites a diff so that whitespace-only changes read as unchanged.

  Removed and added lines arrive in runs (the differ emits all removals of a
  change block before its insertions). The two runs are paired up element-wise;
  a pair whose sides are equal after whitespace normalization collapses into a
  single context line (the new side is kept, so the indentation the JSON/XML
  path extractors walk stays intact). Unpaired leftovers survive unless they are
  blank, as do lone added or removed blank lines.

  Normalization follows `diff -b`: leading and trailing whitespace is dropped and
  internal whitespace runs collapse to a single space. Re-indentation, trailing
  spaces, CRLF-vs-LF and blank-line churn therefore compare equal, while any
  change to the non-whitespace characters does not.

  Note that `ignored_text_line_patterns` entries keyed by `"line"` count lines in
  the diff text, so with `ignore_whitespace` enabled they count lines in the
  rewritten diff.
  """
  @spec strip_whitespace_only_changes(String.t()) :: String.t()
  def strip_whitespace_only_changes(response_diff) when is_binary(response_diff) do
    response_diff
    |> String.split("\n")
    |> drop_whitespace_only_lines([])
    |> Enum.join("\n")
  end

  defp drop_whitespace_only_lines([], acc), do: Enum.reverse(acc)

  defp drop_whitespace_only_lines(["- " <> _ | _] = lines, acc) do
    {removed, rest} = take_prefixed(lines, "- ")
    {added, rest} = take_prefixed(rest, "+ ")

    drop_whitespace_only_lines(rest, collapse_change_block(removed, added, acc))
  end

  defp drop_whitespace_only_lines([line | rest], acc) do
    if blank_change_line?(line) do
      drop_whitespace_only_lines(rest, acc)
    else
      drop_whitespace_only_lines(rest, [line | acc])
    end
  end

  defp take_prefixed(lines, prefix) do
    {taken, rest} = Enum.split_while(lines, &String.starts_with?(&1, prefix))
    {Enum.map(taken, &String.replace_prefix(&1, prefix, "")), rest}
  end

  # `acc` is in reverse order, so a surviving pair pushes the removal first.
  defp collapse_change_block([], [], acc), do: acc

  defp collapse_change_block([old | removed], [new | added], acc) do
    acc =
      if normalize_whitespace(old) == normalize_whitespace(new) do
        ["  " <> new | acc]
      else
        ["+ " <> new, "- " <> old | acc]
      end

    collapse_change_block(removed, added, acc)
  end

  defp collapse_change_block([old | removed], [], acc) do
    collapse_change_block(removed, [], keep_unless_blank(acc, "- ", old))
  end

  defp collapse_change_block([], [new | added], acc) do
    collapse_change_block([], added, keep_unless_blank(acc, "+ ", new))
  end

  defp keep_unless_blank(acc, prefix, line) do
    if normalize_whitespace(line) == "", do: acc, else: [prefix <> line | acc]
  end

  defp blank_change_line?("+ " <> line), do: normalize_whitespace(line) == ""
  defp blank_change_line?(_), do: false

  defp normalize_whitespace(line) do
    line
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  # A structure-only diff (`Testing.StubDiff`) holds no size: its bodies
  # differ in shape, which a size threshold does not judge.
  defp below_size_threshold?(_body_rules, %{"comparison" => "structure"}), do: false

  defp below_size_threshold?(body_rules, diff_summary) do
    threshold = body_rules["ignored_size_change_threshold"]
    size_change = abs(Map.get(diff_summary, :size_change_bytes, 0))

    threshold != nil and is_number(threshold) and size_change <= threshold
  end

  defp all_fields_ignored?(body_rules, response_diff, diff_summary) do
    content_type =
      Map.get(diff_summary, :content_type) || Map.get(diff_summary, "content_type", "unknown")

    case content_type do
      "json" -> all_json_fields_ignored?(body_rules, response_diff)
      "xml" -> all_xml_elements_ignored?(body_rules, response_diff)
      "text" -> all_text_lines_ignored?(body_rules, response_diff)
      _ -> false
    end
  end

  defp all_json_fields_ignored?(body_rules, response_diff) do
    ignored_patterns = Map.get(body_rules, "ignored_field_patterns", [])

    if ignored_patterns == [] do
      false
    else
      changed_fields = extract_changed_fields_from_diff(response_diff)

      if changed_fields == [] do
        false
      else
        Enum.all?(changed_fields, fn field ->
          field_matches_ignored_pattern?(field, ignored_patterns)
        end)
      end
    end
  end

  defp all_xml_elements_ignored?(body_rules, response_diff) do
    ignored_patterns = Map.get(body_rules, "ignored_xml_element_patterns", [])

    if ignored_patterns == [] do
      false
    else
      changed_elements = extract_changed_elements_from_xml_diff(response_diff)

      if changed_elements == [] do
        false
      else
        Enum.all?(changed_elements, fn element ->
          field_matches_ignored_pattern?(element, ignored_patterns)
        end)
      end
    end
  end

  defp all_text_lines_ignored?(body_rules, response_diff) do
    ignored_patterns = Map.get(body_rules, "ignored_text_line_patterns", [])

    if ignored_patterns == [] do
      false
    else
      changed_lines = extract_changed_lines_from_diff(response_diff)

      if changed_lines == [] do
        false
      else
        Enum.all?(changed_lines, fn {line_no, content} ->
          text_line_matches_ignored_pattern?(line_no, content, ignored_patterns)
        end)
      end
    end
  end

  defp extract_changed_fields_from_diff(diff_text) when is_binary(diff_text) do
    # Extract full JSON paths for changed fields by tracking indentation context.
    # Pretty-printed JSON uses indentation to encode nesting, e.g.:
    #   "data": {
    #     "languages": [
    #       {
    # -       "language": "ace"
    # +       "language": "ab"
    #
    # We build a path stack from context lines, then prepend it to changed field names.
    # We also keep a "max stack" — the deepest stack seen so far — to handle cases where
    # context lines are omitted between distant changes in the same structure.
    diff_text
    |> changed_json_fields_by_line()
    |> Enum.map(fn {_index, path} -> path end)
    |> Enum.uniq()
  end

  defp extract_changed_fields_from_diff(_), do: []

  # `{line_index, path}` for every changed line of a JSON diff that names a
  # key, in diff order.
  defp changed_json_fields_by_line(diff_text) do
    lines = String.split(diff_text, "\n")

    {paths, _stack, _max_stack} =
      lines
      |> Enum.with_index()
      |> Enum.reduce({[], [], []}, fn {line, index}, {paths, stack, max_stack} ->
        content = String.replace_prefix(line, "+ ", "  ") |> String.replace_prefix("- ", "  ")
        indent = count_indent(content)
        is_changed = String.starts_with?(line, "+ ") or String.starts_with?(line, "- ")

        stack = trim_stack_to_indent(stack, max_stack, indent)

        case Regex.run(~r/^\s*"([^"]+)"\s*:\s*(.*)$/, content) do
          [_, key, rest] ->
            {new_paths, stack, max_stack} =
              process_json_key(key, rest, is_changed, indent, [], stack, max_stack)

            {Enum.map(new_paths, &{index, &1}) ++ paths, stack, max_stack}

          _ ->
            {paths, stack, max_stack}
        end
      end)

    Enum.reverse(paths)
  end

  defp trim_stack_to_indent(stack, max_stack, indent) do
    trimmed = Enum.drop_while(stack, fn {level, _} -> level >= indent end)

    if trimmed == [] and max_stack != [] do
      Enum.drop_while(max_stack, fn {level, _} -> level >= indent end)
    else
      trimmed
    end
  end

  defp process_json_key(key, _rest, true = _is_changed, _indent, paths, stack, max_stack) do
    parent_path = stack |> Enum.reverse() |> Enum.map_join(".", fn {_, k} -> k end)
    full_path = if parent_path == "", do: key, else: "#{parent_path}.#{key}"
    {[full_path | paths], stack, max_stack}
  end

  defp process_json_key(key, rest, false = _is_changed, indent, paths, stack, max_stack) do
    trimmed = String.trim(rest)

    if String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "[") do
      new_stack = [{indent, key} | stack]
      new_max = if length(new_stack) > length(max_stack), do: new_stack, else: max_stack
      {paths, new_stack, new_max}
    else
      {paths, stack, max_stack}
    end
  end

  defp count_indent(line) do
    byte_size(line) - byte_size(String.trim_leading(line))
  end

  # Extract dotted element paths from an XML diff. Tracks an open-tag stack
  # plus the name of any "in-progress" multi-line opening tag from context
  # lines. Changed lines that look like attributes (`name="..."`) inside an
  # in-progress opening tag are surfaced as `parent.attrName`. Changed text or
  # closing tags surface the innermost element's path.
  defp extract_changed_elements_from_xml_diff(diff_text) when is_binary(diff_text) do
    lines = String.split(diff_text, "\n")

    {paths, _stack, _opening} =
      Enum.reduce(lines, {[], [], nil}, fn line, {paths, stack, opening} ->
        is_changed = String.starts_with?(line, "+ ") or String.starts_with?(line, "- ")

        content =
          line
          |> String.replace_prefix("+ ", "")
          |> String.replace_prefix("- ", "")
          |> String.replace_prefix("  ", "")

        if is_changed do
          element = changed_xml_element_path(content, stack, opening)
          paths = if element, do: [element | paths], else: paths
          {paths, stack, opening}
        else
          {new_stack, new_opening} = update_xml_stack(content, stack, opening)
          {paths, new_stack, new_opening}
        end
      end)

    Enum.uniq(paths)
  end

  defp extract_changed_elements_from_xml_diff(_), do: []

  # Determine the path for a changed XML diff line.
  defp changed_xml_element_path(content, stack, opening) do
    trimmed = String.trim(content)

    cond do
      trimmed == "" ->
        nil

      # Attribute on its own line inside a multi-line opening tag.
      # Path is `<containing_element>.<attr_name>`. The opening element is
      # already on top of the stack, so we want the full stack-path + attr.
      opening != nil and Regex.match?(~r/^[A-Za-z_][\w\-.:]*\s*=/, trimmed) ->
        [_, attr] = Regex.run(~r/^([A-Za-z_][\w\-.:]*)\s*=/, trimmed)
        innermost_stack_path(stack) |> append_segment(attr)

      # Self-closing tag like <foo/>
      match = Regex.run(~r/^<([A-Za-z_][\w\-.:]*)[^>]*\/>/, trimmed) ->
        [_, name] = match
        join_xml_path(stack, name)

      # Opening tag (with optional inline close): <foo ...>...</foo> or <foo>
      match = Regex.run(~r/^<([A-Za-z_][\w\-.:]*)\b/, trimmed) ->
        [_, name] = match
        join_xml_path(stack, name)

      # Closing tag — attribute the change to the parent's innermost element
      Regex.match?(~r/^<\//, trimmed) ->
        innermost_stack_path(stack)

      # Text content between tags
      true ->
        innermost_stack_path(stack)
    end
  end

  defp append_segment(nil, segment), do: segment
  defp append_segment("", segment), do: segment
  defp append_segment(prefix, segment), do: prefix <> "." <> segment

  defp innermost_stack_path([]), do: nil

  defp innermost_stack_path(stack) do
    stack |> Enum.reverse() |> Enum.join(".")
  end

  defp join_xml_path([], name), do: name

  defp join_xml_path(stack, name) do
    (Enum.reverse(stack) ++ [name]) |> Enum.join(".")
  end

  # Track open/close tags from XML diff context lines.
  # `opening` is the name of an opening tag we've seen `<name` for but not yet
  # the closing `>` (multi-line opening tag with attributes on subsequent lines).
  defp update_xml_stack(content, stack, opening) do
    case opening do
      name when is_binary(name) ->
        cond do
          # Multi-line tag turned out to be self-closing (e.g. `... />`).
          # Pop the speculative push.
          Regex.match?(~r/\/>/, content) ->
            new_stack =
              case stack do
                [^name | rest] -> rest
                _ -> stack
              end

            {new_stack, nil}

          # Opening tag is now fully closed — keep stack, clear opening.
          String.contains?(content, ">") ->
            {stack, nil}

          # Still inside the opening tag (more attribute lines coming).
          true ->
            {stack, opening}
        end

      nil ->
        process_complete_tags(content, stack)
    end
  end

  # Process a context line with no in-progress opening: handle any complete
  # `<...>` tags, then detect a trailing partial opening if the line ends mid-tag.
  # Returns `{new_stack, opening_or_nil}`.
  defp process_complete_tags(content, stack) do
    trimmed = String.trim(content)

    new_stack =
      Regex.scan(~r/<\/?([A-Za-z_][\w\-.:]*)[^>]*?(\/?)>/, trimmed)
      |> Enum.reduce(stack, fn match, acc ->
        case match do
          [_full, _name, "/"] ->
            acc

          [full, name, ""] ->
            if String.starts_with?(full, "</") do
              case acc do
                [^name | rest] -> rest
                _ -> acc
              end
            else
              [name | acc]
            end
        end
      end)

    # Detect a partial opening tag at the tail of the line (after the last `>`).
    # If found, speculatively push it onto the stack and remember its name as
    # the in-progress opening.
    tail =
      case String.split(trimmed, ">") |> List.last() do
        nil -> ""
        s -> s
      end

    case Regex.run(~r/<([A-Za-z_][\w\-.:]*)\b[^>]*$/, tail) do
      [_, name] -> {[name | new_stack], name}
      _ -> {new_stack, nil}
    end
  end

  # Extract list of {line_number, content} for changed (`+`/`-`) lines from a diff.
  # Line numbers are 1-based and refer to the original diff text (including context).
  # Empty changed lines (typically a trailing-newline artifact from
  # ResponseDiffer's line-by-line algorithm) are dropped so they don't block
  # `all_text_lines_ignored?` from returning true.
  defp extract_changed_lines_from_diff(diff_text) when is_binary(diff_text) do
    diff_text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, idx} ->
      cond do
        String.starts_with?(line, "+ ") -> [{idx, String.replace_prefix(line, "+ ", "")}]
        String.starts_with?(line, "- ") -> [{idx, String.replace_prefix(line, "- ", "")}]
        true -> []
      end
    end)
    |> Enum.reject(fn {_idx, content} -> content == "" end)
  end

  defp extract_changed_lines_from_diff(_), do: []

  defp text_line_matches_ignored_pattern?(line_no, content, ignored_patterns) do
    Enum.any?(ignored_patterns, fn pattern_config ->
      cond do
        is_integer(pattern_config["line"]) ->
          pattern_config["line"] == line_no

        is_binary(pattern_config["regex"]) and pattern_config["regex"] != "" ->
          case Regex.compile(pattern_config["regex"]) do
            {:ok, regex} ->
              RegexCache.match_compiled?(regex, content)

            {:error, reason} ->
              Logger.warning(
                "[IgnoreRuleMatcher] Invalid regex in ignored_text_line_patterns: " <>
                  "#{inspect(pattern_config["regex"])} (#{inspect(reason)}) — pattern will never match"
              )

              false
          end

        true ->
          false
      end
    end)
  end

  defp field_matches_ignored_pattern?(field, ignored_patterns) do
    Enum.any?(ignored_patterns, fn pattern_config ->
      pattern = pattern_config["path"] || ""
      matches_json_path_pattern?(field, pattern)
    end)
  end

  defp matches_json_path_pattern?(field, pattern) do
    # Support basic JSON path patterns:
    # - Exact match: "fieldname" or "$.fieldname"
    # - Prefix match: "$.data" matches "data.languages.language"
    # - Nested match: "$.parent.child"
    # - Wildcard: "$.*.timestamp" or "$[*].id"
    # - Array notation is ignored on BOTH sides: "$.items[].price",
    #   "$.items[0].price" and "items.price" are the same path here.
    pattern_normalized = normalize_json_path(pattern)
    field_normalized = normalize_json_path(field)

    # Pattern ends with the field (for nested paths)
    String.ends_with?(pattern_normalized, ".#{field_normalized}") or
      covers_path?(field_normalized, pattern_normalized)
  end

  # Both normalized.
  defp covers_path?(field, pattern) do
    cond do
      # Exact match
      pattern == field ->
        true

      # Prefix match: pattern "data" matches field "data.languages.language"
      String.starts_with?(field, "#{pattern}.") ->
        true

      # Wildcard matching
      String.contains?(pattern, "*") ->
        pattern
        |> wildcard_to_regex()
        |> RegexCache.match_compiled?(field)

      true ->
        false
    end
  end

  # Two path vocabularies meet here and neither is going away, so both are
  # reduced to the same shape before comparing:
  #
  #   * the diff-derived fields (`extract_changed_fields_from_diff/1`) walk the
  #     pretty-printed key stack, so arrays contribute NO segment at all —
  #     "data.languages.language";
  #   * `Testing.BodyPaths` (the body-drift finding) collapses array indexes to
  #     "[]" — "$.data.languages[].language";
  #   * users hand-type "$.items[0].price".
  #
  # All three mean the same field, so array subscripts are stripped rather than
  # compared. Without this a rule written in the diff modal never covers the
  # drift finding's path (and vice versa), even though both write into the same
  # `ignored_field_patterns` list.
  defp normalize_json_path(path) when is_binary(path) do
    path
    # Resolves `$.` / `$`, and any quoted segment: `$.["@odata.etag"]` is ONE
    # key whose own dot belongs to the name. Paths are compared as flat strings
    # here, so the bare key is exactly the right shape — and both ignore boxes
    # end up accepting the same syntax.
    |> IgnoreFields.flatten_path()
    |> strip_array_subscripts()
  end

  defp normalize_json_path(_), do: ""

  defp strip_array_subscripts(path) do
    if String.contains?(path, "[") do
      path
      |> String.replace(~r/\[[^\]]*\]/, "")
      # Stripping "[…]" can leave an empty segment behind ("$[*].id" -> ".id",
      # "a[].b" -> "a.b" is already fine) — collapse those so the result is a
      # plain dotted path.
      |> String.split(".", trim: true)
      |> Enum.join(".")
    else
      path
    end
  end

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

      # Wildcard pattern (e.g., "x-trace-*")
      if String.contains?(pattern_lower, "*") do
        regex =
          pattern_lower
          |> Regex.escape()
          |> String.replace("\\*", ".*")
          |> then(&Regex.compile!("^#{&1}$"))

        RegexCache.match_compiled?(regex, header_lower)
      else
        # Exact match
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
    updated_body = apply_body_rule(body_rules, rule)
    Map.put(rules, "body", updated_body)
  end

  defp apply_body_rule(body_rules, %{"ignore_all" => true}),
    do: Map.put(body_rules, "ignore_all", true)

  defp apply_body_rule(body_rules, %{"ignore_value_changes" => true}),
    do: Map.put(body_rules, "ignore_value_changes", true)

  defp apply_body_rule(body_rules, %{"ignore_structural_changes" => true}),
    do: Map.put(body_rules, "ignore_structural_changes", true)

  defp apply_body_rule(body_rules, %{"ignore_array_length_changes" => true}),
    do: Map.put(body_rules, "ignore_array_length_changes", true)

  defp apply_body_rule(body_rules, %{"ignore_whitespace" => true}),
    do: Map.put(body_rules, "ignore_whitespace", true)

  defp apply_body_rule(body_rules, %{"path" => path} = rule) when not is_nil(path) do
    append_pattern(body_rules, "ignored_field_patterns", %{
      "path" => path,
      "reason" => rule["reason"] || "User ignored"
    })
  end

  defp apply_body_rule(body_rules, %{"xml_path" => xml_path} = rule) when not is_nil(xml_path) do
    append_pattern(body_rules, "ignored_xml_element_patterns", %{
      "path" => xml_path,
      "reason" => rule["reason"] || "User ignored"
    })
  end

  defp apply_body_rule(body_rules, %{"text_line" => line} = rule) when not is_nil(line) do
    append_pattern(body_rules, "ignored_text_line_patterns", %{
      "line" => line,
      "reason" => rule["reason"] || "User ignored"
    })
  end

  defp apply_body_rule(body_rules, %{"text_regex" => regex} = rule) when not is_nil(regex) do
    append_pattern(body_rules, "ignored_text_line_patterns", %{
      "regex" => regex,
      "reason" => rule["reason"] || "User ignored"
    })
  end

  defp apply_body_rule(body_rules, %{"size_threshold" => threshold}) when not is_nil(threshold),
    do: Map.put(body_rules, "ignored_size_change_threshold", threshold)

  defp apply_body_rule(body_rules, _rule), do: body_rules

  defp append_pattern(rules, key, pattern) do
    current = Map.get(rules, key, [])
    Map.put(rules, key, current ++ [pattern])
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
          add_named_header_rule(header_rules, rule)

        true ->
          header_rules
      end

    Map.put(rules, "headers", updated_headers)
  end

  # A rule naming one header. A rule of that name for one side only
  # (`"type"`, an every-run rule `PipelineTests` adds on save) and a new one
  # for another side or both: it now covers both. Any other rule of that
  # name: already ignored.
  defp add_named_header_rule(header_rules, rule) do
    current_ignored = Map.get(header_rules, "ignored", [])

    same_name = Enum.filter(current_ignored, &(&1["name"] == rule["name"]))

    cond do
      same_name != [] and Enum.all?(same_name, &one_sided?(&1, rule["type"])) ->
        widened =
          Enum.map(current_ignored, fn r ->
            if r["name"] == rule["name"], do: Map.delete(r, "type"), else: r
          end)

        Map.put(header_rules, "ignored", Enum.uniq(widened))

      same_name != [] ->
        header_rules

      true ->
        new_ignored = %{
          "name" => rule["name"],
          "change_types" => rule["change_types"] || ["added", "removed", "changed"],
          "reason" => rule["reason"] || "User ignored"
        }

        Map.put(header_rules, "ignored", current_ignored ++ [new_ignored])
    end
  end

  # Whether `existing` covers only a side `type` (nil: both) does not.
  defp one_sided?(%{"type" => side}, type) when is_binary(side), do: side != type
  defp one_sided?(_existing, _type), do: false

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
    updated_body = apply_body_removal(body_rules, identifier)
    Map.put(rules, "body", updated_body)
  end

  defp apply_body_removal(body_rules, "ignore_all"),
    do: Map.put(body_rules, "ignore_all", false)

  defp apply_body_removal(body_rules, "ignore_value_changes"),
    do: Map.put(body_rules, "ignore_value_changes", false)

  defp apply_body_removal(body_rules, "ignore_structural_changes"),
    do: Map.put(body_rules, "ignore_structural_changes", false)

  defp apply_body_removal(body_rules, "ignore_array_length_changes"),
    do: Map.put(body_rules, "ignore_array_length_changes", false)

  defp apply_body_removal(body_rules, "ignore_whitespace"),
    do: Map.put(body_rules, "ignore_whitespace", false)

  defp apply_body_removal(body_rules, "size_threshold"),
    do: Map.delete(body_rules, "ignored_size_change_threshold")

  defp apply_body_removal(body_rules, "xml:" <> path) do
    reject_pattern(body_rules, "ignored_xml_element_patterns", &(&1["path"] == path))
  end

  defp apply_body_removal(body_rules, "text_line:" <> line_str) do
    case Integer.parse(line_str) do
      {line_no, ""} ->
        reject_pattern(body_rules, "ignored_text_line_patterns", &(&1["line"] == line_no))

      _ ->
        body_rules
    end
  end

  defp apply_body_removal(body_rules, "text_regex:" <> regex) do
    reject_pattern(body_rules, "ignored_text_line_patterns", &(&1["regex"] == regex))
  end

  defp apply_body_removal(body_rules, identifier) do
    # Remove by path
    reject_pattern(body_rules, "ignored_field_patterns", &(&1["path"] == identifier))
  end

  defp reject_pattern(rules, key, predicate) do
    current = Map.get(rules, key, [])
    Map.put(rules, key, Enum.reject(current, predicate))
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
