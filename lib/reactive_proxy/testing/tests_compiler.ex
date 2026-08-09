defmodule ReactiveProxy.Testing.TestsCompiler do
  @moduledoc """
  Compiler that generates optimized pattern-matching based tests for mocks and spies.

  ## Matching strategy (semantic parity with interpreted matching)

  The generated module evaluates tests strictly in the interpreted matcher's
  order (priority ascending, then inserted_at ascending) via a chain of
  per-test functions. Each per-test function has a pattern-matched head that
  acts as a *sound prefilter* — it only encodes facts that are provably
  necessary for the test to match (exact method, exact host, path
  equals/starts_with, header/query equals). Every condition the head cannot
  fully prove is re-evaluated in the body through
  `ReactiveProxy.Testing.ConditionEvaluator` — the same implementation the
  interpreted matcher uses — so compiled and interpreted matching agree by
  construction, including client_ip, url, protocol, port, boolean, regex
  operators, body conditions and `{{VARIABLE}}` substitution.

  A test whose head rejects a request is skipped in nanoseconds; the chain
  then continues with the next test, exactly like the interpreted first-match
  scan (including runtime enabled-state checks per test).
  """

  require Logger

  alias ReactiveProxy.Settings.TenantFlags
  alias ReactiveProxy.Testing.ConditionEvaluator
  alias ReactiveProxy.Testing.TestsStorage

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
    include_disabled = Keyword.get(opts, :include_disabled, true)
    test_ids = Keyword.get(opts, :test_ids)

    start_time = System.monotonic_time(:microsecond)

    with {:ok, selected_tests} <- select_tests(tests, test_type, include_disabled, test_ids) do
      do_compile_tests(
        tenant_id,
        selected_tests,
        version,
        test_type,
        include_source,
        %{name: name, include_disabled: include_disabled, test_ids: test_ids},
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
    source_code = generate_optimized_module(module_name, tenant_id, tests, test_type)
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
          test_ids: options.test_ids,
          duplicate_warnings: duplicate_warnings,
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
          "Compiled optimized tests for tenant #{tenant_id} v#{version} in #{compilation_time}ms"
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
  - `:name`, `:include_disabled`, `:test_ids` - See `compile_tests/3`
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
      # Refresh derived streaming flags from the new test set (FR-029c).
      # Failure is logged but not fatal: compilation already succeeded.
      case TenantFlags.refresh_for_tenant(tenant_id) do
        {:ok, _flags} ->
          :ok

        {:error, reason} ->
          require Logger

          Logger.warning(
            "[TenantFlags] refresh failed after test compile for #{tenant_id}: #{inspect(reason)}"
          )
      end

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
        :mock -> ReactiveProxy.CompiledMocks
        :spy -> ReactiveProxy.CompiledSpies
        _ -> ReactiveProxy.CompiledTests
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

  defp conditions_fingerprint(test) do
    raw = get_in_map(test, ["conditions"]) || get_in_map(test, [:conditions]) || %{}

    raw
    |> ConditionEvaluator.enabled_conditions()
    |> MapSet.new(&condition_fingerprint/1)
  end

  # Canonical, semantics-preserving form of a single condition, mirroring the
  # defaults and key aliases ConditionEvaluator applies at evaluation time.
  defp condition_fingerprint(%{"type" => "url"} = c) do
    {:url, operator(c, "equals"), String.trim(to_string(Map.get(c, "pattern") || ""))}
  end

  defp condition_fingerprint(%{"type" => "host"} = c) do
    {:host, operator(c, "equals"), Map.get(c, "value", "")}
  end

  defp condition_fingerprint(%{"type" => "path"} = c) do
    {:path, operator(c, "equals"), Map.get(c, "pattern") || Map.get(c, "value", "")}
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

  defp generate_optimized_module(module_name, tenant_id, tests, test_type) do
    # Filter to tests of the specified type, sorted exactly like the
    # interpreted matcher's :list_enabled read (priority asc, inserted_at asc).
    # Note: We compile ALL tests (enabled and disabled) - enabled state is
    # checked at runtime.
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

    entries =
      filtered_tests
      |> Enum.map(&build_entry(&1, tenant, test_type))
      |> Enum.reject(&(&1 == :never_matches))
      |> Enum.with_index()

    # Count enabled for display
    enabled_count = Enum.count(filtered_tests, &test_enabled?/1)
    type_label = if test_type == :mock, do: "Mocks", else: "Spies"

    """
    defmodule #{module_name} do
      @moduledoc \"\"\"
      Optimized compiled #{type_label} using pattern matching.
      Generated at: #{DateTime.utc_now() |> DateTime.to_iso8601()}
      #{type_label}: #{length(filtered_tests)} (#{enabled_count} enabled)

      Tests are evaluated in interpreted-matcher order (priority asc,
      inserted_at asc); conditions not proven by the function heads are
      delegated to ReactiveProxy.Testing.ConditionEvaluator for exact
      semantic parity with interpreted matching.
      \"\"\"

      @tests_metadata #{code_literal(extract_tests_metadata(filtered_tests))}

      def tests_metadata, do: @tests_metadata
      def test_type, do: #{inspect(test_type)}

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
  defp build_entry(test, tenant, test_type) do
    raw_conditions = get_in_map(test, ["conditions"]) || get_in_map(test, [:conditions]) || %{}

    if raw_conditions == %{} or raw_conditions == [] do
      # Interpreted semantics: a test without conditions never matches by
      # conditions (only via explicit test-id headers) — skip it entirely.
      :never_matches
    else
      enabled_conditions = ConditionEvaluator.enabled_conditions(raw_conditions)
      indexed = Enum.with_index(enabled_conditions)

      {head, covered_indexes} = build_head(indexed)

      body_conditions =
        indexed
        |> Enum.reject(fn {_condition, index} -> index in covered_indexes end)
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
        var_scope: var_scope,
        host_scope: host_scope(head),
        data: build_inline_test_data(test, test_type)
      }
    end
  end

  # -- Head extraction --------------------------------------------------------
  #
  # A condition may be baked into the function head only when the head check
  # is NECESSARY for the condition to match (a head reject implies the
  # interpreted matcher would reject). Conditions whose head check is also
  # SUFFICIENT are removed from the body; prefilter-only conditions (url) stay
  # in the body for full evaluation.

  defp build_head(indexed_conditions) do
    url_info = url_head_info(indexed_conditions)

    {method_pattern, method_covered} = method_head(indexed_conditions)
    {host_pattern, host_covered} = host_head(indexed_conditions, url_info)
    {path_pattern, path_covered} = path_head(indexed_conditions, url_info)
    {headers_pattern, headers_covered} = map_equals_head(indexed_conditions, :header)
    {query_pattern, query_covered} = map_equals_head(indexed_conditions, :query)

    head = %{
      method: method_pattern,
      host: host_pattern,
      path: path_pattern,
      headers: headers_pattern,
      query: query_pattern
    }

    covered =
      method_covered ++ host_covered ++ path_covered ++ headers_covered ++ query_covered

    {head, MapSet.new(covered)}
  end

  # Head-bakeable condition: enabled map condition without {{VARIABLE}}
  # references in the fields the head would rely on.
  defp bakeable?(condition, fields) do
    not Enum.any?(fields, fn field ->
      case Map.get(condition, field) do
        value when is_binary(value) -> String.contains?(value, "{{")
        _ -> false
      end
    end)
  end

  defp find_bakeable(indexed_conditions, type, fields, fun) do
    Enum.find_value(indexed_conditions, fn {condition, index} ->
      if Map.get(condition, "type") == type and bakeable?(condition, fields) do
        fun.(condition, index)
      end
    end)
  end

  # Exact single-method conditions are fully proven by the head (the runtime
  # passes the upcased method). Method lists stay in the body.
  defp method_head(indexed_conditions) do
    result =
      find_bakeable(indexed_conditions, "method", ["value"], fn condition, index ->
        case Map.get(condition, "value") do
          method when is_binary(method) -> {String.upcase(method), index}
          _ -> nil
        end
      end)

    case result do
      {method, index} -> {{:exact, method}, [index]}
      nil -> {:any, []}
    end
  end

  # host equals is fully proven by the head (runtime passes the same
  # HttpUtils.get_host_from_request value the evaluator compares against).
  # For url conditions the pattern's host is a necessary-only prefilter.
  defp host_head(indexed_conditions, url_info) do
    result =
      find_bakeable(indexed_conditions, "host", ["value"], fn condition, index ->
        operator = Map.get(condition, "operator", "equals")
        value = Map.get(condition, "value")

        if operator == "equals" and is_binary(value) do
          {value, index}
        end
      end)

    case {result, url_info} do
      {{value, index}, _} -> {{:exact, value}, [index]}
      {nil, %{host: host}} when is_binary(host) -> {{:prefilter, host}, []}
      _ -> {:any, []}
    end
  end

  # path equals / starts_with conditions are fully proven by the head (the
  # evaluator uses plain ==/String.starts_with? on the same extracted path).
  # A path derived from a url condition is a necessary-only prefilter.
  defp path_head(indexed_conditions, url_info) do
    result =
      find_bakeable(indexed_conditions, "path", ["pattern", "value"], fn condition, index ->
        pattern = Map.get(condition, "pattern") || Map.get(condition, "value")
        operator = Map.get(condition, "operator", "equals")

        if is_binary(pattern) and operator in ["equals", "starts_with"] do
          {String.to_atom(operator), pattern, index}
        end
      end)

    case {result, url_info} do
      {{op, pattern, index}, _} -> {{op, pattern}, [index]}
      {nil, %{path: {op, path}}} -> {{:"prefilter_#{op}", path}, []}
      _ -> {:any, []}
    end
  end

  # Derive necessary host/path facts from the first url condition with a
  # prefix-establishing operator. Sound derivations only:
  #   equals / equals_without_query — URL equality pins host and path exactly
  #   starts_with — pins the path prefix; pins the host only when the pattern
  #     continues past the host (a path is present), otherwise a longer
  #     hostname could still prefix-match.
  defp url_head_info(indexed_conditions) do
    find_bakeable(indexed_conditions, "url", ["pattern"], fn condition, _index ->
      pattern = Map.get(condition, "pattern")
      operator = Map.get(condition, "operator", "equals")

      with true <- is_binary(pattern),
           true <- operator in ["equals", "equals_without_query", "starts_with"],
           %URI{host: host, path: path} when is_binary(host) and host != "" <-
             URI.parse(String.trim(pattern)) do
        has_path? = is_binary(path) and path != ""

        %{
          host: if(operator != "starts_with" or has_path?, do: host),
          path: url_path_info(operator, path, has_path?)
        }
      else
        _ -> nil
      end
    end) || %{}
  end

  defp url_path_info(_operator, _path, false), do: nil

  # An empty-string request path normalizes to "/" during url evaluation but
  # would fail a literal "/" head match — don't bake the root path.
  defp url_path_info(_operator, "/", _has_path), do: nil

  defp url_path_info(operator, path, _has_path) do
    case operator do
      "equals" -> {:equals, path}
      "equals_without_query" -> {:equals, path}
      "starts_with" -> {:starts_with, path}
    end
  end

  # header/query equals conditions with a concrete non-empty value are fully
  # proven by a map pattern on the (normalized) headers / parsed query params.
  # An empty-string expected value also matches an ABSENT field in the
  # evaluator (actual || "" == "") so it cannot be baked.
  defp map_equals_head(indexed_conditions, kind) do
    type = if kind == :header, do: "header", else: "query"

    {pairs, covered} =
      indexed_conditions
      |> Enum.filter(fn {condition, _index} ->
        Map.get(condition, "type") == type and
          Map.get(condition, "operator", "equals") == "equals" and
          is_binary(field_name(condition)) and
          is_binary(Map.get(condition, "value")) and
          Map.get(condition, "value") != "" and
          bakeable?(condition, ["value"])
      end)
      |> Enum.map(fn {condition, index} ->
        field =
          case kind do
            :header -> String.downcase(field_name(condition))
            :query -> field_name(condition)
          end

        {{field, Map.get(condition, "value")}, index}
      end)
      # A duplicated field can't be expressed twice in one map pattern; bake
      # the first occurrence and leave the rest to the body evaluator.
      |> Enum.uniq_by(fn {{field, _value}, _index} -> field end)
      |> Enum.unzip()

    {Enum.sort(pairs), covered}
  end

  defp field_name(condition) do
    Map.get(condition, "field") || Map.get(condition, "name")
  end

  defp host_scope(%{host: {:exact, host}}), do: {:exact, host}
  defp host_scope(%{host: {:prefilter, host}}), do: {:exact, host}
  defp host_scope(_), do: :any

  # -- Match function generation ----------------------------------------------

  defp generate_match_function(test_type, entries) do
    function_name = if test_type == :mock, do: "match_mock", else: "match_spy"

    main_function = """
    @doc \"\"\"
    Matches incoming requests against compiled #{test_type} tests.
    Returns {:match, data, match_info} or nil if no match.

    The optional `request` argument is the raw request map; it is consulted
    for conditions that need more context than the positional arguments
    (client_ip, port, query_string, url building, bodies, ...).
    \"\"\"
    def #{function_name}(method, path, host, headers \\\\ %{}, query_params \\\\ %{}, body \\\\ nil, scheme \\\\ "https", request \\\\ %{})

    def #{function_name}(method, path, host, headers, query_params, body, scheme, request) do
      request = ensure_request(request, method, path, host, headers, query_params, body, scheme)

      #{generate_dispatch_body(entries)}
    end
    """

    try_functions =
      Enum.map_join(entries, "\n", fn {entry, index} ->
        generate_try_function(entry, index)
      end)

    main_function <> "\n" <> try_functions
  end

  defp generate_dispatch_body([]), do: "nil"

  defp generate_dispatch_body(entries) do
    calls =
      Enum.map(entries, fn {_entry, index} ->
        "try_test_#{index}(method, path, host, headers, query_params, request)"
      end)

    Enum.join(calls ++ ["nil"], " ||\n        ")
  end

  defp generate_try_function(entry, index) do
    test = entry.test

    # Build comment with test info (sanitized to prevent code injection)
    test_name = get_in_map(test, ["name"]) || get_in_map(test, [:name]) || "Unnamed"
    test_id = get_in_map(test, ["id"]) || get_in_map(test, [:id]) || "?"
    priority = get_priority(test)
    enabled = if test_enabled?(test), do: "enabled", else: "disabled"
    safe_name = sanitize_for_comment(test_name)
    safe_id = sanitize_for_comment(to_string(test_id))

    method_pat = head_method_pattern(entry.head.method)
    path_pat = head_path_pattern(entry.head.path)
    host_pat = head_host_pattern(entry.head.host)
    headers_pat = head_map_pattern(entry.head.headers, "_headers")
    query_pat = head_map_pattern(entry.head.query, "_query_params")

    check_code = generate_body_checks(entry)

    """
    # Test: #{safe_name}
    # ID: #{safe_id} | Priority: #{priority} | #{enabled}
    defp try_test_#{index}(#{method_pat}, #{path_pat}, #{host_pat}, #{headers_pat}, #{query_pat}, request) do
      _ = request

      if #{check_code} do
        {:match, #{code_literal(entry.data)}, %{match_type: :compiled}}
      end
    end

    defp try_test_#{index}(_, _, _, _, _, _), do: nil
    """
  end

  defp generate_body_checks(entry) do
    test = entry.test
    test_id = get_field(test, "id")

    enabled_check =
      "ReactiveProxy.Testing.TestsRuntime.test_enabled?(#{code_literal(entry.tenant)}, " <>
        "#{code_literal(test_id)}, #{test_enabled?(test)})"

    condition_check =
      if entry.body_conditions == [] do
        nil
      else
        "ReactiveProxy.Testing.ConditionEvaluator.conditions_match?(" <>
          "#{code_literal(entry.body_conditions)}, request, #{code_literal(entry.var_scope)})"
      end

    [enabled_check, condition_check]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" and\n           ")
  end

  defp head_method_pattern({:exact, method}), do: code_literal(method)
  defp head_method_pattern(:any), do: "_method"

  defp head_path_pattern({:equals, path}), do: code_literal(path)
  defp head_path_pattern({:prefilter_equals, path}), do: code_literal(path)

  defp head_path_pattern({:starts_with, prefix}),
    do: "<<#{code_literal(prefix)}::binary, _::binary>>"

  defp head_path_pattern({:prefilter_starts_with, prefix}),
    do: "<<#{code_literal(prefix)}::binary, _::binary>>"

  defp head_path_pattern(:any), do: "_path"

  defp head_host_pattern({:exact, host}), do: code_literal(host)
  defp head_host_pattern({:prefilter, host}), do: code_literal(host)
  defp head_host_pattern(:any), do: "_host"

  defp head_map_pattern([], var_name), do: var_name

  defp head_map_pattern(pairs, _var_name) do
    matches =
      Enum.map_join(pairs, ", ", fn {field, value} ->
        "#{code_literal(field)} => #{code_literal(value)}"
      end)

    "%{#{matches}}"
  end

  # Generates has_tests_for_host?/1 — returns true if this host has any
  # compiled tests. Used to distinguish "host has no tests" (safe to cache)
  # from "request didn't match" (unsafe to cache, since a different request
  # could still match). Only tests whose host is pinned to an exact value
  # contribute a specific clause; any test that could match multiple hosts
  # (no host/url condition, or a non-equals operator) makes every host "true".
  defp generate_has_tests_for_host_function(entries) do
    scopes = Enum.map(entries, fn {entry, _index} -> entry.host_scope end)

    cond do
      scopes == [] ->
        "def has_tests_for_host?(_host), do: false"

      Enum.any?(scopes, &(&1 == :any)) ->
        "def has_tests_for_host?(_host), do: true"

      true ->
        clauses =
          scopes
          |> Enum.map(fn {:exact, host} -> host end)
          |> Enum.uniq()
          |> Enum.map_join("\n", fn host ->
            "  def has_tests_for_host?(#{code_literal(host)}), do: true"
          end)

        clauses <> "\n  def has_tests_for_host?(_host), do: false"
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
        query_string: ReactiveProxy.Proxy.HttpUtils.build_query_string(query_params),
        body: body,
        scheme: scheme
      }
    end

    defp ensure_request(request, _method, _path, _host, _headers, _query_params, _body, _scheme) do
      request
    end
    '''
  end

  # Sort tests exactly like the interpreted matcher's :list_enabled read:
  # priority ascending, inserted_at ascending.
  defp sort_tests_for_matching(tests) do
    Enum.sort_by(tests, fn test ->
      {get_priority(test), get_inserted_at_us(test)}
    end)
  end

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

  defp build_inline_test_data(test, test_type) do
    base_data = %{
      id: get_field(test, "id"),
      name: get_field(test, "name"),
      type: test_type,
      enabled: test_enabled?(test),
      priority: get_priority(test),
      # Interpreted-order rank, comparable across the mock and spy modules of
      # the same compile generation — used to pick the globally best match.
      sort_key: {get_priority(test), get_inserted_at_us(test)}
    }

    type_specific_data = build_type_specific_data(test, test_type)
    Map.merge(base_data, type_specific_data)
  end

  defp build_type_specific_data(test, :mock) do
    %{
      status_code: get_field(test, "status_code") || 200,
      response_headers: get_field(test, "response_headers") || %{},
      response_text_body: get_field(test, "response_text_body"),
      response_binary_body: get_field(test, "response_binary_body"),
      response_delay_ms: get_field(test, "response_delay_ms") || 0,
      response_content_type: get_field(test, "response_content_type")
    }
  end

  defp build_type_specific_data(test, :spy) do
    %{
      assertions: get_field(test, "assertions") || %{}
    }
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
