defmodule AlterneraProxy.Testing.TestsCompiler do
  @moduledoc """
  Compiler that generates optimized pattern-matching based tests for mocks and spies.

  ## Matching strategy (semantic parity with interpreted matching)

  The generated module dispatches through a multi-clause `do_match` function
  whose clauses follow the interpreted matcher's order (priority ascending,
  then inserted_at ascending) — the BEAM's pattern-match compiler turns the
  clause heads into an efficient decision tree. A head only encodes facts
  that are provably equivalent to what the evaluator computes: exact method,
  exact host, path equals/starts_with, header/query equals, and — via a
  normalized request URL computed once per call with
  `ConditionEvaluator.normalized_request_url/1` — url
  equals/equals_without_query/starts_with patterns.

  Everything a head cannot fully prove stays in the clause body: the runtime
  enabled-state check (unless compiled with `runtime_toggling: false`) and
  any residual conditions, re-evaluated through
  `AlterneraProxy.Testing.ConditionEvaluator` — the same implementation the
  interpreted matcher uses — so compiled and interpreted matching agree by
  construction, including client_ip, protocol, port, boolean, regex
  operators, body conditions and `{{VARIABLE}}` substitution.

  ## Fallthrough

  Interpreted matching continues scanning when a test fails, but Elixir
  cannot fall through from a clause body to the next clause. Two mechanisms
  cover that, both decided at compile time:

  1. Tests with an IDENTICAL head share one clause and try their body checks
     in order through a `cond` — the head is already proven for all of them.
  2. Otherwise the clause falls through to the first LATER test whose head is
     not provably disjoint from its own (`heads_disjoint?/2`), via a cold
     `resume/9` + `try_test/9` walk. When no later head can match the same
     request, the fallthrough is `nil` and no walk is emitted at all.

  Because a head is a *necessary* condition for its test to match, disjoint
  heads mean the later test cannot match a request that matched the earlier
  one — in compiled and interpreted matching alike. Undecidable cases are
  treated as overlapping, which only costs a redundant fallthrough edge.

  For a tenant whose tests pin distinct URLs — the common auto-mock shape —
  nothing overlaps, so no fallthrough is generated even with runtime
  toggling on. With `runtime_toggling: false` the bodies are empty too and
  the module is pure pattern matching.
  """

  require Logger

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Matching
  alias AlterneraProxy.Pipelines.PathParams
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Assertions.IgnoreFields
  alias AlterneraProxy.Testing.ConditionEvaluator
  alias AlterneraProxy.Testing.MockScript
  alias AlterneraProxy.Testing.TestHost
  alias AlterneraProxy.Testing.TestsStorage

  @doc """
  Compiles tests for a tenant into an optimized BEAM module.

  ## Options
  - `:version` - Required. Version number for the compiled module
  - `:test_type` - Required. Either :mock or :spy (generates separate modules)
  - `:include_source` - Include source code in result (default: true)
  - `:name` - Optional label for this compiled version (shown in version lists)
  - `:include_disabled` - Include disabled tests in the module (default: true).
    Disabled tests are compiled with a runtime enabled-check, so re-enabling a
    test takes effect without a recompile. When false, disabled tests are left
    out entirely and a later re-enable needs a recompile to take effect.
  - `:runtime_toggling` - Compile in the runtime enabled-state check
    (default: true). When false, the check is omitted entirely — the module
    only contains tests enabled at compile time (implies
    `include_disabled: false`) and later enable/disable toggles have NO
    effect on this version until a recompile. Bodies with nothing left to
    check collapse into pure pattern-match clauses.
  - `:test_ids` - Optional list of test ids to include. When given, only those
    tests (of the matching test type) are compiled; an empty selection is an
    error.
  """
  @spec compile_tests(binary(), [map()], keyword()) :: {:ok, map()} | {:error, term()}
  def compile_tests(tenant_id, tests, opts \\ []) do
    version = Keyword.fetch!(opts, :version)
    test_type = Keyword.fetch!(opts, :test_type)
    include_source = Keyword.get(opts, :include_source, true)
    name = normalize_version_name(Keyword.get(opts, :name))
    runtime_toggling = Keyword.get(opts, :runtime_toggling, true)
    # A static module never consults the runtime enabled state, so a disabled
    # test in it could never serve — leave them out regardless of the option.
    include_disabled = Keyword.get(opts, :include_disabled, true) and runtime_toggling
    test_ids = Keyword.get(opts, :test_ids)

    start_time = System.monotonic_time(:microsecond)

    with {:ok, selected_tests} <- select_tests(tests, test_type, include_disabled, test_ids) do
      do_compile_tests(
        tenant_id,
        selected_tests,
        version,
        test_type,
        include_source,
        %{
          name: name,
          include_disabled: include_disabled,
          runtime_toggling: runtime_toggling,
          test_ids: test_ids
        },
        start_time
      )
    end
  end

  defp do_compile_tests(
         tenant_id,
         tests,
         version,
         test_type,
         include_source,
         options,
         start_time
       ) do
    module_name = module_name_for_tenant(tenant_id, version, test_type)

    source_code =
      module_name
      |> generate_optimized_module(tenant_id, tests, test_type, options.runtime_toggling)
      |> format_generated_source(tenant_id)

    duplicate_warnings = duplicate_warnings(tenant_id, test_type, tests)

    case compile_source(source_code, module_name) do
      [{^module_name, bytecode}] ->
        compilation_time = System.monotonic_time(:microsecond) - start_time

        metadata = %{
          tenant_id: tenant_id,
          version: version,
          test_type: test_type,
          tests_count: length(tests),
          tests_hash: TestsStorage.calculate_tests_hash(tests),
          name: options.name,
          include_disabled: options.include_disabled,
          runtime_toggling: options.runtime_toggling,
          test_ids: options.test_ids,
          duplicate_warnings: duplicate_warnings,
          compilation_time_us: compilation_time,
          compiled_at: DateTime.utc_now(),
          optimized: true,
          semantics_version: Matching.semantics_version()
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
          "Compiled optimized tests for tenant #{tenant_id} v#{version} in #{div(compilation_time, 1000)}ms"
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

  @doc """
  Compiles tests for a tenant and stores the result.

  ## Options
  - `:version` - Version number (auto-incremented if not provided)
  - `:test_type` - Required. Either :mock or :spy
  - `:name`, `:include_disabled`, `:runtime_toggling`, `:test_ids` - See
    `compile_tests/3`
  """
  @spec compile_and_store(binary(), [map()], keyword()) :: {:ok, map()} | {:error, term()}
  def compile_and_store(tenant_id, tests, opts \\ []) do
    test_type = Keyword.fetch!(opts, :test_type)

    version =
      Keyword.get_lazy(opts, :version, fn -> get_next_version_by_type(tenant_id, test_type) end)

    opts = Keyword.put(opts, :version, version)

    with {:ok, result} <- compile_tests(tenant_id, tests, opts),
         :ok <- store_result(tenant_id, version, result),
         {:ok, _} <- record_compilation_by_type(tenant_id, test_type, version, result) do
      {:ok, result}
    end
  end

  @doc """
  Returns the module name for a tenant's compiled tests.

  ## Parameters
  - `tenant_id` - Tenant UUID
  - `version` - Version number
  - `test_type` - :mock or :spy (determines module namespace)
  """
  @spec module_name_for_tenant(binary(), integer(), atom()) :: atom()
  def module_name_for_tenant(tenant_id, version, test_type) do
    clean_tenant_id = String.replace(tenant_id_string(tenant_id), "-", "")

    # Separate namespaces for mocks and spies
    namespace =
      case test_type do
        :mock -> AlterneraProxy.CompiledMocks
        :spy -> AlterneraProxy.CompiledSpies
        _ -> AlterneraProxy.CompiledTests
      end

    Module.concat([namespace, :"Tenant#{clean_tenant_id}_v#{version}"])
  end

  defp tenant_id_string(tenant_id) do
    case tenant_id do
      <<_::binary-16>> -> Ecto.UUID.load!(tenant_id)
      str when is_binary(str) -> str
    end
  end

  # Private functions

  # Compiles generated source while capturing compiler diagnostics, so a failed
  # compile raises with the actual errors instead of "errors have been logged"
  # (which go to stderr and never reach the log files).
  defp compile_source(source_code, module_name) do
    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          {:ok, Code.compile_string(source_code, "#{module_name}.ex")}
        rescue
          error -> {:error, error}
        end
      end)

    case result do
      {:ok, modules} ->
        modules

      {:error, error} ->
        errors =
          diagnostics
          |> Enum.filter(&(&1.severity == :error))
          |> Enum.map_join("; ", fn d -> "#{inspect(d.position)}: #{d.message}" end)

        raise CompileError,
          file: "#{module_name}.ex",
          description: "#{Exception.message(error)} — #{errors}"
    end
  end

  # Pretty-print the generated module: the source is stored and shown in the
  # UI, so it should read like hand-written code. Formatting failures are not
  # fatal — the unformatted source compiles the same.
  defp format_generated_source(source, tenant_id) do
    IO.iodata_to_binary([Code.format_string!(source), "\n"])
  rescue
    error ->
      Logger.warning(
        "Failed to format generated test module source for tenant #{tenant_id}: #{inspect(error)}"
      )

      source
  end

  defp normalize_version_name(nil), do: nil

  defp normalize_version_name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> String.slice(trimmed, 0, 100)
    end
  end

  @doc """
  Whether a test passes the `:include_disabled` / `:test_ids` compile options
  (type filtering aside). `selected_ids` is a MapSet of test id strings, or
  nil for "all tests". Shared with callers that need to predict which tests a
  compile pass will cover (e.g. the MCP compile_tests action).
  """
  @spec selectable?(map(), boolean(), MapSet.t() | nil) :: boolean()
  def selectable?(test, include_disabled, selected_ids) do
    (include_disabled or test_enabled?(test)) and
      (selected_ids == nil or MapSet.member?(selected_ids, to_string(get_field(test, "id"))))
  end

  @doc """
  Normalizes the `:test_ids` compile option into the MapSet `selectable?/3`
  expects: nil stays nil ("all tests"), a list becomes a set of id strings.
  """
  @spec selected_id_set([binary()] | nil) :: MapSet.t() | nil
  def selected_id_set(nil), do: nil
  def selected_id_set(ids) when is_list(ids), do: MapSet.new(ids, &to_string/1)

  # Narrow the input to the tests this module should contain: the requested
  # type, optionally only enabled tests, optionally only an explicit selection.
  defp select_tests(tests, test_type, include_disabled, test_ids) do
    selected_ids = selected_id_set(test_ids)

    selected =
      Enum.filter(tests, fn test ->
        type_matches? =
          case test_type do
            :mock -> mock_test?(test)
            :spy -> spy_test?(test)
            _ -> false
          end

        type_matches? and selectable?(test, include_disabled, selected_ids)
      end)

    if test_ids != nil and selected == [] do
      {:error, "Test selection matched no #{test_type} tests"}
    else
      {:ok, selected}
    end
  end

  defp get_next_version_by_type(tenant_id, test_type) do
    case TestsStorage.get_latest_version_by_type(tenant_id, test_type) do
      {:ok, nil} -> 1
      {:ok, version} -> version + 1
      {:error, _} -> 1
    end
  end

  defp store_result(tenant_id, version, result) do
    TestsStorage.store_bytecode(
      tenant_id,
      version,
      result.module_name,
      result.bytecode,
      Map.get(result, :source),
      result.metadata
    )
  end

  defp record_compilation_by_type(tenant_id, test_type, version, result) do
    TestsStorage.record_successful_compilation_by_type(
      tenant_id,
      test_type,
      version,
      result.metadata.tests_hash,
      result.metadata.compilation_time_us
    )
  end

  # ---------------------------------------------------------------------------
  # Duplicate-condition detection
  # ---------------------------------------------------------------------------

  @doc """
  Groups tests whose enabled match conditions are semantically identical
  (same normalized condition set). Within a group only the first test in
  interpreted matching order (priority asc, inserted_at asc) can ever match;
  the rest are shadowed while it stays enabled. Typical source: re-recorded
  auto-mocks for the same request.

  Only enabled tests participate: a disabled test neither shadows others
  (match time skips it, so the next duplicate really does serve) nor is
  reported as shadowed (it cannot match regardless).

  Detection is syntactic over normalized conditions (operator defaults
  applied, key aliases resolved, header fields downcased, methods upcased,
  string ports parsed) — it will not recognize equivalences across different
  representations such as a `path equals` condition versus the same path
  inside a `url equals` condition.

  Accepts test maps (string or atom keys) or `Test` structs. Tests without
  conditions are ignored (they can never match by conditions).

  Returns a list of groups, each a list of `%{id, name, enabled, priority}`
  in shadowing order (the first entry wins).
  """
  @spec duplicate_condition_groups([map()]) :: [[map()]]
  def duplicate_condition_groups(tests) do
    tests
    |> Enum.filter(&test_enabled?/1)
    |> Enum.reject(&no_conditions?/1)
    |> sort_tests_for_matching()
    |> Enum.group_by(&conditions_fingerprint/1)
    |> Map.values()
    |> Enum.filter(&(length(&1) > 1))
    |> Enum.map(fn group ->
      Enum.map(group, fn test ->
        %{
          id: get_field(test, "id"),
          name: get_field(test, "name"),
          enabled: test_enabled?(test),
          priority: get_priority(test)
        }
      end)
    end)
    |> Enum.sort_by(fn [first | _] -> {first.priority, to_string(first.name)} end)
  end

  # Flattens duplicate groups into per-shadowed-test warning entries for the
  # compile result metadata, and logs them (compiled matching is
  # authoritative, so an unreachable test is worth a warning in the logs).
  defp duplicate_warnings(tenant_id, test_type, tests) do
    warnings =
      tests
      |> duplicate_condition_groups()
      |> Enum.flat_map(fn [winner | shadowed] ->
        Enum.map(shadowed, fn test ->
          %{
            test_id: test.id,
            test_name: test.name,
            shadowed_by_id: winner.id,
            shadowed_by_name: winner.name
          }
        end)
      end)

    if warnings != [] do
      described =
        Enum.map_join(warnings, "; ", fn w ->
          "#{w.test_name} (#{w.test_id}) shadowed by #{w.shadowed_by_name} (#{w.shadowed_by_id})"
        end)

      Logger.warning(
        "Compiling #{test_type} tests for tenant #{tenant_id}: #{length(warnings)} test(s) " <>
          "have identical match conditions to an earlier test and can never match: #{described}"
      )
    end

    warnings
  end

  defp no_conditions?(test) do
    raw = get_in_map(test, ["conditions"]) || get_in_map(test, [:conditions])
    raw in [nil, %{}, []]
  end

  # The host pattern is part of what a test matches: two tests with the same
  # conditions for different hosts do not shadow each other.
  defp conditions_fingerprint(test) do
    raw = get_in_map(test, ["conditions"]) || get_in_map(test, [:conditions]) || %{}

    conditions =
      raw
      |> ConditionEvaluator.enabled_conditions()
      |> MapSet.new(&condition_fingerprint/1)

    host =
      case HostPattern.parse(test_host_pattern(test)) do
        {:ok, parsed} -> HostPattern.to_string(parsed)
        {:error, _reason} -> test_host_pattern(test)
      end

    {host, conditions}
  end

  # Canonical, semantics-preserving form of a single condition, mirroring the
  # defaults and key aliases ConditionEvaluator applies at evaluation time.
  defp condition_fingerprint(%{"type" => "url"} = c) do
    {:url, operator(c, "equals"), String.trim(to_string(Map.get(c, "pattern") || ""))}
  end

  # Host equality is case-insensitive (`Matching.Conditions`), so two equals
  # conditions differing only in case are the same condition. The other host
  # operators compare the value as written.
  defp condition_fingerprint(%{"type" => "host"} = c) do
    operator = ConditionEvaluator.canonical_operator("host", operator(c, "equals"))
    value = ConditionEvaluator.host_pattern(c)

    if operator in ["starts_with", "contains", "regex", "wildcard"],
      do: {:host, operator, value},
      else: {:host, "equals", String.downcase(value)}
  end

  defp condition_fingerprint(%{"type" => "path"} = c) do
    {:path, ConditionEvaluator.canonical_operator("path", operator(c, "equals")),
     Map.get(c, "pattern") || Map.get(c, "value", "")}
  end

  defp condition_fingerprint(%{"type" => "method", "value" => value} = _c) do
    methods =
      value
      |> List.wrap()
      |> Enum.map(&String.upcase(to_string(&1)))
      |> Enum.uniq()
      |> Enum.sort()

    {:method, methods}
  end

  defp condition_fingerprint(%{"type" => "header"} = c) do
    field = String.downcase(to_string(Map.get(c, "field") || Map.get(c, "name") || ""))
    {:header, operator(c, "equals"), field, Map.get(c, "value")}
  end

  defp condition_fingerprint(%{"type" => "query"} = c) do
    field = Map.get(c, "field") || Map.get(c, "name") || ""
    {:query, operator(c, "equals"), field, Map.get(c, "value")}
  end

  defp condition_fingerprint(%{"type" => "protocol", "value" => value}) do
    {:protocol, String.downcase(to_string(value))}
  end

  defp condition_fingerprint(%{"type" => "port", "value" => value}) do
    canonical =
      with true <- is_binary(value),
           {port, ""} <- Integer.parse(value) do
        port
      else
        _ -> value
      end

    {:port, canonical}
  end

  defp condition_fingerprint(%{"type" => "client_ip"} = c) do
    {:client_ip, operator(c, "equals"), Map.get(c, "pattern") || Map.get(c, "value", "")}
  end

  defp condition_fingerprint(%{"type" => "proxy_user"} = c) do
    {:proxy_user, Map.get(c, "value")}
  end

  defp condition_fingerprint(%{"type" => "caller_group"} = c) do
    {:caller_group, Map.get(c, "value")}
  end

  defp condition_fingerprint(%{"type" => "caller_scope"} = c) do
    {:caller_scope, Map.get(c, "value")}
  end

  defp condition_fingerprint(%{"type" => "boolean", "field" => field, "value" => value}) do
    {:boolean, field, value in [true, "true", 1, "1"]}
  end

  defp condition_fingerprint(%{"type" => "request_body"} = c) do
    {:request_body, operator(c, "contains"), Map.get(c, "value", "")}
  end

  defp condition_fingerprint(%{"type" => "request_body_json"} = c) do
    {:request_body_json, operator(c, "json_path"), Map.get(c, "json_path", "$"),
     nilify_empty(Map.get(c, "expected_value"))}
  end

  defp condition_fingerprint(%{"type" => "request_body_xml"} = c) do
    {:request_body_xml, operator(c, "xpath"), Map.get(c, "xpath", "//root"),
     nilify_empty(Map.get(c, "expected_value"))}
  end

  # Unknown or malformed conditions (a type clause above with missing
  # required keys falls through to here too): keep the raw map so only
  # byte-identical conditions compare equal.
  defp condition_fingerprint(c), do: {:other, c}

  defp operator(condition, default) do
    Map.get(condition, "operator") || default
  end

  defp nilify_empty(""), do: nil
  defp nilify_empty(value), do: value

  # ---------------------------------------------------------------------------
  # Module generation
  # ---------------------------------------------------------------------------

  defp generate_optimized_module(module_name, tenant_id, tests, test_type, runtime_toggling) do
    # Filter to tests of the specified type, sorted exactly like the
    # interpreted matcher's :list_enabled read (priority asc, inserted_at asc).
    # With runtime toggling, disabled tests may be compiled in too — enabled
    # state is then checked at runtime.
    filtered_tests =
      tests
      |> Enum.filter(fn test ->
        case test_type do
          :mock -> mock_test?(test)
          :spy -> spy_test?(test)
          _ -> false
        end
      end)
      |> sort_tests_for_matching()

    tenant = tenant_id_string(tenant_id)

    # The tenant's global assertion ignore paths are baked in as a COMPILE-TIME
    # snapshot, so a compiled module is a complete description of what it
    # compares. The evaluator also folds in whatever the tenant has configured
    # NOW (`TestExecutor.evaluate_mock_request_assertions/4`), and the merge is
    # a union: adding a path takes effect immediately, while REMOVING one keeps
    # applying to already-compiled modules until they are recompiled.
    global_ignore_paths = compile_time_global_ignore_paths(tenant)

    entries =
      filtered_tests
      |> Enum.map(&build_entry(&1, tenant, test_type, runtime_toggling, global_ignore_paths))
      |> Enum.reject(&(&1 == :never_matches))
      |> Enum.with_index()

    # Count enabled for display
    enabled_count = Enum.count(filtered_tests, &test_enabled?/1)
    type_label = if test_type == :mock, do: "Mocks", else: "Spies"

    mode_doc =
      if runtime_toggling do
        """
        Each clause body re-checks the runtime enabled state; a body-check
        miss falls through to whichever later test could still match, so
        runtime toggles and residual conditions keep exact interpreted
        semantics.
        """
      else
        """
        Compiled WITHOUT runtime toggling: only tests enabled at compile time
        are present and no runtime enabled-state check is emitted — later
        enable/disable toggles do not affect this version until a recompile.
        """
      end

    """
    defmodule #{module_name} do
      @moduledoc \"\"\"
      Optimized compiled #{type_label} using pattern matching.
      Generated at: #{DateTime.utc_now() |> DateTime.to_iso8601()}
      #{type_label}: #{length(filtered_tests)} (#{enabled_count} enabled)

      do_match clauses follow interpreted-matcher order (priority asc,
      inserted_at asc); tests sharing an identical head share one clause.
      Conditions not proven by the clause heads are delegated to
      AlterneraProxy.Testing.ConditionEvaluator for exact semantic parity
      with interpreted matching.
      #{mode_doc}  \"\"\"

      def tests_metadata, do: #{code_literal(extract_tests_metadata(filtered_tests))}
      def test_type, do: #{inspect(test_type)}

      # Whether this module consults the runtime enabled-state overlay. The
      # clause bodies do it themselves when true, so TestsRuntime must not
      # apply a second check on top: for a static module that check would
      # re-introduce exactly the runtime toggling this mode exists to avoid.
      # Modules compiled before this function existed do not export it, and
      # TestsRuntime keeps checking on their behalf.
      def runtime_toggling?, do: #{runtime_toggling}

      @doc "The `AlterneraProxy.Matching.semantics_version/0` this module was compiled under"
      def semantics_version, do: #{Matching.semantics_version()}

      #{generate_match_function(test_type, entries)}

      #{generate_has_tests_for_host_function(entries)}

      #{generate_module_helpers()}
    end
    """
  end

  # Build the per-test codegen entry: head patterns (sound prefilters) and the
  # conditions that must be (re-)evaluated in the body via ConditionEvaluator.
  # Returns :never_matches for tests the interpreted matcher can never match
  # by conditions (no conditions at all).
  defp build_entry(test, tenant, test_type, runtime_toggling, global_ignore_paths) do
    raw_conditions = get_in_map(test, ["conditions"]) || get_in_map(test, [:conditions]) || %{}

    if raw_conditions == %{} or raw_conditions == [] do
      # Interpreted semantics: a test without conditions never matches by
      # conditions (only via explicit test-id headers) — skip it entirely.
      :never_matches
    else
      enabled_conditions = ConditionEvaluator.enabled_conditions(raw_conditions)
      host_pattern = test_host_pattern(test)
      {head, covered, host_proven?} = build_head(enabled_conditions, host_pattern)
      # A host pattern the head cannot prove (`*.suffix`, the pattern tier,
      # an exact host with a port, one that does not parse) is re-checked in
      # the clause body, as the interpreted matcher checks it.
      host_check = if host_proven?, do: nil, else: host_pattern

      body_conditions =
        enabled_conditions
        |> Enum.with_index()
        |> Enum.reject(fn {_condition, index} -> MapSet.member?(covered, index) end)
        |> Enum.map(fn {condition, _index} -> condition end)

      var_scope =
        if ConditionEvaluator.needs_variables?(enabled_conditions) do
          {tenant, get_field(test, "environment_id")}
        else
          nil
        end

      %{
        test: test,
        tenant: tenant,
        head: head,
        body_conditions: body_conditions,
        # Whether the clause body has anything left to verify after the head:
        # the runtime enabled check and/or delegated conditions. A check-free
        # clause is a pure pattern match (no resume edge needed).
        has_body_checks?: runtime_toggling or body_conditions != [] or host_check != nil,
        runtime_toggling: runtime_toggling,
        var_scope: var_scope,
        host_check: host_check,
        host_scope: host_scope(test, head),
        data: build_inline_test_data(test, test_type, global_ignore_paths)
      }
    end
  end

  # -- Head extraction --------------------------------------------------------
  #
  # The head comes from `AlterneraProxy.Matching.heads/3`, shared with the
  # pipelines compiler. A fact is baked only when the head check is NECESSARY
  # for the condition to match; conditions whose head check is also
  # SUFFICIENT are left out of the body (`covered`). The runtime slots the
  # head is compared against are derived in the generated match function the
  # way `Matching.Heads` documents: the path leading-slash-trimmed, the host
  # `HostPattern.normalize/1`d. url equals/equals_without_query/starts_with conditions are
  # proven in full against the per-request normalized URL; their host/path
  # also stay in the head as prefilters for decision-tree selectivity.
  #
  # The test's `host_pattern` is the second argument: an exact host is baked
  # into the host slot. There is no port slot in the generated match (the
  # request port is not a positional argument), so `:port` is not offered
  # and an exact host with a port comes back unproven, for the body.

  @head_slots [:method, :path, :host, :header, :query, :url]

  defp build_head(enabled_conditions, host_pattern) do
    head = Matching.heads(enabled_conditions, host_pattern, slots: @head_slots)

    {%{
       method: head.method,
       host: head.host,
       path: head.path,
       headers: head.header,
       query: head.query,
       url: head.url
     }, head.covered, head.host_proven?}
  end

  defp test_host_pattern(test) do
    case get_field(test, "host_pattern") do
      pattern when is_binary(pattern) and pattern != "" -> pattern
      _ -> nil
    end
  end

  # What `has_tests_for_host?/1` files the test under: the tier of its host
  # pattern, or of the pattern its conditions pin it to
  # (`TestHost.index_pattern/1`, the interpreted matcher's host index), else
  # an exact host the head bakes, else any host. Ports are dropped: the
  # question is only whether the host could have tests. A host pattern that
  # does not parse matches no host, so its test is filed nowhere.
  defp host_scope(test, head) do
    case HostPattern.parse(TestHost.index_pattern(test)) do
      {:ok, :any} -> head_host_scope(head)
      {:ok, {:exact, host, _port}} -> {:exact, host}
      {:ok, {tier, value, _port}} -> {:other, HostPattern.to_string({tier, value, nil})}
      {:error, _reason} -> :none
    end
  end

  defp head_host_scope(%{host: {:exact, host}}), do: {:exact, host}
  defp head_host_scope(%{host: {:prefilter, host}}), do: {:exact, host}
  defp head_host_scope(_), do: :any

  # -- Match function generation ----------------------------------------------
  #
  # Layout of the generated matcher:
  #
  #   match_mock/8 — computes the normalized request URL once, then calls
  #   do_match/8: pattern-matched clauses in interpreted order plus a final
  #   catch-all.
  #
  # Tests sharing an IDENTICAL head share one clause, which tries their body
  # checks in order through a cond — the head is already proven for all of
  # them, so nothing has to be re-checked.
  #
  # A clause whose body checks all fail must continue the interpreted scan,
  # but Elixir cannot fall through from a body to the next clause. So each
  # clause gets a fallthrough target computed at compile time: the first
  # LATER test whose head is not provably disjoint from this one. When no
  # later head can match the same request, the fallthrough is simply `nil`
  # and no scan is emitted; otherwise the clause calls resume/9, which walks
  # the remaining tests via try_test/9 (the cold path). resume/try_test are
  # only generated when some clause actually needs them.

  @slot_vars ~w(method path host headers query_params nurl nurl_nq request)

  defp generate_match_function(test_type, entries) do
    function_name = if test_type == :mock, do: "match_mock", else: "match_spy"

    doc = """
    @doc \"\"\"
    Matches incoming requests against compiled #{test_type} tests.
    Returns {:match, data, match_info} or nil if no match.

    The optional `request` argument is the raw request map; it is consulted
    for conditions that need more context than the positional arguments
    (client_ip, port, query_string, url building, bodies, ...).
    \"\"\"
    def #{function_name}(method, path, host, headers \\\\ %{}, query_params \\\\ %{}, body \\\\ nil, scheme \\\\ "https", request \\\\ %{})
    """

    doc <> "\n" <> generate_main_clause(function_name, entries) <> generate_dispatch(entries)
  end

  defp generate_main_clause(function_name, []) do
    """
    def #{function_name}(method, path, host, headers, query_params, body, scheme, request) do
      _ = ensure_request(request, method, path, host, headers, query_params, body, scheme)
      nil
    end
    """
  end

  defp generate_main_clause(function_name, entries) do
    # The normalized request URL is computed once per call — and only when
    # some head actually bakes a url pattern against it.
    any_url? = Enum.any?(entries, fn {entry, _} -> entry.head.url != nil end)

    any_nq? =
      Enum.any?(entries, fn {entry, _} -> match?({:nurl_nq_equals, _}, entry.head.url) end)

    {nurl_lines, nurl_arg, nurl_nq_arg} =
      cond do
        any_nq? ->
          {"""
             nurl = AlterneraProxy.Testing.ConditionEvaluator.normalized_request_url(request)
             nurl_nq = AlterneraProxy.Testing.ConditionEvaluator.strip_query_params(nurl)
           """, "nurl", "nurl_nq"}

        any_url? ->
          {"  nurl = AlterneraProxy.Testing.ConditionEvaluator.normalized_request_url(request)\n",
           "nurl", "nil"}

        true ->
          {"", "nil", "nil"}
      end

    # The heads compare the leading-slash-trimmed path and the normalised host
    # (`AlterneraProxy.Matching.Heads`).
    """
    def #{function_name}(method, path, host, headers, query_params, body, scheme, request) do
      request = ensure_request(request, method, path, host, headers, query_params, body, scheme)
    #{nurl_lines}
      do_match(method, head_path(path), head_host(host), headers, query_params, #{nurl_arg}, #{nurl_nq_arg}, request)
    end
    """
  end

  defp generate_dispatch([]), do: ""

  defp generate_dispatch(entries) do
    groups = build_clause_groups(entries)

    needs_resume? = Enum.any?(groups, &match?({:resume, _}, &1.fallthrough))

    clauses = Enum.map_join(groups, "\n", &generate_group_clause/1)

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

    "\n" <> clauses <> "\n" <> catch_all <> resume_code
  end

  # -- Clause planning --------------------------------------------------------
  #
  # Walk the tests in interpreted order. Each not-yet-consumed test starts a
  # clause; later tests with an IDENTICAL head join it (they can share the
  # clause because the head proves exactly as much for them). Scanning stops
  # at the first later test whose head might also match a request that
  # reached this clause — that test becomes the fallthrough target. Tests in
  # between with provably disjoint heads are skipped: a request that matched
  # this head cannot match theirs.

  defp build_clause_groups(entries) do
    {groups, _consumed} =
      Enum.reduce(entries, {[], MapSet.new()}, fn {entry, index}, {groups, consumed} ->
        if MapSet.member?(consumed, index) do
          {groups, consumed}
        else
          {members, fallthrough} = collect_group(entry, index, entries)

          group = %{
            members: members,
            fallthrough: fallthrough
          }

          consumed =
            Enum.reduce(members, consumed, fn {_e, i}, acc -> MapSet.put(acc, i) end)

          {groups ++ [group], consumed}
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
          # Cannot match a request that reached this clause — skip it.
          {:cont, {members, :none}}

        true ->
          {:halt, {members, {:resume, other_index}}}
      end
    end)
  end

  # -- Head disjointness ------------------------------------------------------
  #
  # True only when NO request can match both heads. A head is a necessary
  # condition for its test to match, so disjoint heads mean the second test
  # cannot match a request that matched the first — in compiled AND
  # interpreted matching alike. Anything undecidable returns false ("might
  # overlap"), which only costs a redundant fallthrough edge.

  defp heads_disjoint?(a, b) do
    literal_conflict?(a.method, b.method, &method_literal/1) or
      literal_conflict?(a.host, b.host, &host_literal/1) or
      path_shapes_disjoint?(path_shape(a.path), path_shape(b.path)) or
      map_conflict?(a.headers, b.headers) or
      map_conflict?(a.query, b.query) or
      url_disjoint?(a.url, b.url)
  end

  # Two pinned literals for the same slot that differ: one request has one
  # value, so it cannot satisfy both.
  defp literal_conflict?(a, b, extract) do
    case {extract.(a), extract.(b)} do
      {x, y} when is_binary(x) and is_binary(y) -> x != y
      _ -> false
    end
  end

  defp method_literal({:exact, method}), do: method
  defp method_literal(_), do: nil

  defp host_literal({:exact, host}), do: host
  defp host_literal({:prefilter, host}), do: host
  defp host_literal(_), do: nil

  # Both path head forms compare against the same request path, so prefilter
  # and proven variants are treated alike here.
  defp path_shape({:equals, path}), do: {:eq, path}
  defp path_shape({:prefilter_equals, path}), do: {:eq, path}
  defp path_shape({:starts_with, prefix}), do: {:prefix, prefix}
  defp path_shape({:prefilter_starts_with, prefix}), do: {:prefix, prefix}
  defp path_shape(_), do: nil

  defp path_shapes_disjoint?({:eq, a}, {:eq, b}), do: a != b
  defp path_shapes_disjoint?({:eq, a}, {:prefix, b}), do: not String.starts_with?(a, b)
  defp path_shapes_disjoint?({:prefix, a}, {:eq, b}), do: not String.starts_with?(b, a)

  # Two prefixes can both match only if one extends the other.
  defp path_shapes_disjoint?({:prefix, a}, {:prefix, b}),
    do: not (String.starts_with?(a, b) or String.starts_with?(b, a))

  defp path_shapes_disjoint?(_, _), do: false

  # The same key required to equal two different values.
  defp map_conflict?(a_pairs, b_pairs) do
    b_map = Map.new(b_pairs)

    Enum.any?(a_pairs, fn {key, value} ->
      case Map.fetch(b_map, key) do
        {:ok, other} -> other != value
        :error -> false
      end
    end)
  end

  # nurl and nurl_nq are different slots (the second is the first with its
  # query stripped), so only compare constraints on the SAME slot. A head
  # constraining nurl against one constraining nurl_nq is left as "might
  # overlap" — the two are correlated, not independent.
  defp url_disjoint?({:nurl_nq_equals, a}, {:nurl_nq_equals, b}), do: a != b

  defp url_disjoint?(a, b) do
    case {nurl_shape(a), nurl_shape(b)} do
      {nil, _} -> false
      {_, nil} -> false
      {shape_a, shape_b} -> path_shapes_disjoint?(shape_a, shape_b)
    end
  end

  defp nurl_shape({:nurl_equals, url}), do: {:eq, url}
  defp nurl_shape({:nurl_starts_with, prefix}), do: {:prefix, prefix}
  defp nurl_shape(_), do: nil

  defp unconstrained_head?(group) do
    {leader, _index} = hd(group.members)

    Enum.all?(slot_patterns(leader), fn {_var, pattern} -> pattern == nil end)
  end

  defp entry_comment(entry) do
    test = entry.test

    # Test info comment (sanitized to prevent code injection)
    test_name = get_in_map(test, ["name"]) || get_in_map(test, [:name]) || "Unnamed"
    test_id = get_in_map(test, ["id"]) || get_in_map(test, [:id]) || "?"
    priority = get_priority(test)
    enabled = if test_enabled?(test), do: "enabled", else: "disabled"

    """
    # Test: #{sanitize_for_comment(test_name)}
    # ID: #{sanitize_for_comment(to_string(test_id))} | Priority: #{sanitize_for_comment(priority)} | #{enabled}
    """
  end

  defp generate_group_clause(group) do
    # Branches stop at the first member with nothing left to check: it always
    # matches, so later members of the same head (and the fallthrough) are
    # unreachable.
    {before, rest} = Enum.split_while(group.members, fn {entry, _i} -> entry.has_body_checks? end)
    branches = before ++ Enum.take(rest, 1)
    unconditional? = rest != []

    comments = Enum.map_join(group.members, "", fn {entry, _i} -> entry_comment(entry) end)

    {leader, _leader_index} = hd(group.members)
    fallthrough = if unconditional?, do: :none, else: group.fallthrough

    comments <> generate_clause_body(leader, branches, fallthrough)
  end

  # Single member, nothing to check: the head IS the whole condition set.
  defp generate_clause_body(leader, [{%{has_body_checks?: false} = entry, _index}], :none) do
    """
    defp do_match(#{pure_args(leader, [])}) do
      {:match, #{code_literal(entry.data)}, %{match_type: :compiled}}
    end
    """
  end

  defp generate_clause_body(leader, branches, fallthrough) do
    used = if Enum.any?(branches, &body_uses_request?/1), do: ["request"], else: []

    {args, fallthrough_code} =
      case fallthrough do
        {:resume, index} ->
          # Bind every slot so the resume call can hand the untouched
          # arguments to the next test that could still match.
          args =
            Enum.map_join(slot_patterns(leader), ", ", fn
              {var, nil} -> var
              {var, pattern} -> "#{pattern} = #{var}"
            end)

          {args, "resume(#{index}, #{Enum.join(@slot_vars, ", ")})"}

        :none ->
          {pure_args(leader, used), "nil"}
      end

    "defp do_match(#{args}) do\n" <> branch_code(branches, fallthrough_code) <> "end\n"
  end

  # One branch: a plain if (nil when the check fails and there is no
  # fallthrough). Several: a cond over the shared head, in interpreted order.
  defp branch_code([{entry, _index}], "nil") do
    """
      if #{generate_body_checks(entry)} do
        {:match, #{code_literal(entry.data)}, %{match_type: :compiled}}
      end
    """
  end

  defp branch_code([{entry, _index}], fallthrough_code) do
    """
      if #{generate_body_checks(entry)} do
        {:match, #{code_literal(entry.data)}, %{match_type: :compiled}}
      else
        #{fallthrough_code}
      end
    """
  end

  defp branch_code(branches, fallthrough_code) do
    clauses =
      Enum.map_join(branches, "\n\n", fn {entry, _index} ->
        check = if entry.has_body_checks?, do: generate_body_checks(entry), else: "true"
        "    #{check} ->\n      {:match, #{code_literal(entry.data)}, %{match_type: :compiled}}"
      end)

    "  cond do\n" <> clauses <> "\n\n    true ->\n      #{fallthrough_code}\n  end\n"
  end

  defp body_uses_request?({entry, _index}),
    do: entry.body_conditions != [] or entry.host_check != nil

  # Cold-path fallthrough: resume(i) evaluates tests i..n in order, exactly
  # like the interpreted first-match scan. Entered only when a matched
  # clause's body checks failed (runtime-disabled test / residual condition).
  defp generate_resume(entries) do
    last_index = length(entries) - 1
    vars = Enum.join(@slot_vars, ", ")
    underscored = Enum.map_join(@slot_vars, ", ", &("_" <> &1))

    try_clauses =
      Enum.map_join(entries, "\n", fn {entry, index} ->
        entry_comment(entry) <> generate_try_clause(entry, index)
      end)

    """

    defp resume(index, #{underscored}) when index > #{last_index}, do: nil

    defp resume(index, #{vars}) do
      try_test(index, #{vars}) ||
        resume(index + 1, #{vars})
    end

    #{try_clauses}
    defp try_test(_index, #{underscored}), do: nil
    """
  end

  defp generate_try_clause(entry, index) do
    if entry.has_body_checks? do
      used = if body_uses_request?({entry, index}), do: ["request"], else: []

      """
      defp try_test(#{index}, #{pure_args(entry, used)}) do
        if #{generate_body_checks(entry)} do
          {:match, #{code_literal(entry.data)}, %{match_type: :compiled}}
        end
      end
      """
    else
      """
      defp try_test(#{index}, #{pure_args(entry, [])}) do
        {:match, #{code_literal(entry.data)}, %{match_type: :compiled}}
      end
      """
    end
  end

  # Argument list without bindings: patterns as-is, unconstrained slots
  # underscored unless the body uses them.
  defp pure_args(entry, used_vars) do
    Enum.map_join(slot_patterns(entry), ", ", fn
      {var, nil} -> if var in used_vars, do: var, else: "_" <> var
      {_var, pattern} -> pattern
    end)
  end

  # Per-slot head pattern source (nil = unconstrained), in @slot_vars order.
  defp slot_patterns(entry) do
    head = entry.head

    [
      {"method", method_pattern(head.method)},
      {"path", path_pattern(head.path)},
      {"host", host_pattern(head.host)},
      {"headers", map_pattern(head.headers)},
      {"query_params", map_pattern(head.query)},
      {"nurl", nurl_pattern(head.url)},
      {"nurl_nq", nurl_nq_pattern(head.url)},
      {"request", nil}
    ]
  end

  defp generate_body_checks(entry) do
    test = entry.test
    test_id = get_field(test, "id")

    enabled_check =
      if entry.runtime_toggling do
        "AlterneraProxy.Testing.TestsRuntime.test_enabled?(#{code_literal(entry.tenant)}, " <>
          "#{code_literal(test_id)}, #{test_enabled?(test)})"
      end

    condition_check =
      if entry.body_conditions == [] do
        nil
      else
        "AlterneraProxy.Testing.ConditionEvaluator.conditions_match?(" <>
          "#{code_literal(entry.body_conditions)}, request, #{code_literal(entry.var_scope)})"
      end

    host_check =
      if entry.host_check do
        "AlterneraProxy.Testing.TestMatcher.host_pattern_matches?(" <>
          "#{code_literal(entry.host_check)}, request)"
      end

    [enabled_check, host_check, condition_check]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" and\n           ")
  end

  defp method_pattern({:exact, method}), do: code_literal(method)
  defp method_pattern(:any), do: nil

  defp path_pattern({:equals, path}), do: code_literal(path)
  defp path_pattern({:prefilter_equals, path}), do: code_literal(path)

  defp path_pattern({:starts_with, prefix}),
    do: "<<#{code_literal(prefix)}::binary, _::binary>>"

  defp path_pattern({:prefilter_starts_with, prefix}),
    do: "<<#{code_literal(prefix)}::binary, _::binary>>"

  defp path_pattern(:any), do: nil

  defp host_pattern({:exact, host}), do: code_literal(host)
  defp host_pattern({:prefilter, host}), do: code_literal(host)
  defp host_pattern(:any), do: nil

  defp map_pattern([]), do: nil

  defp map_pattern(pairs) do
    matches =
      Enum.map_join(pairs, ", ", fn {field, value} ->
        "#{code_literal(field)} => #{code_literal(value)}"
      end)

    "%{#{matches}}"
  end

  defp nurl_pattern({:nurl_equals, url}), do: code_literal(url)

  defp nurl_pattern({:nurl_starts_with, prefix}),
    do: "<<#{code_literal(prefix)}::binary, _::binary>>"

  defp nurl_pattern(_), do: nil

  defp nurl_nq_pattern({:nurl_nq_equals, url}), do: code_literal(url)
  defp nurl_nq_pattern(_), do: nil

  # Generates has_tests_for_host?/1 — returns true if this host has any
  # compiled tests. Used to distinguish "host has no tests" from "request
  # didn't match" (a different request could still match). Each test is
  # filed by `host_scope/2`: an exact host becomes a function clause, a
  # `*.suffix` or pattern-tier host a pattern checked with
  # `HostPattern.match?/3`, and a test that could match any host makes every
  # host "true" — the shape of the interpreted matcher's
  # `HostPattern.Index.any_for?/2`.
  #
  # The scoped hosts are `HostPattern.normalize/1`d (host equals compares
  # normalised hosts), so the argument is normalised the same way before it
  # is looked up.
  defp generate_has_tests_for_host_function(entries) do
    scopes =
      entries
      |> Enum.map(fn {entry, _index} -> entry.host_scope end)
      |> Enum.reject(&(&1 == :none))

    cond do
      scopes == [] ->
        "def has_tests_for_host?(_host), do: false"

      Enum.any?(scopes, &(&1 == :any)) ->
        "def has_tests_for_host?(_host), do: true"

      true ->
        clauses =
          for({:exact, host} <- scopes, do: host)
          |> Enum.uniq()
          |> Enum.map_join("\n", fn host ->
            "  defp host_scoped?(#{code_literal(host)}), do: true"
          end)

        others = for({:other, pattern} <- scopes, do: pattern) |> Enum.uniq()

        other_check =
          if others == [] do
            ""
          else
            " or\n        Enum.any?(#{code_literal(others)}, " <>
              "&AlterneraProxy.HostPattern.match?(&1, host, nil))"
          end

        """
          def has_tests_for_host?(host) when is_binary(host) do
            host = AlterneraProxy.HostPattern.normalize(host) || ""
            host_scoped?(host)#{other_check}
          end
          def has_tests_for_host?(_host), do: false

        #{clauses}
          defp host_scoped?(_host), do: false
        """
    end
  end

  # Helper functions compiled into the generated module.
  defp generate_module_helpers do
    ~S'''
    # Callers using the positional-only interface (no request map) get a
    # synthesized request so ConditionEvaluator still sees a coherent shape.
    defp ensure_request(request, method, path, host, headers, query_params, body, scheme)
         when map_size(request) == 0 do
      %{
        method: method,
        path: path,
        host: host,
        headers: headers,
        query_params: query_params,
        query_string: AlterneraProxy.Proxy.HttpUtils.build_query_string(query_params),
        body: body,
        scheme: scheme
      }
    end

    defp ensure_request(request, _method, _path, _host, _headers, _query_params, _body, _scheme) do
      request
    end

    # The head slots: the path with its leading slashes trimmed (a missing
    # path is "/", as the interpreted matcher reads it) and the host
    # normalised (`HostPattern.normalize/1`: downcased, port, brackets and
    # trailing dot stripped), as host equals compares it.
    defp head_path(path) when is_binary(path), do: String.trim_leading(path, "/")
    defp head_path(nil), do: ""
    defp head_path(path), do: path

    defp head_host(host) when is_binary(host), do: AlterneraProxy.HostPattern.normalize(host) || ""
    defp head_host(host), do: host
    '''
  end

  # Sort tests exactly like the interpreted matcher's :list_enabled read:
  # priority ascending, inserted_at ascending.
  defp sort_tests_for_matching(tests) do
    Enum.sort_by(tests, &sort_key/1)
  end

  @doc false
  # A test's interpreted-order rank, `{priority, inserted_at in Unix µs}`: the
  # key baked into compiled modules as `:sort_key`, and the key
  # `TestsRuntime.execute_match/3` ranks an interpreted mock by against a
  # compiled spy. Takes a test map or a `Test` record.
  def sort_key(test), do: {get_priority(test), get_inserted_at_us(test)}

  # Both datetime branches must yield the same scale (Unix microseconds):
  # these values feed one sort (and the cross-module sort_key comparison), so
  # mixed-type inputs would otherwise order arbitrarily.
  defp get_inserted_at_us(test) do
    case get_in_map(test, ["inserted_at"]) || get_in_map(test, [:inserted_at]) ||
           get_in_map(test, ["created_at"]) || get_in_map(test, [:created_at]) do
      nil -> 0
      %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
      %NaiveDateTime{} = ndt -> naive_to_unix_us(ndt)
      ts when is_integer(ts) -> ts
      _ -> 0
    end
  end

  defp naive_to_unix_us(ndt) do
    ndt
    |> DateTime.from_naive!("Etc/UTC")
    |> DateTime.to_unix(:microsecond)
  end

  # Public for tests: the baked-data shape is a contract with
  # `TestMatcher.servable_from_compiled_data?/1` and `TestExecutor`, and a
  # missing field there means a mock serves the wrong body rather than
  # failing to compile.
  @doc false
  def build_inline_test_data(test, test_type, global_ignore_paths \\ []) do
    base_data = %{
      id: get_field(test, "id"),
      name: get_field(test, "name"),
      type: test_type,
      enabled: test_enabled?(test),
      priority: get_priority(test),
      # Interpreted-order rank, comparable across the mock and spy modules of
      # the same compile generation — used to pick the globally best match.
      sort_key: sort_key(test)
    }

    type_specific_data = build_type_specific_data(test, test_type, global_ignore_paths)
    Map.merge(base_data, type_specific_data)
  end

  # The tenant's global ignore paths are folded into the baked assertions
  # rather than baked as a separate list: the evaluators only know about an
  # assertion's own `ignore_fields`, and folding keeps the compiled module a
  # complete description of what it compares.
  #
  # Returns `:too_large` for an assertion set that would bloat the generated
  # source — see `put_baked_assertions/3` for what the caller does with it.
  defp baked_assertions(test, global_ignore_paths) do
    assertions =
      IgnoreFields.apply_global(get_field(test, "assertions") || %{}, global_ignore_paths)

    if assertions_too_large?(assertions) do
      :too_large
    else
      assertions
    end
  end

  # An auto-created mock's `request_body` `equals` assertion carries the ENTIRE
  # recorded request body as its value, and the whole map is emitted into the
  # generated module source as a literal. A tenant with a few hundred mocks
  # recorded from large JSON payloads would otherwise generate megabytes of
  # source per compile — the same buildup that compiled pipeline versions were bitten
  # by. Response bodies already spill to disk above this size
  # (`Test.@inline_threshold`); this is the request-side equivalent.
  @max_baked_assertions_bytes 64 * 1024

  defp assertions_too_large?(assertions) do
    :erlang.external_size(assertions) > @max_baked_assertions_bytes
  end

  # The compile-time snapshot of the tenant's global assertion ignore paths.
  #
  # Read from the DB rather than `SettingsCache`, whose miss is an empty map:
  # a cold cache would silently bake NO ignore paths into a module that then
  # keeps that omission until the next recompile. The cache is the fallback,
  # not the source.
  defp compile_time_global_ignore_paths(tenant_id) do
    case Ash.get(AlterneraProxy.Accounts.Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} ->
        IgnoreFields.paths(tenant.assertion_ignored_field_patterns || [])

      {:error, reason} ->
        # A sandbox ownership failure means the compile is running in a test
        # process that holds no connection — not a database the operator needs
        # to hear about. Everything else is reported.
        if AlterneraProxy.SandboxError.ownership?(reason) do
          Logger.debug(
            "[TestsCompiler] no sandbox connection for tenant #{tenant_id}'s global " <>
              "assertion ignore paths (test artifact); falling back to the settings cache"
          )
        else
          Logger.warning(
            "[TestsCompiler] could not read tenant #{tenant_id} for global assertion ignore " <>
              "paths (#{inspect(reason)}); falling back to the settings cache"
          )
        end

        tenant_id
        |> SettingsCache.get_settings()
        |> Map.get(:assertion_ignored_field_patterns, [])
        |> IgnoreFields.paths()
    end
  end

  defp build_type_specific_data(test, :mock, global_ignore_paths) do
    %{
      status_code: get_field(test, "status_code") || 200,
      response_headers: get_field(test, "response_headers") || %{},
      response_text_body: get_field(test, "response_text_body"),
      response_binary_body: get_field(test, "response_binary_body"),
      response_delay_ms: get_field(test, "response_delay_ms") || 0,
      # Read on each serve (`MockConcurrency`). The KEY must always be
      # present: a module compiled before it was baked would serve past the
      # limit, so `servable_from_compiled_data?/1` reads its presence.
      concurrency_limit: get_field(test, "concurrency_limit"),
      queue_size: get_field(test, "queue_size"),
      queue_timeout_ms: get_field(test, "queue_timeout_ms"),
      over_limit_status: get_field(test, "over_limit_status"),
      response_content_type: get_field(test, "response_content_type"),
      # Serve-time re-compression (see TestExecutor.maybe_recompress/3); a
      # compiled mock is served from this map, so it must be baked in too.
      # `updated_at` is the version `MockCompressionCache` keys the compressed
      # body on — without it a compiled mock would be re-compressed per serve.
      response_content_encoding: get_field(test, "response_content_encoding"),
      # Run on each serve (`MockScript`). The KEY must always be present: a
      # module compiled before it was baked would serve the stored body of a
      # scripted mock, so `servable_from_compiled_data?/1` reads its presence.
      response_script: get_field(test, "response_script"),
      # Whether the script reads `req.body`, so a codec reads the request
      # body before serving (`MockScript.reads_request_body?/1`): analysed
      # once here rather than on every serve.
      response_script_reads_body:
        MockScript.script_reads_request_body?(get_field(test, "response_script")),
      # The template path condition's pattern, for the script's
      # `req.path_params`: the baked map carries no conditions.
      path_template: PathParams.template(get_field(test, "conditions")),
      updated_at: get_field(test, "updated_at"),
      # File-backed bodies (`Test.maybe_store_large_response_body_to_file/1`
      # spills anything over the inline threshold) live ONLY on disk —
      # `response_text_body` is nil for them. Baking just the inline fields
      # made `TestExecutor.retrieve_response_body/1` fall through to
      # `inline_body_fallback/1` and serve an EMPTY 200, because
      # `TestMatcher.servable_from_compiled_data?/1` short-circuits before the
      # Ash record is ever loaded. Bake the storage triple so the compiled
      # path can stream the file exactly like the interpreted one.
      #
      # The KEY must always be present, even when nil — same contract as the
      # spy branch's `environment_id`: its presence is how
      # `servable_from_compiled_data?/1` tells modules compiled after this fix
      # from ones compiled before, which must fall back rather than serve air.
      response_storage_type: get_field(test, "response_storage_type"),
      response_body_file_path: get_field(test, "response_body_file_path"),
      response_body_size: get_field(test, "response_body_size")
    }
    |> put_baked_assertions(test, global_ignore_paths)
  end

  defp build_type_specific_data(test, :spy, global_ignore_paths) do
    %{
      # The spy path needs exactly id/name/assertions/environment_id (see
      # Streaming.SpyInjection, which rebuilds that map from spy_info). Baking
      # environment_id — the only one that was missing — lets a compiled spy
      # match skip the per-request Ash.read! in TestMatcher.fetch_test_by_id/3.
      # The KEY must always be present, even when nil: TestMatcher uses its
      # presence to tell new modules from ones compiled before this existed.
      environment_id: get_field(test, "environment_id")
    }
    |> put_baked_assertions(test, global_ignore_paths)
  end

  # A mock's REQUEST assertions were not baked at all, so a compiled mock served
  # inline evaluated none of them: no failure recorded, no badge, and the
  # tenant's global ignore paths had nothing to apply to.
  #
  # The KEY is the version marker `servable_from_compiled_data?/1` reads, and
  # OMITTING it is a real signal, not a failure: an assertion set too big to
  # bake sends the match down the Ash-record path, where the full assertions
  # live, rather than serving inline with none.
  defp put_baked_assertions(data, test, global_ignore_paths) do
    case baked_assertions(test, global_ignore_paths) do
      :too_large ->
        Logger.info(
          "[TestsCompiler] assertions for test #{get_field(test, "id")} exceed " <>
            "#{@max_baked_assertions_bytes} bytes — not baked; matches will load the record"
        )

        data

      assertions ->
        Map.put(data, :assertions, assertions)
    end
  end

  # Get field value checking both string and atom keys
  defp get_field(test, key) when is_binary(key) do
    get_in_map(test, [key]) || get_in_map(test, [String.to_atom(key)])
  end

  # Helper functions

  # Render a value as an Elixir literal for inclusion in generated source.
  # printable_limit must be :infinity: the default (4096) truncates long strings
  # to `"..." <> ...`, which is not valid code and fails the whole compile.
  defp code_literal(value) do
    inspect(value, limit: :infinity, printable_limit: :infinity)
  end

  # Sanitize user input for safe inclusion in generated code comments.
  # Removes newlines and other characters that could break out of comments
  # or inject code into the compiled module.
  defp sanitize_for_comment(value) when is_binary(value) do
    value
    # Replace newlines with spaces
    |> String.replace(~r/[\r\n]/, " ")
    # Keep letters, numbers, punctuation, symbols, spaces
    |> String.replace(~r/[^\p{L}\p{N}\p{P}\p{S}\s]/u, "")
    # Limit length to prevent comment bloat
    |> String.slice(0, 100)
  end

  defp sanitize_for_comment(value), do: inspect(value)

  defp mock_test?(test) do
    type = get_in_map(test, ["type"]) || get_in_map(test, [:type])
    type == "mock" || type == :mock
  end

  defp spy_test?(test) do
    type = get_in_map(test, ["type"]) || get_in_map(test, [:type])
    type == "spy" || type == :spy
  end

  defp test_enabled?(test) do
    get_in_map(test, ["enabled"]) != false && get_in_map(test, [:enabled]) != false
  end

  defp get_priority(test) do
    get_in_map(test, ["priority"]) || get_in_map(test, [:priority]) || 100
  end

  defp get_in_map(map, key) when is_list(key) do
    Enum.reduce_while(key, nil, fn k, _acc ->
      case Map.get(map, k) do
        nil -> {:cont, nil}
        val -> {:halt, val}
      end
    end)
  end

  defp extract_tests_metadata(tests) do
    Enum.map(tests, fn test ->
      %{
        "id" => get_in_map(test, ["id"]) || get_in_map(test, [:id]),
        "name" => get_in_map(test, ["name"]) || get_in_map(test, [:name]),
        "type" => get_in_map(test, ["type"]) || get_in_map(test, [:type]),
        "priority" => get_priority(test),
        "enabled" => test_enabled?(test)
      }
    end)
  end
end
