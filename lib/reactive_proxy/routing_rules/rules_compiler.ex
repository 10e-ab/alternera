defmodule ReactiveProxy.RoutingRules.RulesCompiler do
  @moduledoc """
  Compiler that generates optimized pattern-matching based routing rules.

  This compiler generates multiple function clauses with pattern matching
  and guards instead of a single cond statement, resulting in much faster
  execution due to BEAM's optimized pattern matching.
  """

  require Logger

  # Feature 024 / FR-027 / T064: body-mutating transformations are
  # retired. Refused at the changeset layer
  # (`ReactiveProxy.RoutingRules.Transformation.refuse_body_mutation/1`)
  # so well-behaved writers can't save them. Re-checked here as
  # defense-in-depth — a direct Repo write or a not-yet-migrated
  # historical rule would still be caught at compile time.
  @body_mutating_dotted_types ~w(body.replace body.append body.prepend
                                 body.regex_replace body.json_set
                                 body.json_remove body.json_merge)
  @body_mutating_xml_types ~w(xml_set xml_remove xml_add_element xml_set_attribute)
  @body_mutating_actions ~w(replace append prepend regex_replace)

  def compile_rules(tenant_id, rules, opts \\ []) do
    version = Keyword.fetch!(opts, :version)
    include_source = Keyword.get(opts, :include_source, true)
    compiler_options = Keyword.get(opts, :compiler_options, %{})

    start_time = System.monotonic_time(:microsecond)

    with :ok <- refuse_body_mutating_rules(tenant_id, rules) do
      do_compile_rules(tenant_id, rules, version, include_source, compiler_options, start_time)
    end
  end

  defp refuse_body_mutating_rules(tenant_id, rules) do
    offending =
      rules
      |> Enum.flat_map(&extract_transformations/1)
      |> Enum.filter(&body_mutating?/1)

    case offending do
      [] ->
        :ok

      [first | _] ->
        descriptor = describe_offending_transformation(first)

        Logger.error(
          "Refusing to compile rules for tenant #{tenant_id}: body-mutating " <>
            "transformation present (#{descriptor}). Body-mutating ops are " <>
            "retired (feature 024 / FR-027) — see docs/BODY_MUTATION_DEPRECATION.md."
        )

        {:error,
         "Body-mutating transformations are retired (feature 024 / FR-027). " <>
           "Refused: #{descriptor}. See docs/BODY_MUTATION_DEPRECATION.md."}
    end
  end

  defp extract_transformations(rule) do
    request = rule["request_transformations"] || rule[:request_transformations] || []
    response = rule["response_transformations"] || rule[:response_transformations] || []
    request ++ response
  end

  defp body_mutating?(transformation) do
    type = transformation["type"] || transformation[:type]
    action = transformation["action"] || transformation[:action]

    body_mutating_type_action?(type, action)
  end

  defp body_mutating_type_action?(type, _action)
       when is_binary(type) and type in @body_mutating_dotted_types,
       do: true

  defp body_mutating_type_action?(type, _action)
       when is_binary(type) and type in @body_mutating_xml_types,
       do: true

  defp body_mutating_type_action?("body", action)
       when is_binary(action) and action in @body_mutating_actions,
       do: true

  defp body_mutating_type_action?(_type, _action), do: false

  defp describe_offending_transformation(transformation) do
    type = transformation["type"] || transformation[:type] || "<no type>"
    action = transformation["action"] || transformation[:action]

    if action, do: "type=#{type} action=#{action}", else: "type=#{type}"
  end

  defp do_compile_rules(tenant_id, rules, version, include_source, compiler_options, start_time) do
    module_name = module_name_for_tenant(tenant_id, version)
    source_code = generate_optimized_module(module_name, rules, compiler_options)

    case Code.compile_string(source_code, "#{module_name}.ex") do
      [{^module_name, bytecode}] ->
        compilation_time = System.monotonic_time(:microsecond) - start_time

        metadata = %{
          tenant_id: tenant_id,
          version: version,
          rules_count: length(rules),
          compilation_time_us: compilation_time,
          compiled_at: DateTime.utc_now(),
          optimized: true
        }

        result = %{
          module_name: module_name,
          bytecode: bytecode,
          metadata: metadata
        }

        result =
          if include_source do
            Map.put(result, :source, source_code)
          else
            result
          end

        Logger.info(
          "Compiled optimized routing rules for tenant #{tenant_id} v#{version} in #{compilation_time}ms"
        )

        {:ok, result}

      [] ->
        {:error, "No modules generated during compilation"}

      _multiple ->
        {:error, "Multiple modules generated during compilation"}
    end
  rescue
    error ->
      Logger.error("Compilation failed for tenant #{tenant_id}: #{inspect(error)}")
      {:error, "Compilation error: #{inspect(error)}"}
  end

  def module_name_for_tenant(tenant_id, version) do
    # Handle both binary UUIDs and string UUIDs
    tenant_id_string =
      case tenant_id do
        <<_::binary-16>> ->
          # Convert binary UUID to string
          Ecto.UUID.load!(tenant_id)

        str when is_binary(str) ->
          str
      end

    clean_tenant_id = String.replace(tenant_id_string, "-", "")
    Module.concat([ReactiveProxy.CompiledRules, :"Tenant#{clean_tenant_id}_v#{version}"])
  end

  defp generate_optimized_module(module_name, rules, compiler_options) do
    sorted_rules =
      rules
      |> Enum.filter(&(&1["enabled"] != false))
      |> Enum.sort_by(&(&1["priority"] || 100))

    # Extract compiler options for embedding
    record_execution = get_compiler_option(compiler_options, :record_execution, true)

    """
    defmodule #{module_name} do
      @moduledoc \"\"\"
      Optimized compiled routing rules using pattern matching.
      Generated at: #{DateTime.utc_now() |> DateTime.to_iso8601()}
      Rules count: #{length(rules)}

      Note: This module returns matched rules WITHOUT applying transformations.
      The caller (RuleEvaluator) is responsible for applying transformations
      using RoutingRuleTransformer for full feature parity with interpreted mode.
      \"\"\"

      @rules_metadata #{code_literal(extract_rules_metadata(rules))}
      @sorted_rules_for_cascade #{code_literal(Enum.map(sorted_rules, &extract_rule_for_cascade/1))}

      def rules_metadata, do: @rules_metadata

      @doc "Returns whether rule execution should be recorded for this compiled version"
      def record_execution?, do: #{record_execution}

      #{generate_host_check_function(sorted_rules)}

      #{generate_evaluate_function()}

      #{generate_cascade_functions()}

      #{generate_helper_functions()}
    end
    """
  end

  # Helper to get compiler option supporting both atom and string keys
  defp get_compiler_option(opts, key, default) when is_atom(key) do
    Map.get(opts, key) || Map.get(opts, Atom.to_string(key), default)
  end

  # Render a value as an Elixir literal for inclusion in generated source.
  # printable_limit must be :infinity: the default (4096) truncates long strings
  # to `"..." <> ...`, which is not valid code and fails the whole compile.
  defp code_literal(value) do
    inspect(value, limit: :infinity, printable_limit: :infinity)
  end

  # Extract minimal rule data needed for cascade evaluation
  defp extract_rule_for_cascade(rule) do
    %{
      "id" => rule["id"],
      "name" => rule["name"],
      "priority" => rule["priority"] || 100,
      "continue" => rule["continue"] == true,
      "host_pattern" => rule["host_pattern"],
      "conditions" => rule["conditions"] || [],
      "request_transformations" => rule["request_transformations"] || [],
      "response_transformations" => rule["response_transformations"] || []
    }
  end

  defp extract_rules_metadata(rules) do
    # Use string keys to avoid keyword list syntax ambiguity in inspect output
    Enum.map(rules, fn rule ->
      %{
        "id" => rule["id"],
        "name" => rule["name"],
        "host_pattern" => rule["host_pattern"],
        "priority" => rule["priority"] || 100,
        "enabled" => rule["enabled"] != false,
        "continue" => rule["continue"] == true,
        "metadata" => rule["metadata"] || %{}
      }
    end)
  end

  defp generate_evaluate_function do
    ~S'''
    @doc """
    Evaluates a request against compiled routing rules.
    Returns a list of matching rules (without applying transformations).
    The caller is responsible for applying transformations.

    Returns:
    - nil if no rules match
    - [rule1] for single match
    - [rule1, rule2, ...] for cascade (multiple matches with continue=true)
    """
    def evaluate(request) do
      method = request[:method] || "GET"
      path = request[:path] || "/"
      headers = request[:headers] || %{}
      scheme = request[:scheme] || "https"

      host = request[:host] || get_header(headers, "host") || "localhost"
      port = request[:port]

      host_with_port = if port do
        "#{host}:#{port}"
      else
        host
      end

      # Use cascade matching to collect all applicable rules
      case collect_matching_rules(method, path, host_with_port, headers, scheme) do
        [] -> nil
        rules -> rules
      end
    end
    '''
  end

  defp generate_cascade_functions do
    ~S'''
    # Collects all matching rules, respecting the continue flag.
    # Rules are evaluated in priority order (lower priority = higher precedence).
    # When a rule with continue=false matches, cascade stops.
    defp collect_matching_rules(method, path, host, headers, scheme) do
      Enum.reduce_while(@sorted_rules_for_cascade, [], fn rule, acc ->
        if rule_matches?(rule, method, path, host, headers, scheme) do
          matched_rule = %{
            rule_id: rule["id"],
            rule_name: rule["name"] || "",
            priority: rule["priority"] || 100,
            continue: rule["continue"] == true,
            request_transformations: rule["request_transformations"] || [],
            response_transformations: rule["response_transformations"] || [],
            metadata: %{}
          }

          new_acc = acc ++ [matched_rule]

          if rule["continue"] == true do
            {:cont, new_acc}
          else
            {:halt, new_acc}
          end
        else
          {:cont, acc}
        end
      end)
    end

    defp rule_matches?(rule, method, path, host, headers, scheme) do
      host_pattern = rule["host_pattern"] || "*"
      host_matches = case host_pattern do
        "*" -> true
        ".*" -> true
        "^.*$" -> true
        pattern -> host_pattern_matches?(host, pattern)
      end

      if host_matches do
        conditions = rule["conditions"] || []
        Enum.all?(conditions, fn condition ->
          evaluate_condition(condition, method, path, host, headers, scheme)
        end)
      else
        false
      end
    end

    defp evaluate_condition(%{"type" => "method", "value" => expected}, method, _path, _host, _headers, _scheme) do
      String.upcase(method) == String.upcase(expected)
    end

    defp evaluate_condition(%{"type" => "path", "operator" => op} = condition, _method, path, _host, _headers, _scheme) do
      # Support both "pattern" and "value" keys for path conditions
      pattern = condition["pattern"] || condition["value"]
      case op do
        "equals" -> path == pattern
        "starts_with" -> String.starts_with?(path, pattern || "")
        "ends_with" -> String.ends_with?(path, pattern || "")
        "contains" -> String.contains?(path, pattern || "")
        "regex" -> regex_matches?(path, pattern || "")
        "matches" -> regex_matches?(path, pattern || "")
        _ -> true
      end
    end

    defp evaluate_condition(%{"type" => "protocol", "value" => expected}, _method, _path, _host, _headers, scheme) do
      scheme == expected
    end

    defp evaluate_condition(%{"type" => "header_exists", "value" => header_name}, _method, _path, _host, headers, _scheme) do
      header_exists?(headers, header_name)
    end

    defp evaluate_condition(%{"type" => "header_equals", "name" => name, "value" => value}, _method, _path, _host, headers, _scheme) do
      get_header(headers, name) == value
    end

    # Support both "field", "name", "key" keys for header conditions (for compatibility with different formats)
    defp evaluate_condition(%{"type" => "header", "operator" => op} = condition, _method, _path, _host, headers, _scheme) do
      # Support multiple key formats: field, name, key, pattern (for compatibility)
      header_name = condition["field"] || condition["name"] || condition["key"] || condition["pattern"]
      value = condition["value"]
      header_value = get_header(headers, header_name)
      case op do
        "exists" -> header_value != nil
        "contains_key" -> header_value != nil  # header name is in "value" field for contains_key
        "equals" -> header_value == value
        "contains" -> header_value != nil and String.contains?(header_value, value || "")
        "starts_with" -> header_value != nil and String.starts_with?(header_value, value || "")
        "ends_with" -> header_value != nil and String.ends_with?(header_value, value || "")
        "regex" -> header_value != nil and regex_matches?(header_value, value || "")
        _ -> true
      end
    end

    # Handle "headers" (plural) with "contains_key" operator - header name is in the "value" field
    defp evaluate_condition(%{"type" => "headers", "operator" => "contains_key", "value" => header_name}, _method, _path, _host, headers, _scheme) do
      get_header(headers, header_name) != nil
    end

    # Also support "headers" type (plural) which some conditions use - convert to singular
    defp evaluate_condition(%{"type" => "headers"} = condition, method, path, host, headers, scheme) do
      evaluate_condition(Map.put(condition, "type", "header"), method, path, host, headers, scheme)
    end

    defp evaluate_condition(%{"type" => "query_param_exists", "value" => param_name}, _method, path, _host, _headers, _scheme) do
      query_param_exists?(path, param_name)
    end

    defp evaluate_condition(%{"type" => "query", "field" => field, "operator" => op} = condition, _method, path, _host, _headers, _scheme) do
      value = condition["value"] || condition["pattern"]
      query_params = parse_query_params(path)
      param_value = Map.get(query_params, field)

      case op do
        "exists" -> param_value != nil
        "equals" -> param_value == value
        "contains" -> param_value != nil and String.contains?(param_value, value)
        _ -> true
      end
    end

    defp evaluate_condition(_condition, _method, _path, _host, _headers, _scheme), do: true

    defp regex_matches?(string, pattern) do
      case Regex.compile(pattern, "i") do
        {:ok, regex} -> Regex.match?(regex, string)
        {:error, _} -> false
      end
    end

    defp parse_query_params(path) do
      case URI.parse(path) do
        %URI{query: nil} -> %{}
        %URI{query: query} -> URI.decode_query(query)
      end
    end
    '''
  end

  defp generate_helper_functions do
    """
    # Helper functions for guards and conditions

    defp host_pattern_matches?(host, pattern) when is_binary(host) and is_binary(pattern) do
      case Regex.compile(pattern, "i") do
        {:ok, regex} -> Regex.match?(regex, host)
        {:error, _} -> false
      end
    end

    defp host_pattern_matches?(_, _), do: false

    defp header_exists?(headers, name) do
      get_header(headers, name) != nil
    end

    defp get_header(headers, name) when is_list(headers) do
      name_lower = String.downcase(name)
      case Enum.find(headers, fn {key, _value} ->
        String.downcase(key) == name_lower
      end) do
        {_key, value} -> value
        nil -> nil
      end
    end

    defp get_header(headers, name) when is_map(headers) do
      name_lower = String.downcase(name)
      Enum.find_value(headers, fn {key, value} ->
        if String.downcase(to_string(key)) == name_lower, do: value
      end)
    end

    defp get_header(_headers, _name), do: nil

    defp query_param_exists?(path, param_name) do
      case URI.parse(path) do
        %URI{query: nil} -> false
        %URI{query: query} ->
          case URI.decode_query(query) do
            %{^param_name => _value} -> true
            _ -> false
          end
      end
    end
    """
  end

  # Generates the has_rules_for_host?/1 function that checks if ANY rule's
  # host_pattern matches a given host. This is used for the fast path to
  # skip rule evaluation entirely for hosts that don't match any pattern.
  defp generate_host_check_function(rules) do
    # Extract unique host patterns from enabled rules
    host_patterns =
      rules
      |> Enum.map(& &1["host_pattern"])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    # Check if we have a catch-all pattern
    has_catch_all = Enum.any?(host_patterns, &catch_all_pattern?/1)

    if has_catch_all do
      # If there's a catch-all pattern, all hosts have rules
      ~s'''
      @doc """
      Checks if any rule's host_pattern could match the given host.
      Returns true if there are potentially matching rules, false otherwise.
      """
      def has_rules_for_host?(_host), do: true
      '''
    else
      # Generate pattern-specific checks
      generate_host_pattern_checks(host_patterns)
    end
  end

  # Check if a pattern matches all hosts
  defp catch_all_pattern?("*"), do: true
  defp catch_all_pattern?(".*"), do: true
  defp catch_all_pattern?("^.*$"), do: true
  defp catch_all_pattern?(_), do: false

  # Generate the has_rules_for_host? function with pattern checks
  defp generate_host_pattern_checks(host_patterns) do
    # Separate patterns into exact matches and wildcards/regex
    {exact_patterns, wildcard_patterns} =
      Enum.split_with(host_patterns, &exact_pattern?/1)

    # Build the function clauses
    exact_clauses =
      Enum.map(exact_patterns, fn pattern ->
        # Remove port from pattern for host-only matching
        host_only = extract_host_from_pattern(pattern)
        "  def has_rules_for_host?(#{code_literal(host_only)}), do: true"
      end)

    # For wildcard/regex patterns, we need runtime regex matching
    wildcard_check =
      if Enum.empty?(wildcard_patterns) do
        ""
      else
        regex_patterns =
          wildcard_patterns
          |> Enum.map(&pattern_to_regex/1)
          |> Enum.reject(&is_nil/1)

        if Enum.empty?(regex_patterns) do
          ""
        else
          # Store compiled regexes as a module attribute
          """
            @host_pattern_regexes #{code_literal(regex_patterns)}

            def has_rules_for_host?(host) when is_binary(host) do
              Enum.any?(@host_pattern_regexes, fn pattern ->
                case Regex.compile(pattern, "i") do
                  {:ok, regex} -> Regex.match?(regex, host)
                  _ -> false
                end
              end)
            end
          """
        end
      end

    # Combine all clauses
    doc = ~s'''
    @doc """
    Checks if any rule's host_pattern could match the given host.
    Returns true if there are potentially matching rules, false otherwise.
    """
    '''

    clauses = Enum.join(exact_clauses, "\n")

    catch_all =
      if wildcard_check == "" do
        "  def has_rules_for_host?(_), do: false"
      else
        ""
      end

    doc <> clauses <> "\n" <> wildcard_check <> "\n" <> catch_all
  end

  # Check if a pattern is an exact match (no wildcards or regex)
  defp exact_pattern?(pattern) when is_binary(pattern) do
    not (String.contains?(pattern, "*") or String.starts_with?(pattern, "^"))
  end

  defp exact_pattern?(_), do: false

  # Extract host from pattern (remove port if present)
  defp extract_host_from_pattern(pattern) when is_binary(pattern) do
    case String.split(pattern, ":") do
      [host] -> host
      [host, _port] -> host
      _ -> pattern
    end
  end

  defp extract_host_from_pattern(pattern), do: pattern

  # Convert a wildcard pattern to a regex pattern string
  defp pattern_to_regex(pattern) when is_binary(pattern) do
    cond do
      # Already a regex pattern
      String.starts_with?(pattern, "^") ->
        pattern

      # Contains wildcards - convert to regex
      String.contains?(pattern, "*") ->
        # Escape regex special chars except *
        escaped =
          pattern
          |> String.replace(~r/([.+?^${}()|[\]\\])/, "\\\\\\1")
          # Convert * to regex .*
          |> String.replace("*", ".*")

        "^#{escaped}$"

      # Exact match - shouldn't reach here but handle anyway
      true ->
        nil
    end
  end

  defp pattern_to_regex(_), do: nil
end
