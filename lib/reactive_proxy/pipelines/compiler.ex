defmodule ReactiveProxy.Pipelines.Compiler do
  @moduledoc """
  Compiler that generates optimized pattern-matching based pipelines.

  ## Matching strategy (semantic parity with interpreted matching)

  The generated module dispatches through a multi-clause `do_match` function
  whose clauses follow pipeline priority order — the BEAM's pattern-match
  compiler turns the clause heads into a decision tree instead of testing
  every pipeline in a loop. A head only encodes facts that are provably
  equivalent to what `ReactiveProxy.Pipelines.Matcher` computes:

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
  operators, client_ip, protocol, boolean, url and body conditions, any
  condition with `negate: true`, and unknown condition types (which the
  interpreted matcher treats as matching) — stays
  in the clause body and is delegated back to `Pipelines.Matcher`, so
  compiled and interpreted evaluation agree by construction.

  ## Fallthrough and cascade

  A clause whose body checks fail must continue the scan, and a matched pipeline
  with `continue: true` must re-evaluate later pipelines against the
  *transformed* request. Both use `resume/N` + `try_pipeline/N`, generated only
  when needed: pipelines with identical heads share one clause (`cond`), and a
  clause falls through only to the first later pipeline whose head is not
  provably disjoint from its own. Pipelines that pin distinct paths — the common
  shape — need no fallthrough at all.

  Disabled pipelines are filtered at compile time and pipeline toggles require a
  recompile, so no runtime enabled-state check is emitted.
  """

  require Logger

  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Proxy.HttpUtils

  def compile_pipelines(tenant_id, pipelines, opts \\ []) do
    version = Keyword.fetch!(opts, :version)
    include_source = Keyword.get(opts, :include_source, true)
    compiler_options = Keyword.get(opts, :compiler_options, %{})

    start_time = System.monotonic_time(:microsecond)

    do_compile_pipelines(
      tenant_id,
      pipelines,
      version,
      include_source,
      compiler_options,
      start_time
    )
  end

  defp do_compile_pipelines(
         tenant_id,
         pipelines,
         version,
         include_source,
         compiler_options,
         start_time
       ) do
    module_name = module_name_for_tenant(tenant_id, version)
    # Each pipeline literal carries its tenant for the runner's logs and telemetry.
    pipelines = Enum.map(pipelines, &Map.put(&1, "tenant_id", tenant_string(tenant_id)))

    source_code =
      module_name
      |> generate_optimized_module(pipelines, compiler_options)
      |> format_generated_source(tenant_id)

    case Code.compile_string(source_code, "#{module_name}.ex") do
      [{^module_name, bytecode}] ->
        compilation_time = System.monotonic_time(:microsecond) - start_time

        metadata = %{
          tenant_id: tenant_id,
          version: version,
          pipelines_count: length(pipelines),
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
          "Compiled optimized pipelines for tenant #{tenant_id} v#{version} in " <>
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

  defp tenant_string(tenant_id) when is_binary(tenant_id) and byte_size(tenant_id) == 16,
    do: Ecto.UUID.load!(tenant_id)

  defp tenant_string(tenant_id), do: to_string(tenant_id)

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
    Module.concat([ReactiveProxy.CompiledPipelines, :"Tenant#{clean_tenant_id}_v#{version}"])
  end

  defp generate_optimized_module(module_name, pipelines, compiler_options) do
    sorted_pipelines =
      pipelines
      |> Enum.filter(&(&1["enabled"] != false))
      |> Enum.sort_by(&(&1["priority"] || 100))

    # Extract compiler options for embedding
    record_execution = record_execution_option(compiler_options)

    entries =
      sorted_pipelines
      |> Enum.map(&build_entry/1)
      |> Enum.reject(&(&1 == :never_matches))
      |> Enum.with_index()

    """
    defmodule #{module_name} do
      @moduledoc \"\"\"
      Optimized compiled pipelines.
      Generated at: #{DateTime.utc_now() |> DateTime.to_iso8601()}
      Pipelines count: #{length(pipelines)}

      do_match clauses follow pipeline priority order; pipelines sharing an identical
      head share one clause. Facts the heads cannot prove are delegated to
      ReactiveProxy.Pipelines.Matcher — the interpreted matcher — so
      compiled and interpreted evaluation agree by construction. The cascade
      runs each matched pipeline's steps before evaluating later pipelines,
      re-deriving the match components the steps changed, exactly like
      interpreted cascade evaluation.
      \"\"\"

      def pipelines_metadata, do: #{code_literal(extract_pipelines_metadata(pipelines))}

      @doc "Returns whether pipeline execution should be recorded for this compiled version"
      def record_execution?, do: #{code_literal(record_execution)}

      #{generate_host_check_function(sorted_pipelines)}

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
        "Failed to format generated pipelines module source for tenant #{tenant_id}: #{inspect(error)}"
      )

      source
  end

  # `compiler_options` come from the rules page (atom keys) and from the test
  # API's compile endpoint (string keys, any JSON value). The value used to
  # be interpolated into the module source as it came, so it is read as a
  # boolean here and only that boolean is emitted. `false` and `"false"`
  # switch recording off; everything else, a value of another type included,
  # is the default. The lookup uses `Map.fetch/2` because an atom-keyed
  # `false` read with `||` fell through to the default and compiled as `true`.
  defp record_execution_option(opts) when is_map(opts) do
    value =
      case Map.fetch(opts, :record_execution) do
        {:ok, value} -> value
        :error -> Map.get(opts, "record_execution", true)
      end

    value not in [false, "false"]
  end

  defp record_execution_option(_opts), do: true

  # Render a value as an Elixir literal for inclusion in generated source.
  # printable_limit must be :infinity: the default (4096) truncates long strings
  # to `"..." <> ...`, which is not valid code and fails the whole compile.
  defp code_literal(value) do
    inspect(value, limit: :infinity, printable_limit: :infinity)
  end

  # -- Entry / head construction ----------------------------------------------

  # The matched-pipeline payload the evaluator returns, in the shape
  # interpreted evaluation produces (`Pipelines.Evaluator` passes it
  # through). The generated cascade fills in `directives` and
  # `step_outcomes` when it runs the steps.
  defp matched_pipeline_data(pipeline) do
    # Prepared once here (`Runner.prepare/2`): the three sections' trees,
    # plugin modules, their prepared settings and each phase's context,
    # plain data embedded as a literal, so the request path builds none of
    # it.
    sections =
      Runner.prepare(pipeline, %{
        tenant_id: pipeline["tenant_id"],
        pipeline_id: pipeline["id"],
        pipeline_name: pipeline["name"]
      })

    Map.merge(sections, %{
      id: pipeline["id"],
      name: pipeline["name"] || "",
      tenant_id: pipeline["tenant_id"],
      priority: pipeline["priority"] || 100,
      continue: pipeline["continue"] == true,
      deadline_ms: pipeline["deadline_ms"] || Runner.default_timeout_ms(),
      # Whether the pipeline reads the request body, so a codec that matched
      # with the body assumed knows from the fired pipelines alone whether the
      # body decides (`Pipelines.BodyMatch`).
      body_conditions: body_conditions?(pipeline["conditions"]),
      directives: %{},
      step_outcomes: [],
      result: nil
    })
  end

  defp body_conditions?(conditions) when is_list(conditions),
    do: Enum.any?(conditions, &Pipelines.Matcher.body_condition?/1)

  defp body_conditions?(_conditions), do: false

  defp build_entry(pipeline) do
    host_pattern = pipeline["host_pattern"]

    case host_head(host_pattern) do
      :never_matches ->
        # compile_pattern(nil) returns nil and host_matches? is then false, so
        # a pipeline without a usable host pattern can never match.
        :never_matches

      {host_head, port_head, host_proven?} ->
        conditions = pipeline["conditions"] || []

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
          pipeline: pipeline,
          head: Map.merge(condition_head, %{dhost: host_head, port: port_head}),
          host_pattern: host_pattern,
          host_proven?: host_proven?,
          residual_conditions: residual,
          continue?: pipeline["continue"] == true,
          data: matched_pipeline_data(pipeline)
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
      |> Enum.reject(fn {condition, _index} -> Pipelines.Matcher.negated?(condition) end)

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

  defp extract_pipelines_metadata(pipelines) do
    # Use string keys to avoid keyword list syntax ambiguity in inspect output
    Enum.map(pipelines, fn pipeline ->
      %{
        "id" => pipeline["id"],
        "name" => pipeline["name"],
        "host_pattern" => pipeline["host_pattern"],
        "priority" => pipeline["priority"] || 100,
        "enabled" => pipeline["enabled"] != false,
        "continue" => pipeline["continue"] == true,
        "on_request" => pipeline["on_request"] || [],
        "on_response" => pipeline["on_response"] || [],
        "on_error" => pipeline["on_error"] || [],
        "deadline_ms" => pipeline["deadline_ms"]
      }
    end)
  end

  # -- Evaluate / dispatch generation -----------------------------------------
  #
  #   evaluate_cascade/1 derives the match components from the request
  #   (match_slots/1), then calls find_match/3 → do_match/N: pattern-matched
  #   clauses in priority order plus a catch-all, returning
  #   {index, matched_pipeline} or nil.
  #
  #   When a matched pipeline has continue: true the cascade runs its steps,
  #   RE-DERIVES from the transformed request every component whose inputs the
  #   steps changed (rederive_slots/3; a rewrite_host or rewrite_url changes
  #   what later pipelines match on, a header added elsewhere leaves host and
  #   path alone) and resumes the scan after that pipeline — exactly like the
  #   interpreted cascade.

  @slot_vars ~w(method tpath dhost port headers query_params request)

  defp generate_evaluate_function(entries) do
    groups = entries |> build_clause_groups() |> drop_groups_after_unconstrained()
    cascade? = Enum.any?(entries, fn {entry, _index} -> entry.continue? end)
    needs_resume? = cascade? or Enum.any?(groups, &match?({:resume, _}, &1.fallthrough))

    api = generate_evaluate_api(entries == [], cascade?)
    components = generate_components_function(entries, cascade?)
    dispatch = generate_dispatch(groups, entries, needs_resume?)

    api <> "\n" <> components <> "\n" <> dispatch
  end

  defp generate_evaluate_api(true = _no_pipelines, _cascade?) do
    ~S'''
    @doc """
    Evaluates a request against compiled pipelines, interleaving request
    transformations between matches like the interpreted cascade does.
    """
    def evaluate_cascade(_request), do: nil
    '''
  end

  defp generate_evaluate_api(_no_pipelines, cascade?) do
    doc = ~S'''
    @doc """
    Evaluates a request against compiled pipelines, running each matched
    pipeline's On request section (`Pipelines.Runner.cascade_step/2`) before
    later pipelines are matched, like the interpreted cascade does. A
    pipeline whose steps answered or failed ends the cascade.

    Returns nil if no pipeline matches, or `{transformed_request, pipelines}`
    where each pipeline carries its `directives`, `step_outcomes` and
    `result` — the caller must NOT run the steps again; it finishes the
    cascade (`Pipelines.Runner.finish_cascade/2`).
    """
    '''

    # With no continue pipelines the first match ends the cascade, so the loop
    # collapses to a single dispatch.
    body =
      if cascade? do
        ~S'''
        def evaluate_cascade(request) do
          case do_cascade(request, 0, match_slots(request), []) do
            {_request, []} -> nil
            {transformed_request, pipelines} -> {transformed_request, :lists.reverse(pipelines)}
          end
        end

        # `acc` holds the matched pipelines newest first.
        defp do_cascade(request, from_index, slots, acc) do
          case find_match(from_index, slots, request) do
            nil ->
              {request, acc}

            {index, matched_pipeline} ->
              {next_request, applied, continue?} =
                ReactiveProxy.Pipelines.Runner.cascade_step(matched_pipeline, request)

              acc = [applied | acc]

              if continue? do
                # Steps can change the host/path/headers later pipelines match
                # on, so the next pass re-derives every slot whose inputs changed.
                do_cascade(
                  next_request,
                  index + 1,
                  rederive_slots(next_request, request, slots),
                  acc
                )
              else
                {next_request, acc}
              end
          end
        end
        '''
      else
        ~S'''
        # No pipeline in this version has continue: true, so the first match ends
        # the cascade and no re-dispatch is possible.
        def evaluate_cascade(request) do
          case find_match(0, match_slots(request), request) do
            nil ->
              nil

            {_index, matched_pipeline} ->
              {next_request, applied, _continue?} =
                ReactiveProxy.Pipelines.Runner.cascade_step(matched_pipeline, request)

              {next_request, [applied]}
          end
        end
        '''
      end

    doc <> body
  end

  # The match slots and what each is derived from. `compute` mirrors exactly
  # what the interpreted matcher derives, so a head reject means an
  # interpreted reject. `same` holds when every input `compute` reads is
  # unchanged from the previous cascade pass's request (`previous`), so the
  # slot derived then still holds.
  @slot_specs [
    {"method", "String.upcase(to_string(request[:method] || \"\"))",
     "request[:method] === previous[:method]"},
    {"tpath", "String.trim_leading(request[:path] || \"/\", \"/\")",
     "request[:path] === previous[:path]"},
    {"dhost", "String.downcase(ReactiveProxy.Proxy.HttpUtils.get_host_from_request(request))",
     "ReactiveProxy.Proxy.HttpUtils.host_inputs_equal?(request, previous)"},
    {"port", "request[:port] || ReactiveProxy.Proxy.HttpUtils.extract_port_from_request(request)",
     "ReactiveProxy.Proxy.HttpUtils.port_inputs_equal?(request, previous)"},
    {"headers", "ReactiveProxy.Proxy.HttpUtils.normalize_headers(request[:headers] || %{})",
     "request[:headers] === previous[:headers]"},
    {"query_params",
     "ReactiveProxy.Proxy.HttpUtils.parse_query_string(request[:query_string] || \"\")",
     "request[:query_string] === previous[:query_string]"}
  ]

  # Derives the match slots from a request, and on a cascade pass re-derives
  # those whose inputs the steps changed. Only the slots some head actually
  # uses are computed; the others stay nil.
  defp generate_components_function([], _cascade?), do: ""

  defp generate_components_function(entries, cascade?) do
    used = fn slot -> Enum.any?(entries, fn {entry, _i} -> slot_used?(entry, slot) end) end
    slot_names = Enum.map(@slot_specs, &elem(&1, 0))
    # With no slot in any head, nothing reads the request here.
    any_used? = Enum.any?(slot_names, used)
    request_var = if any_used?, do: "request", else: "_request"
    previous_var = if any_used?, do: "previous", else: "_previous"

    initial =
      Enum.map_join(@slot_specs, ",\n", fn {slot, compute, _same} ->
        if used.(slot), do: "    #{compute}", else: "    nil"
      end)

    slots_pattern = "{" <> Enum.join(slot_names, ", ") <> "}"
    args = Enum.join(slot_names, ", ")

    rederive =
      if cascade? do
        pattern =
          "{" <>
            Enum.map_join(slot_names, ", ", fn slot ->
              if used.(slot), do: slot, else: "_" <> slot
            end) <> "}"

        derived =
          Enum.map_join(@slot_specs, ",\n", fn {slot, compute, same} ->
            if used.(slot),
              do: "    if(#{same}, do: #{slot}, else: #{compute})",
              else: "    nil"
          end)

        """

        # A cascade pass after a matched continue pipeline: a slot whose inputs
        # the steps left alone keeps the value the previous pass derived.
        defp rederive_slots(#{request_var}, #{previous_var}, #{pattern}) do
          {
        #{derived}
          }
        end
        """
      else
        ""
      end

    """
    # The match slots for a request, in dispatch order: #{args}.
    defp match_slots(#{request_var}) do
      {
    #{initial}
      }
    end
    #{rederive}
    defp find_match(from_index, #{slots_pattern}, request) do
      dispatch(from_index, #{args}, request)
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
  # unreachable and the compiler says so twice per pipeline ("this clause cannot
  # match" + "the following clause is redundant"), on every compile, for any
  # tenant whose catch-all pipeline is not its lowest-priority one.
  #
  # Dropping those clauses changes nothing about what matches: they were
  # already unreachable through `do_match`, and the paths that DO reach later
  # pipelines — a failed body check resuming, and cascade continuation entering at
  # `dispatch(from_index, ...)` — both go through `resume/N` + `try_pipeline/N`,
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

    # A group ends in an unconditional pipeline when one has no residual conditions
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

  # Cold path: walks pipelines from a given index, used for cascade continuation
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
      try_pipeline(index, #{vars}) ||
        resume(index + 1, #{vars})
    end

    #{try_clauses}
    defp try_pipeline(_index, #{underscored}), do: nil
    """
  end

  # try_pipeline clauses are keyed by index first, so an unconstrained head never
  # shadows the final catch-all — it only matches its own index.

  defp generate_try_clause(entry, index) do
    if body_checks?(entry) do
      """
      defp try_pipeline(#{index}, #{pure_args(entry, ["request"])}) do
        if #{body_check_code(entry)} do
          {#{index}, #{code_literal(entry.data)}}
        end
      end
      """
    else
      """
      defp try_pipeline(#{index}, #{pure_args(entry, [])}) do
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
        "ReactiveProxy.Pipelines.Matcher.compiled_pipeline_matches?(" <>
          "#{code_literal(entry.host_pattern)}, #{code_literal(conditions)}, request)"

      not entry.host_proven? ->
        "ReactiveProxy.Pipelines.Matcher.compiled_host_matches?(" <>
          "#{code_literal(entry.host_pattern)}, request)"

      true ->
        "ReactiveProxy.Pipelines.Matcher.compiled_conditions_match?(" <>
          "#{code_literal(conditions)}, request)"
    end
  end

  defp entry_comment(entry, index) do
    pipeline = entry.pipeline

    """
    # Pipeline #{index}: #{sanitize_for_comment(pipeline["name"] || "Unnamed")}
    # ID: #{sanitize_for_comment(to_string(pipeline["id"] || "?"))} | Priority: #{sanitize_for_comment(pipeline["priority"] || 100)}#{if entry.continue?, do: " | continue", else: ""}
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
  # its pipeline to match, so when two heads are provably disjoint the later pipeline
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

  # Generates the has_pipelines_for_host?/1 function that checks if ANY pipeline's
  # host_pattern matches a given host. This is used for the fast path to
  # skip pipeline evaluation entirely for hosts that don't match any pattern.
  defp generate_host_check_function(pipelines) do
    # Extract unique host patterns from enabled pipelines
    host_patterns =
      pipelines
      |> Enum.map(& &1["host_pattern"])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    # Check if we have a catch-all pattern
    has_catch_all = Enum.any?(host_patterns, &catch_all_pattern?/1)

    if has_catch_all do
      # If there's a catch-all pattern, all hosts have pipelines
      ~s'''
      @doc """
      Checks if any pipeline's host_pattern could match the given host.
      Returns true if there are potentially matching pipelines, false otherwise.
      """
      def has_pipelines_for_host?(_host), do: true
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

  # Generate the has_pipelines_for_host? function with pattern checks.
  #
  # The interpreted matcher compiles exact host patterns into anchored
  # case-INSENSITIVE regexes, so the baked exact check must also be
  # case-insensitive — a case-sensitive literal clause would report "no
  # pipelines" for a host an actual pipeline matches, and that false negative gets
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
    Checks if any pipeline's host_pattern could match the given host.
    Returns true if there are potentially matching pipelines, false otherwise.
    """
    '''

    case checks do
      [] ->
        doc <> "def has_pipelines_for_host?(_host), do: false"

      parts ->
        doc <>
          """
          def has_pipelines_for_host?(host) when is_binary(host) do
            #{Enum.join(parts, " or\n    ")}
          end

          def has_pipelines_for_host?(_), do: false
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
        ReactiveProxy.RegexCache.match_case_insensitive?(pattern, host)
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
