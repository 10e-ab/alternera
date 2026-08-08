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
      Optimized compiled routing rules.
      Generated at: #{DateTime.utc_now() |> DateTime.to_iso8601()}
      Rules count: #{length(rules)}

      Matching delegates to ReactiveProxy.Proxy.RoutingRuleMatcher — the
      interpreted matcher — so compiled and interpreted evaluation agree by
      construction; the compiled win is skipping rule fetching and the baked
      has_rules_for_host?/1 fast path. The cascade applies each matched
      rule's request transformations before evaluating later rules, exactly
      like interpreted cascade evaluation.
      \"\"\"

      @rules_metadata #{code_literal(extract_rules_metadata(rules))}
      @sorted_rules_for_cascade #{code_literal(Enum.map(sorted_rules, &extract_rule_for_cascade/1))}

      def rules_metadata, do: @rules_metadata

      @doc "Returns whether rule execution should be recorded for this compiled version"
      def record_execution?, do: #{record_execution}

      #{generate_host_check_function(sorted_rules)}

      #{generate_evaluate_function()}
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
    Returns a list of matching rules (without the transformed request).

    Returns:
    - nil if no rules match
    - [rule1] for single match
    - [rule1, rule2, ...] for cascade (multiple matches with continue=true)
    """
    def evaluate(request) do
      case do_cascade(request) do
        {_request, []} -> nil
        {_request, rules} -> rules
      end
    end

    @doc """
    Evaluates a request against compiled routing rules, interleaving request
    transformations between matches like the interpreted cascade does.

    Returns nil if no rules match, or `{transformed_request, rules}` — the
    caller must NOT re-apply request transformations.
    """
    def evaluate_cascade(request) do
      case do_cascade(request) do
        {_request, []} -> nil
        {transformed_request, rules} -> {transformed_request, rules}
      end
    end

    # Collects all matching rules, respecting the continue flag.
    # Rules are evaluated in priority order (lower priority = higher
    # precedence); when a rule with continue=false matches, the cascade
    # stops. Matching delegates to the interpreted RoutingRuleMatcher, and
    # each matched rule's request transformations are applied before later
    # rules are evaluated — both exactly like interpreted evaluation.
    defp do_cascade(request) do
      Enum.reduce_while(@sorted_rules_for_cascade, {request, []}, fn rule, {req, acc} ->
        if ReactiveProxy.Proxy.RoutingRuleMatcher.compiled_rule_matches?(
             rule["host_pattern"],
             rule["conditions"],
             req
           ) do
          matched_rule = %{
            rule_id: rule["id"],
            rule_name: rule["name"] || "",
            priority: rule["priority"] || 100,
            continue: rule["continue"] == true,
            request_transformations: rule["request_transformations"] || [],
            response_transformations: rule["response_transformations"] || [],
            metadata: %{}
          }

          next_req =
            ReactiveProxy.Proxy.RoutingRuleTransformer.apply_request_transformations(req, [
              %{request_transformations: matched_rule.request_transformations}
            ])

          new_acc = acc ++ [matched_rule]

          if matched_rule.continue do
            {:cont, {next_req, new_acc}}
          else
            {:halt, {next_req, new_acc}}
          end
        else
          {:cont, {req, acc}}
        end
      end)
    end
    '''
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

  # Generate the has_rules_for_host? function with pattern checks.
  #
  # The interpreted matcher compiles exact host patterns into anchored
  # case-INSENSITIVE regexes, so the baked exact check must also be
  # case-insensitive — a case-sensitive literal clause would report "no
  # rules" for a host an actual rule matches, and that false negative gets
  # cached upstream.
  defp generate_host_pattern_checks(host_patterns) do
    # Separate patterns into exact matches and wildcards/regex
    {exact_patterns, wildcard_patterns} =
      Enum.split_with(host_patterns, &exact_pattern?/1)

    exact_hosts =
      exact_patterns
      # Remove port from pattern for host-only matching
      |> Enum.map(&extract_host_from_pattern/1)
      |> Enum.map(&String.downcase/1)
      |> Enum.uniq()

    regex_patterns =
      wildcard_patterns
      |> Enum.map(&pattern_to_regex/1)
      |> Enum.reject(&is_nil/1)

    checks =
      [exact_host_check(exact_hosts), regex_host_check(regex_patterns)]
      |> Enum.reject(&is_nil/1)

    doc = ~s'''
    @doc """
    Checks if any rule's host_pattern could match the given host.
    Returns true if there are potentially matching rules, false otherwise.
    """
    '''

    case checks do
      [] ->
        doc <> "def has_rules_for_host?(_host), do: false"

      parts ->
        doc <>
          """
          def has_rules_for_host?(host) when is_binary(host) do
            #{Enum.join(parts, " or\n    ")}
          end

          def has_rules_for_host?(_), do: false
          """
    end
  end

  defp exact_host_check([]), do: nil

  defp exact_host_check(exact_hosts) do
    "String.downcase(host) in #{code_literal(exact_hosts)}"
  end

  defp regex_host_check([]), do: nil

  defp regex_host_check(regex_patterns) do
    """
    Enum.any?(#{code_literal(regex_patterns)}, fn pattern ->
        case Regex.compile(pattern, "i") do
          {:ok, regex} -> Regex.match?(regex, host)
          _ -> false
        end
      end)\
    """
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
