defmodule ReactiveProxy.Testing.TestsCompiler do
  @moduledoc """
  Compiler that generates optimized pattern-matching based tests for mocks and spies.

  This compiler generates multiple function clauses with pattern matching
  and guards instead of evaluating conditions at runtime, resulting in much faster
  test matching due to BEAM's optimized pattern matching.

  ## Pattern Matching Strategy

  Tests are grouped by:
  1. Method (GET, POST, etc.) - exact pattern match in function head
  2. Host pattern - exact pattern match or wildcard
  3. Path pattern - binary prefix match for starts_with, exact for equals

  This mirrors the approach used by the RulesCompiler for maximum performance.
  """

  require Logger

  alias ReactiveProxy.Settings.TenantFlags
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
    source_code = generate_optimized_module(module_name, tests, test_type)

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
    tenant_id_string =
      case tenant_id do
        <<_::binary-16>> -> Ecto.UUID.load!(tenant_id)
        str when is_binary(str) -> str
      end

    clean_tenant_id = String.replace(tenant_id_string, "-", "")

    # Separate namespaces for mocks and spies
    namespace =
      case test_type do
        :mock -> ReactiveProxy.CompiledMocks
        :spy -> ReactiveProxy.CompiledSpies
        _ -> ReactiveProxy.CompiledTests
      end

    Module.concat([namespace, :"Tenant#{clean_tenant_id}_v#{version}"])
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

  defp generate_optimized_module(module_name, tests, test_type) do
    # Filter to tests of the specified type, sorted by priority
    # Note: We compile ALL tests (enabled and disabled) - enabled state is checked at runtime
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

    # Group by host pattern for optimization (like RulesCompiler)
    tests_by_host = group_tests_by_host(filtered_tests)

    # Count enabled for display
    enabled_count = Enum.count(filtered_tests, &test_enabled?/1)
    type_label = if test_type == :mock, do: "Mocks", else: "Spies"

    """
    defmodule #{module_name} do
      @moduledoc \"\"\"
      Optimized compiled #{type_label} using pattern matching.
      Generated at: #{DateTime.utc_now() |> DateTime.to_iso8601()}
      #{type_label}: #{length(filtered_tests)} (#{enabled_count} enabled)
      \"\"\"

      require Logger

      @tests_metadata #{code_literal(extract_tests_metadata(filtered_tests))}

      def tests_metadata, do: @tests_metadata
      def test_type, do: #{inspect(test_type)}

      #{generate_match_function(test_type, tests_by_host)}

      #{generate_has_tests_for_host_function(tests_by_host)}

      #{generate_helper_functions()}
    end
    """
  end

  # Group tests by host pattern extracted from URL or host condition
  defp group_tests_by_host(tests) do
    tests
    |> Enum.group_by(&extract_host_from_test/1)
    |> Enum.sort_by(fn {pattern, _} ->
      # Sort specific hosts first, wildcards last
      case pattern do
        :any -> 2
        _ -> 1
      end
    end)
  end

  defp extract_host_from_test(test) do
    conditions =
      test
      |> get_conditions()
      |> Enum.filter(fn c -> is_map(c) and Map.get(c, "enabled", true) end)

    # Try to get host from URL condition first
    url_condition = find_condition_by_type(conditions, "url")
    host_condition = find_condition_by_type(conditions, "host")

    cond do
      url_condition && url_condition["pattern"] ->
        extract_host_from_url(url_condition["pattern"])

      host_condition && host_condition["value"] ->
        host_condition["value"]

      true ->
        :any
    end
  end

  defp extract_host_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _ -> :any
    end
  end

  defp extract_host_from_url(_), do: :any

  # Generates has_tests_for_host?/1 — returns true if this host has any compiled tests.
  # Used to distinguish "host has no tests" (safe to cache) from "request didn't match"
  # (unsafe to cache, since a different request could still match).
  defp generate_has_tests_for_host_function(tests_by_host) do
    has_any = Enum.any?(tests_by_host, fn {pattern, _} -> pattern == :any end)

    if has_any do
      # A test with :any host matches all hosts — always return true
      """
      def has_tests_for_host?(_host), do: true
      """
    else
      specific_hosts =
        tests_by_host
        |> Enum.reject(fn {pattern, _} -> pattern == :any end)
        |> Enum.map_join("\n", fn {host, _} ->
          "  def has_tests_for_host?(#{code_literal(host)}), do: true"
        end)

      if specific_hosts == "" do
        "def has_tests_for_host?(_host), do: false"
      else
        specific_hosts <> "\n  def has_tests_for_host?(_host), do: false"
      end
    end
  end

  # credo:disable-for-this-file Credo.Check.Readability.TrailingWhiteSpace
  defp generate_match_function(test_type, tests_by_host) do
    function_name = if test_type == :mock, do: "match_mock", else: "match_spy"

    main_function = """
    @doc \"\"\"
    Matches incoming requests against compiled #{test_type} tests.
    Returns {:match, data, match_info} or nil if no match.
    \"\"\"
    def #{function_name}(method, path, host, headers \\\\ %{}, query_params \\\\ %{}, body \\\\ nil, scheme \\\\ "https")
    """

    # Generate function clauses for each host group
    clauses =
      Enum.flat_map(tests_by_host, fn {host_pattern, tests} ->
        generate_host_group_clauses(host_pattern, tests, test_type)
      end)

    # Add the catch-all clause
    catch_all = """
    def #{function_name}(_method, _path, _host, _headers, _query_params, _body, _scheme), do: nil
    """

    main_function <> "\n" <> Enum.join(clauses, "\n") <> "\n" <> catch_all
  end

  defp generate_host_group_clauses(host_pattern, tests, test_type) do
    # Group tests by path pattern for even better optimization
    tests_by_path = group_tests_by_path(tests)

    Enum.flat_map(tests_by_path, fn {path_info, path_tests} ->
      generate_path_group_clauses(host_pattern, path_info, path_tests, test_type)
    end)
  end

  defp group_tests_by_path(tests) do
    tests
    |> Enum.group_by(&extract_path_pattern/1)
    |> Enum.sort_by(&path_pattern_priority/1)
  end

  defp extract_path_pattern(test) do
    conditions = get_conditions(test)
    url_condition = find_condition_by_type(conditions, "url")
    path_condition = find_condition_by_type(conditions, "path")

    cond do
      url_condition && url_condition["pattern"] ->
        extract_path_info_from_url(url_condition)

      path_condition ->
        extract_path_info_from_condition(path_condition)

      true ->
        {:any, nil}
    end
  end

  defp extract_path_info_from_condition(condition) do
    case condition do
      %{"operator" => "starts_with", "pattern" => pattern} -> {:starts_with, pattern}
      %{"operator" => "equals", "pattern" => pattern} -> {:equals, pattern}
      _ -> {:any, nil}
    end
  end

  defp path_pattern_priority({key, _tests}) do
    case key do
      {:equals, _} -> 0
      {:starts_with, _} -> 1
      {:any, _} -> 2
    end
  end

  defp extract_path_info_from_url(url_condition) do
    pattern = url_condition["pattern"] || ""
    operator = url_condition["operator"] || "equals"

    case URI.parse(pattern) do
      %URI{path: path} when is_binary(path) and path != "" ->
        case operator do
          "equals" -> {:equals, path}
          "equals_without_query" -> {:equals, path}
          "starts_with" -> {:starts_with, path}
          _ -> {:any, nil}
        end

      _ ->
        {:any, nil}
    end
  end

  defp generate_path_group_clauses(host_pattern, path_info, tests, test_type) do
    # Further group by method to generate separate function clauses
    tests_by_method = group_tests_by_method(tests)

    Enum.flat_map(tests_by_method, fn {method_info, method_tests} ->
      generate_method_clause(host_pattern, path_info, method_info, method_tests, test_type)
    end)
  end

  defp group_tests_by_method(tests) do
    tests
    |> Enum.group_by(fn test ->
      conditions = get_conditions(test)
      method_condition = find_condition_by_type(conditions, "method")

      case method_condition do
        %{"value" => method} when is_binary(method) ->
          {:exact, String.upcase(method)}

        %{"value" => methods} when is_list(methods) ->
          {:list, Enum.map(methods, &String.upcase/1)}

        _ ->
          {:any, nil}
      end
    end)
    |> Enum.sort_by(fn {key, _} ->
      # Specific methods first, then lists, then any
      case key do
        {:exact, _} -> 0
        {:list, _} -> 1
        {:any, _} -> 2
      end
    end)
  end

  defp generate_method_clause(host_pattern, path_info, method_info, tests, test_type) do
    function_name = if test_type == :mock, do: "match_mock", else: "match_spy"
    host_pat = build_host_pattern(host_pattern)
    path_pat = build_path_pattern(path_info)
    method_pat = build_method_pattern(method_info)

    # Group tests by header and query param equals conditions to generate separate function clauses
    tests
    |> group_by_pattern_equals()
    |> Enum.flat_map(fn {{header_pattern, query_pattern}, grouped_tests} ->
      headers_pat = build_map_pattern_string(header_pattern, "headers")
      query_pat = build_map_pattern_string(query_pattern, "query_params")
      body = generate_method_group_body(grouped_tests, test_type)

      [
        """
        def #{function_name}(#{method_pat}, #{path_pat}, #{host_pat}, #{headers_pat}, #{query_pat}, body, scheme) do
          #{body}
        end
        """
      ]
    end)
  end

  # Group tests by their header and query param equals conditions
  # Returns list of {{header_pattern, query_pattern}, tests_with_remaining_conditions}
  defp group_by_pattern_equals(tests) do
    tests
    |> Enum.map(&extract_pattern_equals/1)
    |> Enum.group_by(fn {pattern, _test} -> pattern end, fn {_, test} -> test end)
    |> Enum.sort_by(fn {{headers, queries}, _} ->
      # More specific patterns first (more conditions = more specific)
      -(length(headers) + length(queries))
    end)
  end

  defp extract_pattern_equals(test) do
    conditions = get_conditions(test)
    header_equals = extract_header_equals(conditions)
    query_equals = extract_query_equals(conditions)
    remaining_conditions = reject_pattern_equals(conditions)
    updated_test = set_conditions(test, remaining_conditions)
    {{header_equals, query_equals}, updated_test}
  end

  defp extract_header_equals(conditions) do
    conditions
    |> Enum.filter(&header_equals_condition?/1)
    |> Enum.map(fn c ->
      field = (get_in_map(c, ["field"]) || "") |> String.downcase()
      value = get_in_map(c, ["value"])
      {field, value}
    end)
    |> Enum.sort()
  end

  defp extract_query_equals(conditions) do
    conditions
    |> Enum.filter(&query_equals_condition?/1)
    |> Enum.map(fn c ->
      field = get_in_map(c, ["field"]) || ""
      value = get_in_map(c, ["value"])
      {field, value}
    end)
    |> Enum.sort()
  end

  defp reject_pattern_equals(conditions) do
    Enum.reject(conditions, fn c ->
      header_equals_condition?(c) or query_equals_condition?(c)
    end)
  end

  defp header_equals_condition?(condition) do
    get_in_map(condition, ["type"]) == "header" and
      (get_in_map(condition, ["operator"]) || "equals") == "equals"
  end

  defp query_equals_condition?(condition) do
    get_in_map(condition, ["type"]) == "query" and
      (get_in_map(condition, ["operator"]) || "equals") == "equals"
  end

  # Build pattern string from equals list
  defp build_map_pattern_string([], var_name), do: var_name

  defp build_map_pattern_string(equals_list, var_name) do
    matches =
      Enum.map_join(equals_list, ", ", fn {field, value} ->
        "#{code_literal(field)} => #{code_literal(value)}"
      end)

    "%{#{matches}} = #{var_name}"
  end

  defp set_conditions(test, conditions) when is_map(test) do
    cond do
      Map.has_key?(test, "conditions") -> Map.put(test, "conditions", conditions)
      Map.has_key?(test, :conditions) -> Map.put(test, :conditions, conditions)
      true -> Map.put(test, "conditions", conditions)
    end
  end

  defp build_path_pattern({:starts_with, prefix}) do
    "<<#{code_literal(prefix)}::binary, _rest::binary>> = path"
  end

  defp build_path_pattern({:equals, exact_path}) do
    "#{code_literal(exact_path)} = path"
  end

  defp build_path_pattern({:any, _}) do
    "path"
  end

  defp build_method_pattern({:exact, method}) do
    "#{code_literal(method)} = method"
  end

  defp build_method_pattern({:list, _methods}) do
    "method"
  end

  defp build_method_pattern({:any, _}) do
    "method"
  end

  # Generate body for tests with same host+path+method
  # Only uses cond if there are multiple tests or if method is a list that needs checking
  defp generate_method_group_body(tests, test_type) do
    if length(tests) == 1 do
      # Single test - direct match with any remaining conditions
      [test] = tests
      generate_single_test_body(test, test_type)
    else
      # Multiple tests - use cond for remaining conditions (headers, query, body, etc.)
      generate_cond_body(tests, test_type)
    end
  end

  defp generate_single_test_body(test, test_type) do
    test_data = build_inline_test_data(test, test_type)
    conditions = get_conditions(test)

    # Get non-method conditions that need checking
    runtime_checks = build_runtime_condition_checks(conditions)

    # Build comment with test info (sanitized to prevent code injection)
    test_name = get_in_map(test, ["name"]) || get_in_map(test, [:name]) || "Unnamed"
    test_id = get_in_map(test, ["id"]) || get_in_map(test, [:id]) || "?"
    priority = get_priority(test)
    enabled = if test_enabled?(test), do: "enabled", else: "disabled"
    safe_name = sanitize_for_comment(test_name)
    safe_id = sanitize_for_comment(test_id)
    comment = "# Test: #{safe_name}\n  # ID: #{safe_id} | Priority: #{priority} | #{enabled}"

    if runtime_checks == [] do
      "#{comment}\n  {:match, #{code_literal(test_data)}, %{match_type: :compiled}}"
    else
      check_code = Enum.join(runtime_checks, " and ")

      """
      #{comment}
        if #{check_code} do
          {:match, #{code_literal(test_data)}, %{match_type: :compiled}}
        else
          nil
        end
      """
    end
  end

  defp generate_cond_body(tests, test_type) do
    sorted_tests = sort_tests_for_matching(tests)

    branches =
      Enum.map(sorted_tests, fn test ->
        test_data = build_inline_test_data(test, test_type)
        conditions = get_conditions(test)

        # Build non-method condition checks (method already matched in function head)
        runtime_checks = build_runtime_condition_checks(conditions)

        condition_code =
          if runtime_checks == [] do
            "true"
          else
            Enum.join(runtime_checks, " and ")
          end

        # Add comment with test info (sanitized to prevent code injection)
        test_name = get_in_map(test, ["name"]) || get_in_map(test, [:name]) || "Unnamed"
        test_id = get_in_map(test, ["id"]) || get_in_map(test, [:id]) || "?"
        priority = get_priority(test)
        enabled = if test_enabled?(test), do: "enabled", else: "disabled"
        safe_name = sanitize_for_comment(test_name)
        safe_id = sanitize_for_comment(test_id)

        """
            # Test: #{safe_name}
            # ID: #{safe_id} | Priority: #{priority} | #{enabled}
            #{condition_code} ->
              {:match, #{code_literal(test_data)}, %{match_type: :compiled}}
        """
      end)

    branches_with_catchall = branches ++ ["      # No match\n      true ->\n        nil\n"]

    """
    cond do
    #{Enum.join(branches_with_catchall, "\n")}
        end
    """
  end

  # Build checks for non-method conditions (headers, query, body, etc.)
  defp build_runtime_condition_checks(conditions) do
    conditions
    |> Enum.map(&build_runtime_condition_check/1)
    |> Enum.reject(&is_nil/1)
  end

  defp build_runtime_condition_check(%{"type" => "header"} = condition) do
    # Downcase the field to match normalized headers (runtime normalizes all header keys to lowercase)
    field = (get_in_map(condition, ["field"]) || "") |> String.downcase()
    value = get_in_map(condition, ["value"])
    operator = get_in_map(condition, ["operator"]) || "equals"

    "match_header?(headers, #{code_literal(field)}, #{code_literal(value)}, #{code_literal(operator)})"
  end

  defp build_runtime_condition_check(%{"type" => "query"} = condition) do
    field = get_in_map(condition, ["field"]) || ""
    value = get_in_map(condition, ["value"])
    operator = get_in_map(condition, ["operator"]) || "equals"

    "match_query?(query_params, #{code_literal(field)}, #{code_literal(value)}, #{code_literal(operator)})"
  end

  defp build_runtime_condition_check(%{"type" => "request_body"} = condition) do
    value = get_in_map(condition, ["value"]) || ""
    operator = get_in_map(condition, ["operator"]) || "contains"
    "match_body?(body, #{code_literal(value)}, #{code_literal(operator)})"
  end

  defp build_runtime_condition_check(%{"type" => "method", "value" => methods})
       when is_list(methods) do
    # Method is a list - need to check in runtime
    methods_str = Enum.map_join(methods, ", ", &code_literal(String.upcase(&1)))
    "method in [#{methods_str}]"
  end

  defp build_runtime_condition_check(%{"type" => "client_ip"}) do
    # client_ip requires request context we don't have here
    nil
  end

  # Skip conditions handled by pattern matching
  defp build_runtime_condition_check(%{"type" => type})
       when type in ["host", "path", "url", "protocol", "method"] do
    nil
  end

  defp build_runtime_condition_check(_), do: nil

  # Sort tests by priority (lower = higher priority), then by created_at (latest first)
  defp sort_tests_for_matching(tests) do
    Enum.sort_by(tests, fn test ->
      priority = get_priority(test)
      # Use negative timestamp so latest comes first (descending order)
      created_at = get_created_at(test)
      {priority, created_at}
    end)
  end

  defp get_created_at(test) do
    case get_in_map(test, ["inserted_at"]) || get_in_map(test, [:inserted_at]) ||
           get_in_map(test, ["created_at"]) || get_in_map(test, [:created_at]) do
      nil -> 0
      %DateTime{} = dt -> -DateTime.to_unix(dt, :microsecond)
      %NaiveDateTime{} = ndt -> -(ndt |> NaiveDateTime.to_gregorian_seconds() |> elem(0))
      ts when is_integer(ts) -> -ts
      _ -> 0
    end
  end

  defp build_host_pattern(:any), do: "host"
  defp build_host_pattern(host) when is_binary(host), do: "#{code_literal(host)} = host"

  defp build_inline_test_data(test, test_type) do
    base_data = %{
      id: get_field(test, "id"),
      name: get_field(test, "name"),
      type: test_type,
      enabled: test_enabled?(test)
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
      assertions: get_field(test, "assertions") || %{},
      priority: get_priority(test)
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

  defp get_conditions(test) do
    conditions = get_in_map(test, ["conditions"]) || get_in_map(test, [:conditions]) || %{}

    cond do
      is_map(conditions) -> Map.values(conditions)
      is_list(conditions) -> conditions
      true -> []
    end
  end

  defp find_condition_by_type(conditions, type) do
    Enum.find(conditions, fn c ->
      c_type = get_in_map(c, ["type"]) || get_in_map(c, [:type])
      c_type == type
    end)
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

  defp generate_helper_functions do
    ~S'''
    # Header matching helper
    defp match_header?(headers, field, expected_value, operator) do
      normalized = normalize_headers(headers)
      actual = Map.get(normalized, String.downcase(field))

      case expected_value do
        nil -> actual != nil
        value -> match_pattern?(actual || "", value, operator)
      end
    end

    # Query parameter matching helper
    defp match_query?(query_params, field, expected_value, operator) do
      actual = Map.get(query_params, field)

      case expected_value do
        nil -> actual != nil
        value -> match_pattern?(actual || "", value, operator)
      end
    end

    # Body matching helper
    defp match_body?(body, expected, operator) do
      body_str = ensure_string(body)

      case operator do
        "equals" -> body_str == expected
        "contains" -> String.contains?(body_str, expected)
        "regex" ->
          case Regex.compile(expected) do
            {:ok, regex} -> Regex.match?(regex, body_str)
            _ -> false
          end
        _ -> false
      end
    end

    # JSON body matching helper
    defp match_json_body?(body, json_path, expected) do
      with body_str when is_binary(body_str) <- ensure_string(body),
           {:ok, parsed} <- Jason.decode(body_str) do
        actual = get_json_path(parsed, json_path)
        actual == expected
      else
        _ -> false
      end
    end

    # XML body matching helper
    defp match_xml_body?(_body, _xpath, _expected) do
      # Simplified - would need proper XPath implementation
      false
    end

    defp get_json_path(data, "$") do
      data
    end

    defp get_json_path(data, path) when is_binary(path) do
      path
      |> String.replace_prefix("$.", "")
      |> String.split(".")
      |> Enum.reduce(data, fn key, acc ->
        case acc do
          %{} = map -> Map.get(map, key)
          _ -> nil
        end
      end)
    end

    # Pattern matching helper
    defp match_pattern?(actual, pattern, operator) do
      case operator do
        "equals" -> actual == pattern
        "contains" -> is_binary(actual) && String.contains?(actual, pattern)
        "starts_with" -> is_binary(actual) && String.starts_with?(actual, pattern)
        "ends_with" -> is_binary(actual) && String.ends_with?(actual, pattern)
        "regex" ->
          case Regex.compile(pattern) do
            {:ok, regex} -> is_binary(actual) && Regex.match?(regex, actual)
            _ -> false
          end
        _ -> actual == pattern
      end
    end

    # Normalize headers to lowercase keys
    defp normalize_headers(headers) when is_map(headers) do
      Map.new(headers, fn {k, v} -> {String.downcase(to_string(k)), v} end)
    end

    defp normalize_headers(_), do: %{}

    defp ensure_string(nil), do: ""
    defp ensure_string(binary) when is_binary(binary), do: binary
    defp ensure_string(other), do: inspect(other)
    '''
  end
end
