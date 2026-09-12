defmodule ReactiveProxy.RoutingRules.RulesCompiler do
  @moduledoc """
  Compiler that generates optimized pattern-matching based routing rules.

  ## Matching strategy (semantic parity with interpreted matching)

  The generated module dispatches through a multi-clause `do_match` function
  whose clauses follow rule priority order — the BEAM's pattern-match
  compiler turns the clause heads into a decision tree instead of testing
  every rule in a loop. A head only encodes facts that are provably
  equivalent to what `ReactiveProxy.Proxy.RoutingRuleMatcher` computes:

    * exact host patterns (no `*`, not a `^`-anchored regex, ASCII) match a
      downcased host slot — the interpreted matcher compiles them to an
      anchored case-INSENSITIVE regex
    * an explicit port in the pattern matches the port slot
    * `path` equals/starts_with match a leading-slash-trimmed path slot,
      which is exactly the interpreted comparison (see `paths_equal?` and
      the `starts_with` clause — both reduce to the trimmed form)
    * single-value `method` conditions match the upcased method slot
    * `headers`/`query` equals conditions with a concrete value match a map
      pattern

  Everything else — regex/wildcard hosts, `matches`/`contains`/`regex`
  operators, client_ip, protocol, boolean, url conditions, any condition
  with `negate: true`, and unknown condition types (which the interpreted
  matcher treats as matching) — stays
  in the clause body and is delegated back to `RoutingRuleMatcher`, so
  compiled and interpreted evaluation agree by construction.

  ## Fallthrough and cascade

  A clause whose body checks fail must continue the scan, and a matched rule
  with `continue: true` must re-evaluate later rules against the
  *transformed* request. Both use `resume/N` + `try_rule/N`, generated only
  when needed: rules with identical heads share one clause (`cond`), and a
  clause falls through only to the first later rule whose head is not
  provably disjoint from its own. Rules that pin distinct paths — the common
  shape — need no fallthrough at all.

  Disabled rules are filtered at compile time and rule toggles require a
  recompile, so no runtime enabled-state check is emitted.
  """

  require Logger

  alias ReactiveProxy.Proxy.HttpUtils
  alias ReactiveProxy.Proxy.RoutingRuleMatcher
  alias ReactiveProxy.RoutingRules.Overrides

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

    source_code =
      module_name
      |> generate_optimized_module(rules, compiler_options)
      |> format_generated_source(tenant_id)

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
          "Compiled optimized routing rules for tenant #{tenant_id} v#{version} in " <>
            "#{div(compilation_time, 1000)}ms"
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

    entries =
      sorted_rules
      |> Enum.map(&build_entry/1)
      |> Enum.reject(&(&1 == :never_matches))
      |> Enum.with_index()

    """
    defmodule #{module_name} do
      @moduledoc \"\"\"
      Optimized compiled routing rules.
      Generated at: #{DateTime.utc_now() |> DateTime.to_iso8601()}
      Rules count: #{length(rules)}

      do_match clauses follow rule priority order; rules sharing an identical
      head share one clause. Facts the heads cannot prove are delegated to
      ReactiveProxy.Proxy.RoutingRuleMatcher — the interpreted matcher — so
      compiled and interpreted evaluation agree by construction. The cascade
      applies each matched rule's request transformations before evaluating
      later rules, re-deriving the match components from the transformed
      request, exactly like interpreted cascade evaluation.
      \"\"\"

      def rules_metadata, do: #{code_literal(extract_rules_metadata(rules))}

      @doc "Returns whether rule execution should be recorded for this compiled version"
      def record_execution?, do: #{record_execution}

      #{generate_host_check_function(sorted_rules)}

      #{generate_evaluate_function(entries)}
    end
    """
  end

  # Pretty-print the generated module: the source is stored and shown in the
  # UI, so it should read like hand-written code. Formatting failures are not
  # fatal — the unformatted source compiles the same.
  defp format_generated_source(source, tenant_id) do
    IO.iodata_to_binary([Code.format_string!(source), "\n"])
  rescue
    error ->
      Logger.warning(
        "Failed to format generated rules module source for tenant #{tenant_id}: #{inspect(error)}"
      )

      source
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

  # -- Entry / head construction ----------------------------------------------

  # The matched-rule payload the evaluator returns, identical to what the
  # previous cascade loop built, plus the rule's configuration overrides
  # parsed once here so the generated module carries the parsed form and
  # the request path never re-reads the metadata map. `metadata` itself
  # stays empty in the payload: it is free-form and only the inventory
  # (`rules_metadata/0`) needs it.
  defp matched_rule_data(rule) do
    {overrides, invalid} = Overrides.parse(rule["metadata"])

    if invalid != [] do
      Logger.warning(
        "Routing rule #{inspect(rule["id"])} (#{inspect(rule["name"])}) has configuration " <>
          "overrides that cannot be read and are compiled as absent: " <>
          Enum.map_join(invalid, ", ", &Overrides.describe_invalid/1)
      )
    end

    %{
      rule_id: rule["id"],
      rule_name: rule["name"] || "",
      priority: rule["priority"] || 100,
      continue: rule["continue"] == true,
      request_transformations: rule["request_transformations"] || [],
      response_transformations: rule["response_transformations"] || [],
      metadata: %{},
      overrides: overrides
    }
  end

  defp build_entry(rule) do
    host_pattern = rule["host_pattern"]

    case host_head(host_pattern) do
      :never_matches ->
        # compile_pattern(nil) returns nil and host_matches? is then false, so
        # a rule without a usable host pattern can never match.
        :never_matches

      {host_head, port_head, host_proven?} ->
        conditions = rule["conditions"] || []

        {condition_head, covered} =
          if is_list(conditions),
            do: conditions_head(conditions),
            else: {empty_condition_head(), []}

        residual =
          if is_list(conditions) do
            conditions
            |> Enum.with_index()
            |> Enum.reject(fn {_c, i} -> i in covered end)
            |> Enum.map(fn {c, _i} -> c end)
          else
            []
          end

        %{
          rule: rule,
          head: Map.merge(condition_head, %{dhost: host_head, port: port_head}),
          host_pattern: host_pattern,
          host_proven?: host_proven?,
          residual_conditions: residual,
          continue?: rule["continue"] == true,
          data: matched_rule_data(rule)
        }
    end
  end

  # An exact host pattern compiles to an anchored, case-INSENSITIVE regex in
  # the interpreted matcher, so a downcased literal is exactly equivalent —
  # but only for ASCII hosts, where Regex "i" and String.downcase/1 agree.
  # Regex (^...) and wildcard (*) patterns are left to the interpreted
  # matcher entirely.
  defp host_head(pattern) when is_binary(pattern) do
    if String.starts_with?(pattern, "^") or String.contains?(pattern, "*") do
      {:any, :any, false}
    else
      case HttpUtils.parse_host_port(pattern) do
        {host, port} when is_binary(host) ->
          if ascii_host?(host) do
            {{:exact, String.downcase(host)}, port_head(port), true}
          else
            {:any, :any, false}
          end

        _ ->
          :never_matches
      end
    end
  end

  defp host_head(_), do: :never_matches

  defp port_head(nil), do: :any
  defp port_head(port) when is_integer(port), do: {:exact, port}

  defp ascii_host?(host), do: Regex.match?(~r/^[A-Za-z0-9._\-]+$/, host)

  defp empty_condition_head do
    %{method: :any, tpath: :any, headers: [], query: []}
  end

  # A negated condition is never baked: the clause head can only prove that a
  # slot HAS a value, so `negate: true` stays in the residual list where the
  # interpreted matcher inverts it.
  defp conditions_head(conditions) do
    indexed =
      conditions
      |> Enum.with_index()
      |> Enum.reject(fn {condition, _index} -> RoutingRuleMatcher.negated?(condition) end)

    {method, method_covered} = method_head(indexed)
    {tpath, path_covered} = path_head(indexed)
    {headers, headers_covered} = map_equals_head(indexed, :headers)
    {query, query_covered} = map_equals_head(indexed, :query)

    {%{method: method, tpath: tpath, headers: headers, query: query},
     method_covered ++ path_covered ++ headers_covered ++ query_covered}
  end

  # A single-value method condition compares the upcased request method
  # against the upcased pattern; lists stay delegated.
  defp method_head(indexed) do
    result =
      Enum.find_value(indexed, fn {condition, index} ->
        with "method" <- condition["type"],
             value when is_binary(value) <- condition["value"],
             true <- (condition["operator"] || condition["comparison"] || "equals") == "equals" do
          {String.upcase(value), index}
        else
          _ -> nil
        end
      end)

    case result do
      {method, index} -> {{:exact, method}, [index]}
      nil -> {:any, []}
    end
  end

  # Both interpreted path comparisons reduce to the leading-slash-trimmed
  # form: `paths_equal?` ORs raw equality with trimmed equality (raw equality
  # implies trimmed equality), and `starts_with` ORs raw prefix with trimmed
  # prefix (raw prefix implies trimmed prefix, because the pattern's leading
  # slash run must be matched exactly). So a head on the trimmed path slot is
  # equivalent, not merely necessary.
  defp path_head(indexed) do
    result =
      Enum.find_value(indexed, fn {condition, index} ->
        pattern = condition["pattern"] || condition["value"]
        operator = condition["operator"] || "equals"

        if condition["type"] == "path" and is_binary(pattern) and
             operator in ["equals", "starts_with"] do
          {String.to_atom(operator), String.trim_leading(pattern, "/"), index}
        end
      end)

    case result do
      {:equals, trimmed, index} -> {{:equals, trimmed}, [index]}
      {:starts_with, trimmed, index} -> {{:starts_with, trimmed}, [index]}
      nil -> {:any, []}
    end
  end

  # headers/query equals conditions with a concrete value are proven by a map
  # pattern on the normalized headers / parsed query params. A nil or empty
  # expected value means "present" in the interpreted matcher (the editor's
  # name-only condition), and a wildcard name needs prefix scanning — neither
  # can be baked.
  defp map_equals_head(indexed, kind) do
    {pairs, covered} =
      indexed
      |> Enum.filter(fn {condition, _index} -> bakeable_map_condition?(condition, kind) end)
      |> Enum.map(fn {condition, index} ->
        name = map_condition_name(condition, kind)
        key = if kind == :headers, do: String.downcase(name), else: name
        {{key, condition["value"]}, index}
      end)
      # A duplicated key cannot appear twice in one map pattern; bake the
      # first and leave the rest to the delegated evaluator.
      |> Enum.uniq_by(fn {{key, _value}, _index} -> key end)
      |> Enum.unzip()

    {Enum.sort(pairs), covered}
  end

  defp bakeable_map_condition?(condition, kind) do
    types = if kind == :headers, do: ["headers", "header"], else: ["query"]
    name = map_condition_name(condition, kind)

    condition["type"] in types and
      (condition["operator"] || condition["comparison"] || "equals") == "equals" and
      is_binary(name) and name != "" and not String.contains?(name, "*") and
      is_binary(condition["value"]) and condition["value"] != ""
  end

  defp map_condition_name(condition, :headers) do
    condition["pattern"] || condition["name"] || condition["key"] || condition["field"]
  end

  defp map_condition_name(condition, :query) do
    condition["pattern"] || condition["name"]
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

  # -- Evaluate / dispatch generation -----------------------------------------
  #
  #   evaluate_cascade/1 derives the match components from the request, then
  #   calls find_match/1 → do_match/N: pattern-matched clauses in priority
  #   order plus a catch-all, returning {index, matched_rule} or nil.
  #
  #   When a matched rule has continue: true the cascade applies its request
  #   transformations, RE-DERIVES the components from the transformed request
  #   (transformations such as rewrite_host mutate what later rules match on)
  #   and resumes the scan after that rule — exactly like the interpreted
  #   cascade.

  @slot_vars ~w(method tpath dhost port headers query_params request)

  defp generate_evaluate_function(entries) do
    groups = entries |> build_clause_groups() |> drop_groups_after_unconstrained()
    cascade? = Enum.any?(entries, fn {entry, _index} -> entry.continue? end)
    needs_resume? = cascade? or Enum.any?(groups, &match?({:resume, _}, &1.fallthrough))

    api = generate_evaluate_api(entries == [], cascade?)
    components = generate_components_function(entries)
    dispatch = generate_dispatch(groups, entries, needs_resume?)

    api <> "\n" <> components <> "\n" <> dispatch
  end

  defp generate_evaluate_api(true = _no_rules, _cascade?) do
    ~S'''
    @doc """
    Evaluates a request against compiled routing rules.
    Returns nil when no rules match.
    """
    def evaluate(_request), do: nil

    @doc """
    Evaluates a request against compiled routing rules, interleaving request
    transformations between matches like the interpreted cascade does.
    """
    def evaluate_cascade(_request), do: nil
    '''
  end

  defp generate_evaluate_api(_no_rules, cascade?) do
    # With no continue rules the first match ends the cascade, so the loop
    # collapses to a single dispatch.
    cascade_body =
      if cascade? do
        ~S'''
        defp do_cascade(request, from_index, acc) do
          case find_match(from_index, request) do
            nil ->
              {request, acc}

            {index, matched_rule} ->
              next_request =
                ReactiveProxy.Proxy.RoutingRuleTransformer.apply_request_transformations(request, [
                  %{request_transformations: matched_rule.request_transformations}
                ])

              acc = acc ++ [matched_rule]

              if matched_rule.continue do
                # Transformations can change the host/path/headers later rules
                # match on, so the next pass re-derives them from next_request.
                do_cascade(next_request, index + 1, acc)
              else
                {next_request, acc}
              end
          end
        end
        '''
      else
        ~S'''
        # No rule in this version has continue: true, so the first match ends
        # the cascade and no re-dispatch is possible.
        defp do_cascade(request, 0, []) do
          case find_match(0, request) do
            nil ->
              {request, []}

            {_index, matched_rule} ->
              next_request =
                ReactiveProxy.Proxy.RoutingRuleTransformer.apply_request_transformations(request, [
                  %{request_transformations: matched_rule.request_transformations}
                ])

              {next_request, [matched_rule]}
          end
        end
        '''
      end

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
      case do_cascade(request, 0, []) do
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
      case do_cascade(request, 0, []) do
        {_request, []} -> nil
        {transformed_request, rules} -> {transformed_request, rules}
      end
    end

    ''' <> cascade_body
  end

  # Derives the match slots from a request. Each slot mirrors exactly what
  # the interpreted matcher derives, so a head reject means an interpreted
  # reject. Only the slots some head actually uses are computed.
  defp generate_components_function([]), do: ""

  defp generate_components_function(entries) do
    used = fn slot -> Enum.any?(entries, fn {entry, _i} -> slot_used?(entry, slot) end) end

    lines =
      [
        {"method", "String.upcase(to_string(request[:method] || \"\"))"},
        {"path", "request[:path] || \"/\""},
        {"tpath", "String.trim_leading(path, \"/\")"},
        {"dhost",
         "String.downcase(ReactiveProxy.Proxy.HttpUtils.get_host_from_request(request))"},
        {"port",
         "request[:port] || ReactiveProxy.Proxy.HttpUtils.extract_port_from_request(request)"},
        {"headers", "ReactiveProxy.Proxy.HttpUtils.normalize_headers(request[:headers] || %{})"},
        {"query_params",
         "ReactiveProxy.Proxy.HttpUtils.parse_query_string(request[:query_string] || \"\")"}
      ]
      |> Enum.filter(fn
        {"path", _} -> used.("tpath")
        {slot, _} -> used.(slot)
      end)
      |> Enum.map_join("\n", fn {var, expr} -> "  #{var} = #{expr}" end)

    args =
      Enum.map_join(@slot_vars, ", ", fn
        "request" -> "request"
        slot -> if used.(slot), do: slot, else: "nil"
      end)

    """
    # Resolves the match slots for a request. Called once per cascade pass —
    # a matched continue rule's transformations change the request, so the
    # next pass re-derives them.
    defp find_match(from_index, request) do
    #{lines}

      dispatch(from_index, #{args})
    end
    """
  end

  defp slot_used?(entry, "method"), do: entry.head.method != :any
  defp slot_used?(entry, "tpath"), do: entry.head.tpath != :any
  defp slot_used?(entry, "dhost"), do: entry.head.dhost != :any
  defp slot_used?(entry, "port"), do: entry.head.port != :any
  defp slot_used?(entry, "headers"), do: entry.head.headers != []
  defp slot_used?(entry, "query_params"), do: entry.head.query != []
  defp slot_used?(_entry, _slot), do: false

  defp generate_dispatch([], _entries, _needs_resume?), do: ""

  defp generate_dispatch(groups, entries, needs_resume?) do
    clauses = Enum.map_join(groups, "\n", &generate_group_clause/1)

    # dispatch/N enters the decision tree at index 0 and the (cold) walk for
    # any later start — cascade continuation and body-check fallthrough.
    entry_points =
      if needs_resume? do
        """
        defp dispatch(0, #{Enum.join(@slot_vars, ", ")}) do
          do_match(#{Enum.join(@slot_vars, ", ")})
        end

        defp dispatch(from_index, #{Enum.join(@slot_vars, ", ")}) do
          resume(from_index, #{Enum.join(@slot_vars, ", ")})
        end
        """
      else
        """
        defp dispatch(0, #{Enum.join(@slot_vars, ", ")}) do
          do_match(#{Enum.join(@slot_vars, ", ")})
        end

        defp dispatch(_from_index, #{Enum.map_join(@slot_vars, ", ", &("_" <> &1))}), do: nil
        """
      end

    # A clause whose head constrains nothing already matches every request,
    # so a catch-all after it would be an unreachable clause (compiler
    # warning). Its body returns nil on a miss, which is the same answer.
    catch_all =
      if Enum.any?(groups, &unconstrained_head?/1) do
        ""
      else
        "defp do_match(#{Enum.map_join(@slot_vars, ", ", &("_" <> &1))}), do: nil\n"
      end

    resume_code = if needs_resume?, do: generate_resume(entries), else: ""

    entry_points <> "\n" <> clauses <> "\n" <> catch_all <> resume_code
  end

  # A group whose head constrains nothing matches every request at the HEAD,
  # and Elixir dispatches on heads alone — so every clause after it is
  # unreachable and the compiler says so twice per rule ("this clause cannot
  # match" + "the following clause is redundant"), on every compile, for any
  # tenant whose catch-all rule is not its lowest-priority one.
  #
  # Dropping those clauses changes nothing about what matches: they were
  # already unreachable through `do_match`, and the paths that DO reach later
  # rules — a failed body check resuming, and cascade continuation entering at
  # `dispatch(from_index, ...)` — both go through `resume/N` + `try_rule/N`,
  # which are generated from the full entry list rather than from these groups.
  defp drop_groups_after_unconstrained(groups) do
    case Enum.find_index(groups, &unconstrained_head?/1) do
      nil -> groups
      index -> Enum.take(groups, index + 1)
    end
  end

  defp unconstrained_head?(group) do
    {leader, _index} = hd(group.members)

    Enum.all?(slot_patterns(leader), fn {_var, pattern} -> pattern == nil end)
  end

  defp generate_group_clause(group) do
    {before, rest} =
      Enum.split_while(group.members, fn {entry, _i} -> body_checks?(entry) end)

    branches = before ++ Enum.take(rest, 1)
    unconditional? = rest != []

    comments =
      Enum.map_join(group.members, "", fn {entry, index} -> entry_comment(entry, index) end)

    {leader, _index} = hd(group.members)
    fallthrough = if unconditional?, do: :none, else: group.fallthrough

    comments <> generate_clause_body(leader, branches, fallthrough)
  end

  defp generate_clause_body(leader, [{entry, index}], :none) do
    if body_checks?(entry) do
      """
      defp do_match(#{pure_args(leader, ["request"])}) do
        if #{body_check_code(entry)} do
          {#{index}, #{code_literal(entry.data)}}
        end
      end
      """
    else
      """
      defp do_match(#{pure_args(leader, [])}) do
        {#{index}, #{code_literal(entry.data)}}
      end
      """
    end
  end

  defp generate_clause_body(leader, branches, fallthrough) do
    {args, fallthrough_code} =
      case fallthrough do
        {:resume, index} ->
          args =
            Enum.map_join(slot_patterns(leader), ", ", fn
              {var, nil} -> var
              {var, pattern} -> "#{pattern} = #{var}"
            end)

          {args, "resume(#{index}, #{Enum.join(@slot_vars, ", ")})"}

        :none ->
          {pure_args(leader, ["request"]), "nil"}
      end

    "defp do_match(#{args}) do\n" <> branch_code(branches, fallthrough_code) <> "end\n"
  end

  # Only reached with a `resume(...)` fallthrough: a single branch with `:none`
  # is intercepted by `generate_clause_body/3`'s three-argument head above, and
  # `:none` is the only fallthrough that renders as "nil".
  defp branch_code([{entry, index}], fallthrough_code) do
    """
      if #{body_check_code(entry)} do
        {#{index}, #{code_literal(entry.data)}}
      else
        #{fallthrough_code}
      end
    """
  end

  defp branch_code(branches, fallthrough_code) do
    clauses =
      Enum.map_join(branches, "\n\n", fn {entry, index} ->
        check = if body_checks?(entry), do: body_check_code(entry), else: "true"
        "    #{check} ->\n      {#{index}, #{code_literal(entry.data)}}"
      end)

    # A group ends in an unconditional rule when one has no residual conditions
    # left after the head; it renders as `true ->` and already answers every
    # request that reaches the clause. Appending the generic fallthrough after
    # it would emit a second `true ->` that can never run.
    {last_entry, _index} = List.last(branches)

    tail =
      if body_checks?(last_entry) do
        "\n\n    true ->\n      #{fallthrough_code}"
      else
        ""
      end

    "  cond do\n" <> clauses <> tail <> "\n  end\n"
  end

  # Cold path: walks rules from a given index, used for cascade continuation
  # and for body-check fallthrough.
  defp generate_resume(entries) do
    last_index = length(entries) - 1
    vars = Enum.join(@slot_vars, ", ")
    underscored = Enum.map_join(@slot_vars, ", ", &("_" <> &1))

    try_clauses =
      Enum.map_join(entries, "\n", fn {entry, index} ->
        entry_comment(entry, index) <> generate_try_clause(entry, index)
      end)

    """

    defp resume(index, #{underscored}) when index > #{last_index}, do: nil

    defp resume(index, #{vars}) do
      try_rule(index, #{vars}) ||
        resume(index + 1, #{vars})
    end

    #{try_clauses}
    defp try_rule(_index, #{underscored}), do: nil
    """
  end

  # try_rule clauses are keyed by index first, so an unconstrained head never
  # shadows the final catch-all — it only matches its own index.

  defp generate_try_clause(entry, index) do
    if body_checks?(entry) do
      """
      defp try_rule(#{index}, #{pure_args(entry, ["request"])}) do
        if #{body_check_code(entry)} do
          {#{index}, #{code_literal(entry.data)}}
        end
      end
      """
    else
      """
      defp try_rule(#{index}, #{pure_args(entry, [])}) do
        {#{index}, #{code_literal(entry.data)}}
      end
      """
    end
  end

  # Whatever the head could not prove is delegated to the interpreted matcher.
  defp body_checks?(entry), do: not entry.host_proven? or entry.residual_conditions != []

  defp body_check_code(entry) do
    conditions = entry.residual_conditions

    cond do
      not entry.host_proven? and conditions != [] ->
        "ReactiveProxy.Proxy.RoutingRuleMatcher.compiled_rule_matches?(" <>
          "#{code_literal(entry.host_pattern)}, #{code_literal(conditions)}, request)"

      not entry.host_proven? ->
        "ReactiveProxy.Proxy.RoutingRuleMatcher.compiled_host_matches?(" <>
          "#{code_literal(entry.host_pattern)}, request)"

      true ->
        "ReactiveProxy.Proxy.RoutingRuleMatcher.compiled_conditions_match?(" <>
          "#{code_literal(conditions)}, request)"
    end
  end

  defp entry_comment(entry, index) do
    rule = entry.rule

    """
    # Rule #{index}: #{sanitize_for_comment(rule["name"] || "Unnamed")}
    # ID: #{sanitize_for_comment(to_string(rule["id"] || "?"))} | Priority: #{sanitize_for_comment(rule["priority"] || 100)}#{if entry.continue?, do: " | continue", else: ""}
    """
  end

  # Sanitize user input for safe inclusion in generated code comments.
  defp sanitize_for_comment(value) when is_binary(value) do
    value
    |> String.replace(~r/[\r\n]/, " ")
    |> String.replace(~r/[^\p{L}\p{N}\p{P}\p{S}\s]/u, "")
    |> String.slice(0, 100)
  end

  defp sanitize_for_comment(value), do: inspect(value)

  defp pure_args(entry, used_vars) do
    Enum.map_join(slot_patterns(entry), ", ", fn
      {var, nil} -> if var in used_vars, do: var, else: "_" <> var
      {_var, pattern} -> pattern
    end)
  end

  defp slot_patterns(entry) do
    head = entry.head

    [
      {"method", exact_pattern(head.method)},
      {"tpath", tpath_pattern(head.tpath)},
      {"dhost", exact_pattern(head.dhost)},
      {"port", exact_pattern(head.port)},
      {"headers", map_pattern(head.headers)},
      {"query_params", map_pattern(head.query)},
      {"request", nil}
    ]
  end

  defp exact_pattern({:exact, value}), do: code_literal(value)
  defp exact_pattern(:any), do: nil

  defp tpath_pattern({:equals, path}), do: code_literal(path)

  defp tpath_pattern({:starts_with, ""}), do: nil

  defp tpath_pattern({:starts_with, prefix}),
    do: "<<#{code_literal(prefix)}::binary, _::binary>>"

  defp tpath_pattern(:any), do: nil

  defp map_pattern([]), do: nil

  defp map_pattern(pairs) do
    matches =
      Enum.map_join(pairs, ", ", fn {key, value} ->
        "#{code_literal(key)} => #{code_literal(value)}"
      end)

    "%{#{matches}}"
  end

  # -- Clause planning + head disjointness ------------------------------------
  #
  # Same reasoning as the tests compiler: a head is a NECESSARY condition for
  # its rule to match, so when two heads are provably disjoint the later rule
  # cannot match a request that matched the earlier one, and the fallthrough
  # edge can be dropped. Undecidable cases count as overlapping.

  defp build_clause_groups(entries) do
    {groups, _consumed} =
      Enum.reduce(entries, {[], MapSet.new()}, fn {entry, index}, {groups, consumed} ->
        if MapSet.member?(consumed, index) do
          {groups, consumed}
        else
          {members, fallthrough} = collect_group(entry, index, entries)

          consumed = Enum.reduce(members, consumed, fn {_e, i}, acc -> MapSet.put(acc, i) end)

          {groups ++ [%{members: members, fallthrough: fallthrough}], consumed}
        end
      end)

    groups
  end

  defp collect_group(entry, index, entries) do
    patterns = slot_patterns(entry)

    entries
    |> Enum.filter(fn {_e, i} -> i > index end)
    |> Enum.reduce_while({[{entry, index}], :none}, fn {other, other_index}, {members, _ft} ->
      cond do
        slot_patterns(other) == patterns ->
          {:cont, {members ++ [{other, other_index}], :none}}

        heads_disjoint?(entry.head, other.head) ->
          {:cont, {members, :none}}

        true ->
          {:halt, {members, {:resume, other_index}}}
      end
    end)
  end

  defp heads_disjoint?(a, b) do
    exact_conflict?(a.method, b.method) or
      exact_conflict?(a.dhost, b.dhost) or
      exact_conflict?(a.port, b.port) or
      tpath_disjoint?(a.tpath, b.tpath) or
      map_conflict?(a.headers, b.headers) or
      map_conflict?(a.query, b.query)
  end

  defp exact_conflict?({:exact, a}, {:exact, b}), do: a != b
  defp exact_conflict?(_, _), do: false

  defp tpath_disjoint?({:equals, a}, {:equals, b}), do: a != b
  defp tpath_disjoint?({:equals, a}, {:starts_with, b}), do: not String.starts_with?(a, b)
  defp tpath_disjoint?({:starts_with, a}, {:equals, b}), do: not String.starts_with?(b, a)

  defp tpath_disjoint?({:starts_with, a}, {:starts_with, b}),
    do: not (String.starts_with?(a, b) or String.starts_with?(b, a))

  defp tpath_disjoint?(_, _), do: false

  defp map_conflict?(a_pairs, b_pairs) do
    b_map = Map.new(b_pairs)

    Enum.any?(a_pairs, fn {key, value} ->
      case Map.fetch(b_map, key) do
        {:ok, other} -> other != value
        :error -> false
      end
    end)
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
