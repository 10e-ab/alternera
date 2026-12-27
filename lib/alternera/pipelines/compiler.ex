defmodule Alternera.Pipelines.Compiler do
  @moduledoc """
  Compiler that generates optimized pattern-matching based pipelines.

  ## Matching strategy (semantic parity with interpreted matching)

  The generated module dispatches through a multi-clause `do_match` function
  whose clauses follow pipeline priority order — the BEAM's pattern-match
  compiler turns the clause heads into a decision tree instead of testing
  every pipeline in a loop. The heads come from `Alternera.Matching.heads/3`
  (shared with the tests compiler) and only encode facts that are provably
  equivalent to what `Alternera.Matching` answers:

    * exact host patterns (`HostPattern`'s exact tier) match a host slot
      normalised with `HostPattern.normalize/1` — the interpreted matcher
      normalises the request host the same way
    * an explicit port in the pattern matches the port slot
    * `path` equals/starts_with match a leading-slash-trimmed path slot,
      which is exactly the interpreted comparison (`paths_equal?` and
      `path_starts_with?` both reduce to the trimmed form)
    * single-value `method` conditions match the upcased method slot
    * a `host` equals condition matches the normalised host slot when the
      host pattern does not pin it
    * `headers`/`query` equals conditions with a concrete value match a map
      pattern

  Everything else — regex/wildcard hosts, `matches`/`contains`/`regex`
  operators, client_ip, protocol, boolean, url and body conditions, any
  condition that is negated, disabled or carries `{{`, and unknown condition
  types — stays in the clause body and is delegated back to
  `Pipelines.Matcher`, so compiled and interpreted evaluation agree by
  construction. The generated module records the matching rules it was built
  under in `semantics_version/0`.

  ## Fallthrough and cascade

  A clause whose body checks fail must continue the scan, and a matched pipeline
  whose flow has a Continue pivot (`continue?`, `Pipelines.Flow.pivot_kind/1`)
  must re-evaluate later pipelines against the
  *transformed* request. Both use `resume/N` + `try_pipeline/N`, generated only
  when needed: pipelines with identical heads share one clause (`cond`), and a
  clause falls through only to the first later pipeline whose head is not
  provably disjoint from its own. Pipelines that pin distinct paths — the common
  shape — need no fallthrough at all.

  Disabled pipelines are filtered at compile time and pipeline toggles require a
  recompile, so no runtime enabled-state check is emitted.
  """

  require Logger

  alias Alternera.HostPattern
  alias Alternera.Matching
  alias Alternera.Pipelines
  alias Alternera.Pipelines.ContextDeclarations
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.SchemaRegistry

  def compile_pipelines(tenant_id, pipelines, opts \\ []) do
    version = Keyword.fetch!(opts, :version)
    include_source = Keyword.get(opts, :include_source, true)
    compiler_options = Keyword.get(opts, :compiler_options, %{})
    view = view(opts)

    start_time = System.monotonic_time(:microsecond)

    do_compile_pipelines(
      tenant_id,
      pipelines,
      version,
      include_source,
      {compiler_options, view},
      start_time
    )
  end

  # What the compiled steps read of the schema registry and the API
  # definitions (`:schemas` and `:api_versions` in each step's identity):
  # `:live` and each step's own read for the tenant's live set; a named
  # environment's set reads its release's (`{:release, release}`, the
  # versions its activation recorded), as its interpreted set does
  # (`Engine`).
  defp view(opts) do
    %{
      schemas: Keyword.get(opts, :schemas, :live),
      api_versions: Keyword.get(opts, :api_versions, :unset)
    }
  end

  defp do_compile_pipelines(
         tenant_id,
         pipelines,
         version,
         include_source,
         {compiler_options, view},
         start_time
       ) do
    module_name = module_name_for_tenant(tenant_id, version)
    # Each pipeline literal carries its tenant for the runner's logs and telemetry.
    pipelines = Enum.map(pipelines, &Map.put(&1, "tenant_id", tenant_string(tenant_id)))

    source_code =
      module_name
      |> generate_optimized_module(pipelines, compiler_options, view)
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
          optimized: true,
          semantics_version: Matching.semantics_version(),
          plugin_sdk_version: Alternera.Plugin.sdk_version()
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
    Module.concat([Alternera.CompiledPipelines, :"Tenant#{clean_tenant_id}_v#{version}"])
  end

  defp build_entries(pipelines, view) do
    pipelines
    |> Enum.map(&build_entry(&1, view))
    |> Enum.reject(&(&1 == :never_matches))
    |> Enum.with_index()
  end

  defp generate_optimized_module(module_name, pipelines, compiler_options, view) do
    sorted_pipelines =
      pipelines
      |> Enum.filter(&(&1["enabled"] != false))
      |> Enum.sort_by(&(&1["priority"] || 100))

    # Extract compiler options for embedding
    record_execution = record_execution_option(compiler_options)

    # The registry's bodies read once for the whole list, and only when a
    # step names one (`SchemaRegistry.with_snapshot/3`), the tenant's:
    # every pipeline here is.
    entries =
      case sorted_pipelines do
        [%{"tenant_id" => tenant_id} | _] ->
          SchemaRegistry.with_snapshot(
            tenant_id,
            view.schemas,
            &build_entries(sorted_pipelines, Map.put(view, :lookup, &1))
          )

        none ->
          build_entries(none, Map.put(view, :lookup, nil))
      end

    """
    defmodule #{module_name} do
      @moduledoc \"\"\"
      Optimized compiled pipelines.
      Generated at: #{DateTime.utc_now() |> DateTime.to_iso8601()}
      Pipelines count: #{length(pipelines)}

      do_match clauses follow pipeline priority order; pipelines sharing an identical
      head share one clause. Facts the heads cannot prove are delegated to
      Alternera.Pipelines.Matcher — the interpreted matcher — so
      compiled and interpreted evaluation agree by construction. The cascade
      runs each matched pipeline's steps before evaluating later pipelines,
      re-deriving the match components the steps changed, exactly like
      interpreted cascade evaluation.

      The host slot (`dhost`) holds the request host normalised and reversed
      (`Alternera.HostPattern.reverse/1`): `api.example.com` is
      `"moc.elpmaxe.ipa"`. An exact host is that literal, and `*.example.com`
      is the prefix `<<"moc.elpmaxe."::binary, _, _::binary>>`, the extra
      byte keeping `example.com` itself out; Elixir can match a prefix but
      not a suffix. Each clause's comment names its host as written.
      \"\"\"

      def pipelines_metadata, do: #{code_literal(extract_pipelines_metadata(pipelines))}

      @doc "The compiled pipelines' match facts, in priority order (`Pipelines.AllowedMethods`)"
      def match_definitions, do: #{code_literal(extract_match_definitions(sorted_pipelines))}

      @doc "Returns whether pipeline execution should be recorded for this compiled version"
      def record_execution?, do: #{code_literal(record_execution)}

      @doc "The `Alternera.Matching.semantics_version/0` this module was compiled under"
      def semantics_version, do: #{Matching.semantics_version()}

      @doc "The `Alternera.Plugin.sdk_version/0` this module embeds its steps' prepared settings under"
      def plugin_sdk_version, do: #{Alternera.Plugin.sdk_version()}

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
  # What a step's preparation reads (`Runner.prepare/2`): the pipeline, and
  # the view's schemas, their bodies read ahead and its API versions.
  defp step_identity(pipeline, %{lookup: lookup} = view) do
    %{
      tenant_id: pipeline["tenant_id"],
      pipeline_id: pipeline["id"],
      pipeline_name: pipeline["name"]
    }
    |> then(&if(view.schemas == :live, do: &1, else: Map.put(&1, :schemas, view.schemas)))
    |> then(&if(lookup, do: Map.put(&1, :schema_lookup, lookup), else: &1))
    |> then(
      &if(view.api_versions == :unset,
        do: &1,
        else: Map.put(&1, :api_versions, view.api_versions)
      )
    )
  end

  defp matched_pipeline_data(pipeline, view) do
    identity = step_identity(pipeline, view)

    # Prepared once here (`Runner.prepare/2`): the sections and On error,
    # plugin modules, their prepared settings and each phase's context,
    # plain data embedded as a literal, so the request path builds none of
    # it.
    sections = Runner.prepare(pipeline, identity)

    Map.merge(sections, %{
      id: pipeline["id"],
      # The saved state compiled, which its executions record; nil when
      # the map has none (a caller that compiles maps of its own).
      revision: pipeline["revision"],
      name: pipeline["name"] || "",
      tenant_id: pipeline["tenant_id"],
      priority: pipeline["priority"] || 100,
      deadline_ms: pipeline["deadline_ms"] || Runner.default_timeout_ms(),
      # The pipeline's own body limit and what happens over it
      # (`BodyRewrite.hold_cap/3`); nil keeps the tenant's cap.
      body_max_bytes: pipeline["body_max_bytes"],
      over_limit: pipeline["over_limit"] || "refuse",
      # The level its failures are logged at (`Runner`'s `failure_level/2`).
      failure_log_level: pipeline["failure_log_level"] || "debug",
      # When its bodies' JSON index is built (`Runner.json_index/2`).
      request_body_index: body_index(pipeline, "request_body_index"),
      response_body_index: body_index(pipeline, "response_body_index"),
      # Its access block, checked as it is entered (`Pipelines.Access`).
      access_groups: pipeline["access_groups"] || [],
      access_clients: pipeline["access_clients"] || [],
      access_scopes: pipeline["access_scopes"] || [],
      # Its inner parameters, which the pipelines inside it fill and it
      # reads as `input` after its Continue, and the inner parameters
      # this one fills (`Runner`'s check, spec 059 FR-025, Q10).
      inner_parameters:
        pipeline["parameters"]
        |> Runner.prepare_parameters(identity)
        |> Declarations.inner_parameters(),
      outer_fills: Nesting.outer_fills(pipeline),
      # The context it declares, the names its steps may write (spec 063).
      context: ContextDeclarations.normalize(pipeline["context"]),
      # Whether the pipeline reads the request body, so a codec that matched
      # with the body assumed knows from the fired pipelines alone whether the
      # body decides (`Pipelines.BodyMatch`).
      body_conditions: body_conditions?(pipeline["conditions"]),
      directives: %{},
      step_outcomes: [],
      result: nil
    })
    |> put_path_template(pipeline["conditions"])
  end

  # A pipeline's `request_body_index` or `response_body_index`, `"auto"`
  # when it has none.
  defp body_index(%{} = map, key), do: Map.get(map, key) || "auto"

  # The template whose values the pipeline's steps read
  # (`Pipelines.PathParams`): the module embeds no conditions. Only a
  # pipeline with one carries the key.
  defp put_path_template(runtime, conditions) do
    case Pipelines.PathParams.template(conditions) do
      nil -> runtime
      template -> Map.put(runtime, :path_template, template)
    end
  end

  defp body_conditions?(conditions) when is_list(conditions),
    do: Enum.any?(conditions, &Pipelines.Matcher.body_condition?/1)

  defp body_conditions?(_conditions), do: false

  # The slots a pipelines clause head renders (no url slot: url conditions
  # stay residual).
  @head_slots [:method, :path, :host, :port, :header, :query]

  # A private pipeline (`Pipelines.Private`) matches no request.
  defp build_entry(%{"private" => true}, _view), do: :never_matches

  defp build_entry(%{"host_pattern" => host_pattern} = pipeline, view)
       when is_binary(host_pattern) do
    case Pipelines.Matcher.parse_host_pattern(host_pattern) do
      {:ok, _parsed} -> build_parsed_entry(pipeline, host_pattern, view)
      # The interpreted matcher matches no host with it (and logs why).
      {:error, _reason} -> :never_matches
    end
  end

  # compile_pattern(nil) returns nil and host_matches? is then false, so a
  # pipeline without a usable host pattern can never match.
  defp build_entry(_pipeline, _view), do: :never_matches

  defp build_parsed_entry(pipeline, host_pattern, view) do
    conditions = pipeline["conditions"] || []
    conditions = if is_list(conditions), do: conditions, else: []

    head = Matching.heads(conditions, host_pattern, slots: @head_slots, suffix_hosts: true)
    data = matched_pipeline_data(pipeline, view)

    residual =
      conditions
      |> Enum.with_index()
      |> Enum.reject(fn {_condition, index} -> MapSet.member?(head.covered, index) end)
      |> Enum.map(fn {condition, _index} -> condition end)

    %{
      pipeline: pipeline,
      head: %{
        method: head.method,
        tpath: head.path,
        dhost: head.host,
        port: head.port,
        headers: head.header,
        query: head.query
      },
      host_pattern: host_pattern,
      host_proven?: head.host_proven?,
      residual_conditions: residual,
      # From the prepared pivot, so a map in the shape before the flow
      # (`Runner.prepare/2` reads its `continue`) cascades as it is prepared.
      continue?: match?(%{kind: :continue}, Runner.pivot(data)),
      data: data
    }
  end

  # What `Pipelines.AllowedMethods` reads of each compiled pipeline: the
  # fields the interpreted cache's entries carry under the same keys, so
  # one function reads both, and `continue?` in place of the
  # Implementation those entries carry (`AllowedMethods.continue?/1`).
  defp extract_match_definitions(sorted_pipelines) do
    Enum.map(sorted_pipelines, fn pipeline ->
      %{
        id: pipeline["id"],
        priority: pipeline["priority"] || 100,
        host_pattern: pipeline["host_pattern"],
        conditions: pipeline["conditions"] || [],
        # A private pipeline matches no request, so it allows no method
        # (`AllowedMethods.pipeline_methods/2` reads this key).
        private: pipeline["private"] == true,
        continue?: Pipelines.AllowedMethods.continue?(pipeline)
      }
      # Who may run it, for a call with a draft token (`Access.live_refusal/2`).
      |> Map.merge(Pipelines.Access.block(pipeline))
    end)
  end

  defp extract_pipelines_metadata(pipelines) do
    # Use string keys to avoid keyword list syntax ambiguity in inspect output
    Enum.map(pipelines, fn pipeline ->
      %{
        "id" => pipeline["id"],
        "revision" => pipeline["revision"],
        "name" => pipeline["name"],
        "host_pattern" => pipeline["host_pattern"],
        "priority" => pipeline["priority"] || 100,
        "enabled" => pipeline["enabled"] != false,
        "before" => pipeline["before"] || [],
        "implementation" => pipeline["implementation"] || [],
        "after" => pipeline["after"] || [],
        "on_error" => pipeline["on_error"] || [],
        "deadline_ms" => pipeline["deadline_ms"],
        "body_max_bytes" => pipeline["body_max_bytes"],
        "over_limit" => pipeline["over_limit"] || "refuse",
        "failure_log_level" => pipeline["failure_log_level"] || "debug",
        "request_body_index" => body_index(pipeline, "request_body_index"),
        "response_body_index" => body_index(pipeline, "response_body_index")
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
  #   When a matched pipeline's flow continues the cascade runs its steps,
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

    api <> "\n" <> components <> "\n" <> dispatch <> generate_pipeline_matches(entries)
  end

  # Each pipeline's answer, `{index, payload}`, written once. `do_match` and
  # `try_pipeline` both return it, and inlining the literal in both put every
  # pipeline's prepared sections into the stored source twice (a tenant of 43
  # pipelines reached 953 KB, 92% of it those two copies). The whole tuple is
  # the literal, so the local call returns it without building or copying
  # anything.
  defp generate_pipeline_matches([]), do: ""

  defp generate_pipeline_matches(entries) do
    clauses =
      Enum.map_join(entries, "\n", fn {entry, index} ->
        entry_comment(entry, index) <>
          "defp pipeline_match(#{index}), do: #{code_literal({index, entry.data})}\n"
      end)

    "\n" <> clauses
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
    pipeline's On receive section (`Pipelines.Runner.cascade_step/2`) before
    later pipelines are matched, like the interpreted cascade does. A
    pipeline whose steps answered or failed ends the cascade.

    Returns nil if no pipeline matches, or `{transformed_request, pipelines}`
    where each pipeline carries its `directives`, `step_outcomes` and
    `result` — the caller must NOT run the steps again; it finishes the
    cascade (`Pipelines.Runner.finish_cascade/2`).
    """
    '''

    # With no flow that continues the first match ends the cascade, so the loop
    # collapses to a single dispatch.
    body =
      if cascade? do
        ~S'''
        def evaluate_cascade(request) do
          started = System.monotonic_time()

          case do_cascade(request, 0, match_slots(request), [], started) do
            {_request, []} -> nil
            {transformed_request, pipelines} -> {transformed_request, :lists.reverse(pipelines)}
          end
        end

        # `acc` holds the matched pipelines newest first. `started` is when
        # this pass's search began, its slots' derivation included: each
        # matched pipeline records the search as its `match_ns`.
        defp do_cascade(request, from_index, slots, acc, started) do
          case find_match(from_index, slots, request) do
            nil ->
              {request, acc}

            {index, matched_pipeline} ->
              match_ns = match_ns(started)

              {next_request, applied, continue?} =
                Alternera.Pipelines.Runner.cascade_step(matched_pipeline, request)

              acc = [Map.put(applied, :match_ns, match_ns) | acc]

              if continue? do
                started = System.monotonic_time()

                # Steps can change the host/path/headers later pipelines match
                # on, so the next pass re-derives every slot whose inputs changed.
                do_cascade(
                  next_request,
                  index + 1,
                  rederive_slots(next_request, request, slots),
                  acc,
                  started
                )
              else
                {next_request, acc}
              end
          end
        end

        defp match_ns(started),
          do: System.convert_time_unit(System.monotonic_time() - started, :native, :nanosecond)
        '''
      else
        ~S'''
        # No pipeline's flow in this version continues, so the first match ends
        # the cascade and no re-dispatch is possible.
        # The search, its slots' derivation included, is the match's
        # `match_ns`.
        def evaluate_cascade(request) do
          started = System.monotonic_time()

          case find_match(0, match_slots(request), request) do
            nil ->
              nil

            {_index, matched_pipeline} ->
              match_ns =
                System.convert_time_unit(System.monotonic_time() - started, :native, :nanosecond)

              {next_request, applied, _continue?} =
                Alternera.Pipelines.Runner.cascade_step(matched_pipeline, request)

              {next_request, [Map.put(applied, :match_ns, match_ns)]}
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
    {"method", "method_slot(request[:method])", "request[:method] === previous[:method]"},
    {"tpath", "tpath_slot(request[:path] || \"/\")", "request[:path] === previous[:path]"},
    {"dhost",
     "Alternera.HostPattern.reverse(Alternera.HostPattern.normalize(Alternera.Proxy.HttpUtils.get_host_from_request(request)) || \"\")",
     "Alternera.Proxy.HttpUtils.host_inputs_equal?(request, previous)"},
    {"port", "request[:port] || Alternera.Proxy.HttpUtils.extract_port_from_request(request)",
     "Alternera.Proxy.HttpUtils.port_inputs_equal?(request, previous)"},
    {"headers", "Alternera.Proxy.HttpUtils.normalize_headers(request[:headers] || %{})",
     "request[:headers] === previous[:headers]"},
    {"query_params",
     "Alternera.Proxy.HttpUtils.parse_query_string(request[:query_string] || \"\")",
     "request[:query_string] === previous[:query_string]"}
  ]

  # The method and path slots as the interpreted matcher derives them
  # (`Matching.Conditions` upcases the method, `Matching.Operators` trims
  # the path's leading slashes), with the common inputs answered by a
  # clause instead of a Unicode-aware `String` call.
  @method_slot_code ~s"""
  defp method_slot(method)
       when method in ~w(GET POST PUT PATCH DELETE HEAD OPTIONS CONNECT TRACE),
       do: method

  defp method_slot(method), do: String.upcase(to_string(method || ""))
  """

  @tpath_slot_code ~s"""
  defp tpath_slot("/" <> path), do: tpath_slot(path)
  defp tpath_slot(path), do: path
  """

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
    # dhost is the normalised host reversed, so a `*.suffix` host is a
    # prefix the clause heads can match (see the moduledoc).
    defp match_slots(#{request_var}) do
      {
    #{initial}
      }
    end
    #{rederive}
    defp find_match(from_index, #{slots_pattern}, request) do
      dispatch(from_index, #{args}, request)
    end
    #{if used.("method"), do: @method_slot_code, else: ""}
    #{if used.("tpath"), do: @tpath_slot_code, else: ""}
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
          pipeline_match(#{index})
        end
      end
      """
    else
      """
      defp do_match(#{pure_args(leader, [])}) do
        pipeline_match(#{index})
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
        pipeline_match(#{index})
      else
        #{fallthrough_code}
      end
    """
  end

  defp branch_code(branches, fallthrough_code) do
    clauses =
      Enum.map_join(branches, "\n\n", fn {entry, index} ->
        check = if body_checks?(entry), do: body_check_code(entry), else: "true"
        "    #{check} ->\n      pipeline_match(#{index})"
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
          pipeline_match(#{index})
        end
      end
      """
    else
      """
      defp try_pipeline(#{index}, #{pure_args(entry, [])}) do
        pipeline_match(#{index})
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
        "Alternera.Pipelines.Matcher.compiled_pipeline_matches?(" <>
          "#{code_literal(entry.host_pattern)}, #{code_literal(conditions)}, request)"

      not entry.host_proven? ->
        "Alternera.Pipelines.Matcher.compiled_host_matches?(" <>
          "#{code_literal(entry.host_pattern)}, request)"

      true ->
        "Alternera.Pipelines.Matcher.compiled_conditions_match?(" <>
          "#{code_literal(conditions)}, request)"
    end
  end

  defp entry_comment(entry, index) do
    pipeline = entry.pipeline

    """
    # Pipeline #{index}: #{sanitize_for_comment(pipeline["name"] || "Unnamed")}
    # ID: #{sanitize_for_comment(to_string(pipeline["id"] || "?"))} | Priority: #{sanitize_for_comment(pipeline["priority"] || 100)}#{if entry.continue?, do: " | continue", else: ""}
    # Host: #{host_comment(entry)}
    """
  end

  # The host as the user wrote it (the head holds it reversed), and the
  # port the head proves, if any.
  defp host_comment(entry) do
    host =
      case entry.host_pattern do
        pattern when pattern in [nil, "", "*"] -> "any"
        pattern -> sanitize_for_comment(pattern)
      end

    case entry.head.port do
      {:exact, port} -> "#{host} · Port: #{port}"
      :any -> host
    end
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
      {"dhost", host_pattern(head.dhost)},
      {"port", exact_pattern(head.port)},
      {"headers", map_pattern(head.headers)},
      {"query_params", map_pattern(head.query)},
      {"request", nil}
    ]
  end

  defp exact_pattern({:exact, value}), do: code_literal(value)
  defp exact_pattern(:any), do: nil

  # The host slot holds the normalised host reversed (`HostPattern.reverse/1`),
  # so an exact host is a literal and a `*.suffix` a prefix: the reversed
  # `"." <> suffix` and at least one more byte, since a suffix never matches
  # its apex.
  defp host_pattern({:exact, host}), do: code_literal(HostPattern.reverse(host))

  defp host_pattern({:suffix, suffix}),
    do: "<<#{code_literal(HostPattern.reverse("." <> suffix))}::binary, _, _::binary>>"

  defp host_pattern(:any), do: nil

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
      host_disjoint?(a.dhost, b.dhost) or
      exact_conflict?(a.port, b.port) or
      tpath_disjoint?(a.tpath, b.tpath) or
      map_conflict?(a.headers, b.headers) or
      map_conflict?(a.query, b.query)
  end

  defp exact_conflict?({:exact, a}, {:exact, b}), do: a != b
  defp exact_conflict?(_, _), do: false

  defp host_disjoint?({:exact, a}, {:exact, b}), do: a != b
  defp host_disjoint?({:exact, host}, {:suffix, suffix}), do: not below?(host, suffix)
  defp host_disjoint?({:suffix, suffix}, {:exact, host}), do: not below?(host, suffix)

  defp host_disjoint?({:suffix, a}, {:suffix, b}),
    do: not (a == b or below?(a, b) or below?(b, a))

  defp host_disjoint?(_, _), do: false

  defp below?(host, suffix), do: String.ends_with?(host, "." <> suffix)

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
  #
  # The patterns are read by `Pipelines.Matcher.parse_host_pattern/1`, the
  # parser the interpreted matcher uses, and grouped by tier the way
  # `HostPattern.Index.any_for?/2` reads them: exact hosts, `*.suffix`
  # suffixes (any depth, never the apex), and any host, which makes the
  # answer `true` for every host. A pattern the parser refuses (one that
  # does not parse, a glob, a regex, a `:port`) matches nothing and is left
  # out, so no regex is ever run here.
  defp generate_host_check_function(pipelines) do
    parsed =
      pipelines
      |> Enum.reject(&(&1["private"] == true))
      |> Enum.map(& &1["host_pattern"])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.flat_map(fn pattern ->
        case Pipelines.Matcher.parse_host_pattern(pattern) do
          {:ok, parsed} -> [parsed]
          # Logged by parse_host_pattern/1; it matches no host.
          {:error, _reason} -> []
        end
      end)

    # A catch-all pattern (`HostPattern`'s `:any` tier: "*", ".*", "^.*$")
    # means all hosts have pipelines.
    if :any in parsed do
      ~s'''
      @doc """
      Checks if any pipeline's host_pattern could match the given host.
      Returns true if there are potentially matching pipelines, false otherwise.
      """
      def has_pipelines_for_host?(_host), do: true
      '''
    else
      generate_host_pattern_checks(parsed)
    end
  end

  # Generate the has_pipelines_for_host? function with one check per tier.
  # The host is normalised as the interpreted matcher normalises it
  # (`HostPattern.normalize/1`: downcased, trailing dot and port stripped).
  defp generate_host_pattern_checks(parsed) do
    exact_hosts = for {:exact, host, _port} <- parsed, uniq: true, do: host
    suffixes = for {:suffix, suffix, _port} <- parsed, uniq: true, do: "." <> suffix

    checks =
      [exact_host_check(exact_hosts), suffix_host_check(suffixes)]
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
            case Alternera.HostPattern.normalize(host) do
              nil ->
                false

              host ->
                #{Enum.join(parts, " or\n        ")}
            end
          end

          def has_pipelines_for_host?(_), do: false
          """
    end
  end

  defp exact_host_check([]), do: nil
  defp exact_host_check(exact_hosts), do: "host in #{code_literal(exact_hosts)}"

  defp suffix_host_check([]), do: nil
  defp suffix_host_check(suffixes), do: "String.ends_with?(host, #{code_literal(suffixes)})"
end
