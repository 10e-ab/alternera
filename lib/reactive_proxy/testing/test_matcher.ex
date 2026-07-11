defmodule ReactiveProxy.Testing.TestMatcher do
  @moduledoc """
  Pattern matching logic for tests.
  Handles both header-based and condition-based matching.
  Reuses patterns from RoutingRuleMatcher for consistency.

  Supports variable substitution in condition values using `{{VARIABLE}}` syntax.
  Variables are loaded from the test's configured environment (if any) plus global variables.

  ## Compiled Tests

  When compiled tests are enabled for a tenant, this module first attempts to
  match using the compiled BEAM module for faster pattern matching. If compiled
  tests are disabled or the match fails, it falls back to interpreted matching.
  """

  require Logger
  alias ReactiveProxy.Proxy.HttpUtils
  alias ReactiveProxy.RegexCache
  alias ReactiveProxy.Testing.{TestsRuntime, VariableSubstitutor}

  # Header names for test identification (normalized to uppercase for comparison)
  @test_header "REACTIVE-PROXY-TEST-ID"
  @test_create_header "REACTIVE-PROXY-TEST-CREATE"
  @test_update_header "REACTIVE-PROXY-TEST-UPDATE"
  @test_delete_header "REACTIVE-PROXY-TEST-DELETE"
  @test_labels_header "REACTIVE-PROXY-TEST-LABELS"
  @test_create_include_url_header "REACTIVE-PROXY-TEST-CREATE-INCLUDE-URL"
  @test_create_exclude_url_header "REACTIVE-PROXY-TEST-CREATE-EXCLUDE-URL"
  @test_spy_url_header "REACTIVE-PROXY-TEST-SPY-URL"
  @test_mock_url_header "REACTIVE-PROXY-TEST-MOCK-URL"
  @test_delay_header "REACTIVE-PROXY-TEST-DELAY"

  # Headers that are control actions, not labels
  @control_headers MapSet.new([
                     "REACTIVE-PROXY-TEST-CREATE",
                     "REACTIVE-PROXY-TEST-UPDATE",
                     "REACTIVE-PROXY-TEST-DELETE",
                     "REACTIVE-PROXY-TEST-ID",
                     "REACTIVE-PROXY-TEST-CREATE-INCLUDE-URL",
                     "REACTIVE-PROXY-TEST-CREATE-EXCLUDE-URL",
                     "REACTIVE-PROXY-TEST-SPY-URL",
                     "REACTIVE-PROXY-TEST-MOCK-URL",
                     "REACTIVE-PROXY-TEST-LABELS",
                     "REACTIVE-PROXY-TEST-SEQ",
                     "REACTIVE-PROXY-TEST-DELAY"
                   ])

  # ETS table for host no-match cache
  @no_match_cache :test_no_match_cache

  # ETS table for test list cache (tenant_id -> list of enabled tests)
  @test_list_cache :test_list_cache

  @doc """
  Initializes the host no-match cache.
  Should be called on application startup.
  """
  def init_no_match_cache do
    case :ets.info(@no_match_cache) do
      :undefined ->
        :ets.new(@no_match_cache, [:set, :public, :named_table, read_concurrency: true])
        :ok

      _ ->
        :ok
    end

    case :ets.info(@test_list_cache) do
      :undefined ->
        :ets.new(@test_list_cache, [:set, :public, :named_table, read_concurrency: true])
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Invalidates the host no-match cache for a tenant.
  Should be called when tests are created, updated, or deleted.
  """
  def invalidate_host_no_match_cache(tenant_id) do
    case :ets.info(@no_match_cache) do
      :undefined ->
        :ok

      _ ->
        # Delete all entries for this tenant (cache key is {tenant_id, host, version})
        match_spec = [
          {{{:"$1", :_, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
        ]

        :ets.select_delete(@no_match_cache, match_spec)
        :ok
    end
  end

  # Check if host is cached as "no tests match"
  # effective_version is included in the key so users with different version overrides
  # don't share cache entries
  defp check_host_no_match_cache(tenant_id, host, effective_version) when is_binary(host) do
    case :ets.info(@no_match_cache) do
      :undefined ->
        :not_cached

      _ ->
        cache_key = {tenant_id, host, effective_version}

        case :ets.lookup(@no_match_cache, cache_key) do
          [{^cache_key, true}] -> :no_match
          [] -> :not_cached
        end
    end
  end

  defp check_host_no_match_cache(_tenant_id, _host, _effective_version), do: :not_cached

  # Cache that a host has no matching tests
  defp cache_host_no_match(tenant_id, host, effective_version) when is_binary(host) do
    case :ets.info(@no_match_cache) do
      :undefined ->
        :ok

      _ ->
        cache_key = {tenant_id, host, effective_version}
        :ets.insert(@no_match_cache, {cache_key, true})
        :ok
    end
  end

  defp cache_host_no_match(_tenant_id, _host, _effective_version), do: :ok

  @doc """
  Invalidates the test list cache for a tenant.
  Should be called when tests are created, updated, or deleted.

  Also invalidates `ReactiveProxy.Settings.TenantFlags` for the same
  tenant — the `body_inspection_required` flag is derived from the
  test list (plus rules), so a test mutation that doesn't drop the
  flag cache leaves the streaming path's body-inspection decision
  stale long after the tests change.

  Tolerates a non-binary `tenant_id` (e.g. `%Ash.NotLoaded{}` returned
  by destroy hooks when the attribute wasn't selected back onto the
  record). The legacy `ets:delete` path silently no-ops on weird
  keys, but `TenantFlags.invalidate/1` raises on non-binary input;
  without this guard, a Test destroy crashes inside
  `Test.change_after_transaction` and the cache stays stale, which
  in turn pins the streaming dispatcher to legacy until the next
  successful mutation.
  """
  def invalidate_test_list_cache(tenant_id) do
    if is_binary(tenant_id) do
      _ = ReactiveProxy.Settings.TenantFlags.invalidate(tenant_id)
    end

    case :ets.info(@test_list_cache) do
      :undefined ->
        :ok

      _ ->
        :ets.delete(@test_list_cache, tenant_id)
        :ok
    end
  end

  # Ensure the test list cache ETS table exists (lazy creation for hot-reload)
  defp ensure_test_list_cache do
    case :ets.info(@test_list_cache) do
      :undefined ->
        try do
          :ets.new(@test_list_cache, [:set, :public, :named_table, read_concurrency: true])
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  # Load test list with thundering herd protection.
  # Only one process per tenant queries the DB; others wait for the cached result.
  defp load_test_list(tenant_id) do
    ensure_test_list_cache()

    case :ets.lookup(@test_list_cache, tenant_id) do
      [{^tenant_id, tests}] when is_list(tests) ->
        tests

      _ ->
        # Try to claim the loading slot for this tenant
        loading_key = {:loading, tenant_id}

        if :ets.insert_new(@test_list_cache, {loading_key, true}) do
          # We won the race - fetch from DB
          try do
            tests =
              ReactiveProxy.Testing.Test
              |> Ash.Query.for_read(:list_enabled, %{}, actor: ReactiveProxy.SystemActor.new())
              |> Ash.read!(tenant: tenant_id)
              |> Enum.reject(fn test -> test.type == :probe end)

            :ets.insert(@test_list_cache, {tenant_id, tests})
            tests
          after
            :ets.delete(@test_list_cache, loading_key)
          end
        else
          # Another process is loading - wait for cached result
          await_test_list_cache(tenant_id, _remaining_ms = 500)
        end
    end
  end

  # Wait for another process to populate the test list cache
  defp await_test_list_cache(tenant_id, remaining) when remaining <= 0 do
    # Timed out - check once more, then query DB directly as last resort
    case :ets.lookup(@test_list_cache, tenant_id) do
      [{^tenant_id, tests}] when is_list(tests) -> tests
      _ -> fetch_test_list_fallback(tenant_id)
    end
  end

  defp await_test_list_cache(tenant_id, remaining) do
    Process.sleep(2)

    case :ets.lookup(@test_list_cache, tenant_id) do
      [{^tenant_id, tests}] when is_list(tests) -> tests
      _ -> await_test_list_cache(tenant_id, remaining - 2)
    end
  end

  defp fetch_test_list_fallback(tenant_id) do
    ReactiveProxy.Testing.Test
    |> Ash.Query.for_read(:list_enabled, %{}, actor: ReactiveProxy.SystemActor.new())
    |> Ash.read!(tenant: tenant_id)
    |> Enum.reject(fn test -> test.type == :probe end)
  end

  @doc """
  Checks if a request has test/mock headers.

  Returns:
  - `{:auto_create, test_id, opts}` — CREATE present + TEST-ID present, forward to upstream then create mock/spy
  - `{:auto_update, test_id, labels}` — UPDATE present + TEST-ID present, forward to upstream then update
  - `{:auto_delete, test_id, types}` — DELETE present + TEST-ID present, delete matching tests
  - `{:test_id, test_id}` — TEST-ID present (normal mock matching)
  - `:no_header` — no test headers

  The CREATE/UPDATE/DELETE header values can be:
  - `"true"`, `"TRUE"`, `"1"` — backward-compatible, defaults to `[:mock]`
  - `"mock"` — create/update/delete only mocks
  - `"spy"` — create/update/delete only spies
  - `"mock,spy"` — create/update/delete both mocks and spies

  The opts map for `:auto_create` may contain:
  - `:types` — list of types to create, e.g. `[:mock]`, `[:spy]`, `[:mock, :spy]`
  - `:include_url` — regex; only create for URLs matching this
  - `:exclude_url` — regex; skip creation for URLs matching this (wins over include)
  - `:spy_url` — regex; URLs matching this become spies (when types includes :spy)
  - `:mock_url` — regex; URLs matching this become mocks (when types includes :mock)
  - `:delay` — either `:real` (use observed upstream response time) or a
    non-negative integer (explicit milliseconds) to set `response_delay_ms`

  The `REACTIVE-PROXY-TEST-DELAY` header accepts:
  - `real` or `auto` — match the observed upstream response time
  - a non-negative integer — explicit delay in milliseconds
  """
  def check_test_header(headers) when is_map(headers) do
    normalized_headers = Map.new(headers, fn {k, v} -> {String.upcase(k), v} end)
    test_id = Map.get(normalized_headers, @test_header)

    if is_nil(test_id) do
      :no_header
    else
      delete_types = parse_types(Map.get(normalized_headers, @test_delete_header))
      create_types = parse_types(Map.get(normalized_headers, @test_create_header))
      update_types = parse_types(Map.get(normalized_headers, @test_update_header))

      cond do
        delete_types != nil ->
          {:auto_delete, test_id, delete_types}

        create_types != nil ->
          include_url = Map.get(normalized_headers, @test_create_include_url_header)
          exclude_url = Map.get(normalized_headers, @test_create_exclude_url_header)
          spy_url = Map.get(normalized_headers, @test_spy_url_header)
          mock_url = Map.get(normalized_headers, @test_mock_url_header)
          labels = extract_labels(normalized_headers)
          delay = parse_delay(Map.get(normalized_headers, @test_delay_header))

          opts =
            %{labels: labels, types: create_types}
            |> maybe_put(:include_url, include_url)
            |> maybe_put(:exclude_url, exclude_url)
            |> maybe_put(:spy_url, spy_url)
            |> maybe_put(:mock_url, mock_url)
            |> maybe_put(:delay, delay)

          {:auto_create, test_id, opts}

        update_types != nil ->
          labels = extract_labels(normalized_headers)
          delay = parse_delay(Map.get(normalized_headers, @test_delay_header))

          update_info =
            %{labels: labels, types: update_types}
            |> maybe_put(:delay, delay)

          {:auto_update, test_id, update_info}

        true ->
          {:test_id, test_id}
      end
    end
  end

  def check_test_header(_), do: :no_header

  # Parses the REACTIVE-PROXY-TEST-DELAY header.
  #
  # Returns:
  # - `:real` — use the observed upstream response time
  # - a non-negative integer — explicit delay in milliseconds
  # - `nil` — header absent or invalid (no change to default behavior)
  defp parse_delay(nil), do: nil

  defp parse_delay(value) when is_binary(value) do
    trimmed = value |> String.trim() |> String.downcase()

    if trimmed in ["real", "auto"] do
      :real
    else
      case Integer.parse(trimmed) do
        {n, ""} when n >= 0 -> n
        _ -> nil
      end
    end
  end

  defp parse_delay(_), do: nil

  # Parses CREATE/UPDATE/DELETE header values into a list of types.
  # Returns nil if the header is not set or has an invalid value.
  defp parse_types(nil), do: nil

  defp parse_types(value) when value in ["true", "TRUE", "1"], do: [:mock]

  defp parse_types(value) when is_binary(value) do
    types =
      value
      |> String.downcase()
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      # Safety: filter above ensures only "mock"/"spy" reach to_existing_atom
      |> Enum.filter(&(&1 in ["mock", "spy"]))
      |> Enum.map(&String.to_existing_atom/1)

    if types == [], do: nil, else: types
  end

  # Extract labels from reactive-proxy-* headers:
  # 1. All REACTIVE-PROXY-* headers (excluding control headers) → strip prefix, use as key:value
  # 2. REACTIVE-PROXY-TEST-LABELS header → parse comma-separated key:value pairs
  @max_label_count 20
  @max_label_key_length 64
  @max_label_value_length 256

  defp extract_labels(normalized_headers) do
    # Auto-labels from reactive-proxy-* headers (capped to prevent abuse)
    auto_labels =
      normalized_headers
      |> Enum.filter(fn {k, _v} ->
        String.starts_with?(k, "REACTIVE-PROXY-") and not MapSet.member?(@control_headers, k)
      end)
      |> Enum.take(@max_label_count)
      |> Map.new(fn {k, v} ->
        key = k |> String.replace_prefix("REACTIVE-PROXY-", "") |> String.downcase()

        {String.slice(key, 0, @max_label_key_length),
         String.slice(to_string(v), 0, @max_label_value_length)}
      end)

    # Extra labels from REACTIVE-PROXY-TEST-LABELS header (comma-separated key:value)
    labels_header = Map.get(normalized_headers, @test_labels_header, "")

    extra_labels =
      labels_header
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.take(@max_label_count)
      |> Map.new(fn tag ->
        case String.split(tag, ":", parts: 2) do
          [key, value] ->
            {String.slice(String.downcase(key), 0, @max_label_key_length),
             String.slice(value, 0, @max_label_value_length)}

          [key] ->
            {String.slice(String.downcase(key), 0, @max_label_key_length), "true"}
        end
      end)

    auto_labels
    |> Map.merge(extra_labels)
    |> Enum.sort_by(fn {k, _} -> k end)
    |> Enum.take(@max_label_count)
    |> Map.new()
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @doc """
  Finds matching tests for a request.

  First checks the host no-match cache to skip evaluation for hosts with no matching tests.
  Then tries compiled tests (if enabled), then falls back to interpreted matching.
  For mock tests, compiled matches include inline response data for fast responses.
  Returns {:ok, test, match_info} or {:error, reason}
  """
  def find_matching_test(request, tenant_id) do
    host = request[:host] || ""

    # Extract version overrides from auth_info (if present)
    auth_info = request[:auth_info] || %{}

    version_overrides =
      case {Map.get(auth_info, :mock_version), Map.get(auth_info, :spy_version)} do
        {nil, nil} -> nil
        {mv, sv} -> %{mock: mv, spy: sv}
      end

    # Include effective version in cache key so different users don't share cache
    effective_mock_version =
      if version_overrides, do: version_overrides[:mock], else: :default

    # Check host no-match cache first
    case check_host_no_match_cache(tenant_id, host, effective_mock_version) do
      :no_match ->
        # Host is cached as having no matching tests
        {:error, :no_match}

      :not_cached ->
        # Not cached, do full evaluation
        do_find_matching_test(request, tenant_id, host, version_overrides, effective_mock_version)
    end
  end

  defp do_find_matching_test(request, tenant_id, host, version_overrides, effective_mock_version) do
    Logger.debug("[TestMatcher] Finding matching test for request")

    # Try compiled tests first if enabled
    case TestsRuntime.execute_match(tenant_id, request, version_overrides) do
      {:ok, test_data, match_info} when is_map(test_data) ->
        # Check if we have inline response data (mock with status_code)
        # If so, use it directly without database lookup
        if has_inline_response_data?(test_data) do
          Logger.debug(
            "[TestMatcher] Using inline compiled mock response for test #{test_data.id}"
          )

          {:ok, test_data, Map.put(match_info, :inline_response, true)}
        else
          # Spy test or mock without inline data - fetch full record
          Logger.debug("[TestMatcher] Compiled match found, fetching full test #{test_data.id}")
          fetch_test_by_id(test_data.id, tenant_id, match_info)
        end

      {:error, :no_host_tests} ->
        # Compiled module confirmed: this host has no tests at all. Safe to cache.
        Logger.debug("[TestMatcher] No compiled tests for host #{host}")
        cache_host_no_match(tenant_id, host, effective_mock_version)
        {:error, :no_match}

      {:error, :no_match} ->
        # Compiled tests exist for this host but this specific request didn't match.
        # Do NOT cache — a different request (path/method/headers) could still match.
        Logger.debug("[TestMatcher] No compiled test match")
        {:error, :no_match}

      {:fallback, :interpreted} ->
        # No compiled module — use interpreted matching.
        Logger.debug("[TestMatcher] Using interpreted test matching")
        result = find_test_by_conditions(request, tenant_id)

        case result do
          {:error, :no_host_tests} ->
            Logger.debug("[TestMatcher] No interpreted tests for host #{host}")
            cache_host_no_match(tenant_id, host, effective_mock_version)

          {:error, :no_tests} ->
            cache_host_no_match(tenant_id, host, effective_mock_version)

          _ ->
            :ok
        end

        result
    end
  end

  # Returns true if any test in the list could potentially match this host.
  # A test with no host/URL condition is treated as matching any host.
  defp has_tests_for_host?([], _host), do: false

  defp has_tests_for_host?(tests, host) do
    Enum.any?(tests, fn test ->
      conditions = Map.values(test.conditions || %{})

      url_cond =
        Enum.find(conditions, fn c ->
          is_map(c) and Map.get(c, "enabled", true) and c["type"] == "url"
        end)

      host_cond =
        Enum.find(conditions, fn c ->
          is_map(c) and Map.get(c, "enabled", true) and c["type"] == "host"
        end)

      cond do
        url_cond ->
          test_host = url_cond |> Map.get("pattern", "") |> extract_host_from_pattern()
          test_host == :any or test_host == host

        host_cond ->
          Map.get(host_cond, "value", "") == host

        # No host or URL condition — test can match any host
        true ->
          true
      end
    end)
  end

  defp extract_host_from_pattern(pattern) when is_binary(pattern) do
    case URI.parse(pattern) do
      %URI{host: h} when is_binary(h) and h != "" -> h
      _ -> :any
    end
  end

  defp extract_host_from_pattern(_), do: :any

  # Check if the compiled test data has inline response data
  # Mock tests with status_code have inline response data
  defp has_inline_response_data?(test_data) do
    test_type = Map.get(test_data, :type)
    has_status = Map.has_key?(test_data, :status_code)

    test_type in ["mock", :mock] and has_status
  end

  # Fetch full test record by ID after compiled match (for spy tests)
  defp fetch_test_by_id(test_id, tenant_id, match_info) do
    require Ash.Query

    case ReactiveProxy.Testing.Test
         |> Ash.Query.for_read(:read, %{}, actor: ReactiveProxy.SystemActor.new())
         |> Ash.Query.filter(id: test_id)
         |> Ash.read!(tenant: tenant_id) do
      [test] ->
        {:ok, test, match_info}

      [] ->
        Logger.warning("[TestMatcher] Compiled test #{test_id} not found in database")
        {:error, :not_found}
    end
  rescue
    error ->
      Logger.error("[TestMatcher] Failed to fetch test #{test_id}: #{inspect(error)}")
      {:error, :fetch_failed}
  end

  @doc """
  Compiles test conditions for efficient matching.
  Caches compiled patterns in ETS.
  """
  def compile_conditions(conditions) when is_list(conditions) do
    Enum.map(conditions, &compile_condition/1)
  end

  def compile_conditions(conditions) when is_map(conditions) do
    conditions
    |> Map.values()
    |> Enum.map(&compile_condition/1)
  end

  def compile_conditions(_), do: []

  @doc """
  Checks if a test matches the given request.
  Evaluates all conditions - ALL must match.
  """
  def matches?(test, request) do
    conditions = test.conditions || %{}

    if conditions == %{} do
      # No conditions means it doesn't match (unless matched by header)
      false
    else
      # All enabled conditions must match
      # Filter out disabled conditions before evaluating
      conditions
      |> Map.values()
      |> Enum.filter(fn condition -> Map.get(condition, "enabled", true) end)
      |> Enum.all?(fn condition ->
        case evaluate_condition(condition, request) do
          {:match, _details} -> true
          :no_match -> false
        end
      end)
    end
  end

  @doc """
  Evaluates a single condition and returns detailed match information.
  Returns {:match, details} or {:no_match, details} where details contains
  expected and actual values.
  """
  def evaluate_condition_with_details(condition, request) do
    # Guard against invalid condition structures
    if is_map(condition) and Map.has_key?(condition, "type") do
      case evaluate_condition(condition, request) do
        {:match, details} ->
          {:match, details}

        :no_match ->
          # Re-evaluate to get the actual value for mismatch details
          details = extract_condition_details(condition, request)
          {:no_match, details}
      end
    else
      {:no_match, %{type: "invalid", error: "Condition missing required 'type' field"}}
    end
  end

  defp extract_condition_details(condition, _request) when not is_map(condition) do
    %{type: "invalid", error: "Condition is not a map", raw: inspect(condition)}
  end

  defp extract_condition_details(condition, request) do
    type = Map.get(condition, "type")
    dispatch_extract_details(type, condition, request)
  end

  defp dispatch_extract_details("method", condition, request) do
    %{type: "method", expected: Map.get(condition, "value"), actual: request.method}
  end

  defp dispatch_extract_details("url", condition, request) do
    extract_url_details(condition, request)
  end

  defp dispatch_extract_details("host", condition, request) do
    expected = Map.get(condition, "value") || Map.get(condition, "pattern")
    %{type: "host", expected: expected, actual: request.host}
  end

  defp dispatch_extract_details("path", condition, request) do
    %{type: "path", expected: Map.get(condition, "pattern"), actual: request.path}
  end

  defp dispatch_extract_details("header", condition, request) do
    field = Map.get(condition, "field")

    %{
      type: "header",
      field: field,
      expected: Map.get(condition, "value"),
      actual: get_header_value(request.headers, field)
    }
  end

  defp dispatch_extract_details("query", condition, request) do
    field = Map.get(condition, "field")

    %{
      type: "query",
      field: field,
      expected: Map.get(condition, "value"),
      actual: Map.get(request.query_params, field)
    }
  end

  defp dispatch_extract_details("request_body", condition, request) do
    %{
      type: "request_body",
      expected: Map.get(condition, "value"),
      actual: get_request_body_as_string(request)
    }
  end

  defp dispatch_extract_details("request_body_json", condition, request) do
    extract_json_body_details(condition, request)
  end

  defp dispatch_extract_details("request_body_xml", condition, request) do
    extract_xml_body_details(condition, request)
  end

  defp dispatch_extract_details("port", condition, request) do
    %{
      type: "port",
      expected: Map.get(condition, "value"),
      actual: HttpUtils.extract_port_from_request(request)
    }
  end

  defp dispatch_extract_details("client_ip", condition, request) do
    %{
      type: "client_ip",
      expected: Map.get(condition, "pattern") || Map.get(condition, "value"),
      actual: request[:client_ip]
    }
  end

  defp dispatch_extract_details(_, _condition, _request) do
    %{type: "unknown", expected: nil, actual: nil}
  end

  defp extract_url_details(condition, request) do
    pattern = Map.get(condition, "pattern")
    operator = Map.get(condition, "operator", "equals")
    raw_actual = build_url_from_request(request, operator)

    Logger.debug("[TestMatcher.extract_condition_details] URL condition:")

    Logger.debug(
      "  Raw pattern: #{inspect(pattern)}, Raw actual: #{inspect(raw_actual)}, Operator: #{inspect(operator)}"
    )

    normalized_actual = normalize_url(raw_actual)
    normalized_pattern = normalize_url(pattern)

    {final_actual, final_pattern} =
      if operator == "equals_without_query" do
        {strip_query_params(normalized_actual), strip_query_params(normalized_pattern)}
      else
        {normalized_actual, normalized_pattern}
      end

    Logger.debug(
      "  Final pattern: #{inspect(final_pattern)}, Final actual: #{inspect(final_actual)}"
    )

    %{type: "url", expected: String.trim(final_pattern), actual: final_actual}
  end

  defp extract_json_body_details(condition, request) do
    json_path = Map.get(condition, "json_path", "$")
    expected = Map.get(condition, "expected_value")
    body = get_request_body_as_string(request)

    actual =
      with {:ok, json_data} <- parse_json_body(body),
           {:ok, value} <- Warpath.query(json_data, json_path) do
        value
      else
        _ -> nil
      end

    %{type: "json", path: json_path, expected: expected, actual: serialize_for_display(actual)}
  end

  defp extract_xml_body_details(condition, request) do
    xpath = Map.get(condition, "xpath", "//root")
    expected = Map.get(condition, "expected_value")
    body = get_request_body_as_string(request)

    actual = extract_xml_value(body, xpath, expected)

    %{type: "xml", path: xpath, expected: expected, actual: actual}
  end

  defp extract_xml_value(body, xpath, expected) do
    case parse_xml_body(body) do
      {:ok, xml_doc} -> query_xml_value(xml_doc, xpath, expected)
      {:error, _} -> nil
    end
  end

  defp query_xml_value(xml_doc, xpath, expected) do
    xpath_charlist =
      xpath
      |> ReactiveProxy.XPathUtils.normalize_namespace_wildcards()
      |> String.to_charlist()

    raw_result = :xmerl_xpath.string(xpath_charlist, xml_doc)

    if String.starts_with?(expected || "", ["<?xml", "<"]) do
      raw_result |> Enum.map(&serialize_xml_element/1) |> Enum.reject(&is_nil/1) |> List.first()
    else
      raw_result
      |> Enum.map(&extract_xml_node_value/1)
      |> Enum.reject(&(&1 == nil || &1 == ""))
      |> List.first()
    end
  rescue
    _ -> nil
  end

  defp build_url_from_request(request, operator) do
    # Build URL from request components
    scheme = if Map.get(request, :protocol) == "https", do: "https", else: "http"
    host = request.host || ""

    # Handle empty string path
    path =
      case request.path do
        nil -> "/"
        "" -> "/"
        p -> p
      end

    Logger.debug(
      "[TestMatcher] Building URL - host: #{inspect(host)}, path: #{inspect(path)}, query_params: #{inspect(request.query_params)}, operator: #{operator}"
    )

    # Only include query params if operator is not "equals_without_query"
    query_string =
      if operator == "equals_without_query" do
        ""
      else
        case request.query_params do
          params when params == %{} or is_nil(params) ->
            ""

          params ->
            "?" <> Enum.map_join(params, "&", fn {k, v} -> "#{k}=#{v}" end)
        end
      end

    url = "#{scheme}://#{host}#{path}#{query_string}"
    Logger.debug("[TestMatcher] Built URL: #{inspect(url)}")
    url
  end

  defp get_header_value(headers, field) when is_map(headers) and is_binary(field) do
    # Try exact match first, then case-insensitive
    headers[field] || headers[String.downcase(field)] ||
      Enum.find_value(headers, fn {k, v} ->
        if String.downcase(k) == String.downcase(field), do: v
      end)
  end

  defp get_header_value(_, _), do: nil

  defp serialize_for_display(value) when is_map(value) or is_list(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _} -> inspect(value)
    end
  end

  defp serialize_for_display(value), do: value

  # Private functions

  defp find_test_by_conditions(request, tenant_id) do
    # Get all enabled tests for the tenant, ordered by priority
    # Exclude :probe type tests - they are executed manually, not by matching traffic
    # Uses ETS cache with thundering herd protection to avoid DB pool exhaustion
    tests = load_test_list(tenant_id)
    host = request[:host] || ""

    case tests do
      [] ->
        {:error, :no_tests}

      tests ->
        if has_tests_for_host?(tests, host) do
          case find_first_match(tests, request) do
            {:ok, test, matched_conditions} ->
              {:ok, test, %{match_type: :conditions, matched_conditions: matched_conditions}}

            :no_match ->
              {:error, :no_match}
          end
        else
          {:error, :no_host_tests}
        end
    end
  rescue
    error ->
      Logger.error("Failed to list tests: #{inspect(error)}")
      {:error, :list_failed}
  end

  defp find_first_match([], _request), do: :no_match

  defp find_first_match([test | rest], request) do
    case evaluate_test_conditions(test, request) do
      {:match, matched_conditions} ->
        {:ok, test, matched_conditions}

      :no_match ->
        find_first_match(rest, request)
    end
  end

  defp evaluate_test_conditions(test, request) do
    conditions = test.conditions || %{}

    Logger.debug("[TestMatcher] Evaluating test: #{test.name || test.id}")
    Logger.debug("[TestMatcher] Number of conditions: #{map_size(conditions)}")

    if conditions == %{} do
      :no_match
    else
      # Load variables for this test's environment (if configured)
      variables = load_test_variables(test)

      # Conditions are stored as a map, so we need to get the values
      # Filter out disabled conditions and invalid (non-map) entries before evaluating
      matched =
        conditions
        |> Map.values()
        |> Enum.filter(fn condition ->
          is_map(condition) and Map.get(condition, "enabled", true)
        end)
        |> Enum.reduce_while(%{}, fn condition, acc ->
          # Substitute variables in condition values
          substituted_condition = substitute_condition_variables(condition, variables)

          Logger.debug(
            "[TestMatcher] Evaluating condition type: #{substituted_condition["type"]}"
          )

          case evaluate_condition(substituted_condition, request) do
            {:match, details} ->
              Logger.debug("[TestMatcher] Condition matched: #{inspect(substituted_condition)}")
              {:cont, Map.merge(acc, details)}

            :no_match ->
              Logger.debug(
                "[TestMatcher] Condition did not match: #{inspect(substituted_condition)}"
              )

              {:halt, :no_match}
          end
        end)

      case matched do
        :no_match -> :no_match
        details -> {:match, details}
      end
    end
  end

  # Load variables for a test based on its environment_id
  defp load_test_variables(test) do
    tenant_id = test.tenant_id
    environment_id = test.environment_id

    if tenant_id do
      VariableSubstitutor.load_variables(tenant_id, environment_id)
    else
      %{}
    end
  end

  # Substitute variables in condition values
  defp substitute_condition_variables(condition, variables) when map_size(variables) == 0 do
    condition
  end

  defp substitute_condition_variables(condition, variables) do
    condition
    |> maybe_substitute_field("value", variables)
    |> maybe_substitute_field("pattern", variables)
    |> maybe_substitute_field("expected_value", variables)
  end

  defp maybe_substitute_field(condition, field, variables) do
    case Map.get(condition, field) do
      nil ->
        condition

      value when is_binary(value) ->
        Map.put(condition, field, VariableSubstitutor.substitute(value, variables))

      _ ->
        condition
    end
  end

  defp compile_condition(condition) do
    # Cache compiled patterns if needed
    # For now, just return the condition as-is
    condition
  end

  defp evaluate_condition(%{"type" => "url"} = condition, request) do
    operator = Map.get(condition, "operator", "equals")
    pattern = String.trim(Map.get(condition, "pattern", ""))
    request_url = build_request_url(request)

    normalized_request = normalize_url(request_url)
    normalized_pattern = normalize_url(pattern)

    {final_request, final_pattern} =
      apply_url_operator_normalization(operator, normalized_request, normalized_pattern)

    match_result = match_pattern?(final_request, final_pattern, operator)

    if match_result do
      {:match, %{url: %{pattern: pattern, actual: request_url, operator: operator}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "host"} = condition, request) do
    operator = Map.get(condition, "operator", "equals")
    value = Map.get(condition, "value", "")
    request_host = HttpUtils.get_host_from_request(request)

    if match_pattern?(request_host, value, operator) do
      {:match, %{host: %{pattern: value, actual: request_host, operator: operator}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "path"} = condition, request) do
    # Support both "pattern" and "value" keys for path conditions
    pattern = Map.get(condition, "pattern") || Map.get(condition, "value", "")
    operator = Map.get(condition, "operator", "equals")
    # Use extract_path_from_request to handle both :path and :uri fields
    request_path = extract_path_from_request(request)

    if match_pattern?(request_path, pattern, operator) do
      {:match, %{path: %{pattern: pattern, actual: request_path, operator: operator}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "method", "value" => allowed_methods}, request) do
    request_method = String.upcase(to_string(request[:method] || ""))
    methods = if is_list(allowed_methods), do: allowed_methods, else: [allowed_methods]

    if request_method in Enum.map(methods, &String.upcase/1) do
      {:match, %{method: %{allowed: methods, actual: request_method}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "header"} = condition, request) do
    # Support both "field" and "name" for backward compatibility
    header_name = Map.get(condition, "field") || Map.get(condition, "name", "")
    expected_value = Map.get(condition, "value")
    operator = Map.get(condition, "operator", "equals")

    request_headers = normalize_headers(request[:headers] || %{})
    normalized_name = String.downcase(header_name)
    actual_value = Map.get(request_headers, normalized_name)

    matched =
      case expected_value do
        nil -> Map.has_key?(request_headers, normalized_name)
        value -> match_pattern?(actual_value || "", value, operator)
      end

    if matched do
      {:match, %{header: %{name: header_name, expected: expected_value, actual: actual_value}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "query"} = condition, request) do
    # Support both "field" and "name" for backward compatibility
    param_name = Map.get(condition, "field") || Map.get(condition, "name", "")
    expected_value = Map.get(condition, "value")
    operator = Map.get(condition, "operator", "equals")

    query_params = HttpUtils.parse_query_string(request[:query_string] || "")
    actual_value = Map.get(query_params, param_name)

    matched =
      case expected_value do
        nil -> Map.has_key?(query_params, param_name)
        value -> match_pattern?(actual_value || "", value, operator)
      end

    if matched do
      {:match, %{query: %{name: param_name, expected: expected_value, actual: actual_value}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "protocol", "value" => expected_protocol}, request) do
    request_scheme = String.downcase(to_string(request[:scheme] || "http"))

    if String.downcase(expected_protocol) == request_scheme do
      {:match, %{protocol: %{expected: expected_protocol, actual: request_scheme}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "port", "value" => expected_port}, request) do
    request_port = HttpUtils.extract_port_from_request(request)

    matched =
      case {expected_port, request_port} do
        {port, port} when is_integer(port) ->
          true

        {port_str, port} when is_binary(port_str) and is_integer(port) ->
          case Integer.parse(port_str) do
            {parsed, ""} -> parsed == port
            _ -> false
          end

        _ ->
          false
      end

    if matched do
      {:match, %{port: %{expected: expected_port, actual: request_port}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "client_ip"} = condition, request) do
    pattern = Map.get(condition, "pattern") || Map.get(condition, "value", "")
    operator = Map.get(condition, "operator", "equals")
    request_ip = request[:client_ip] || ""

    if match_ip_pattern?(request_ip, pattern, operator) do
      {:match, %{client_ip: %{pattern: pattern, actual: request_ip, operator: operator}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(
         %{"type" => "boolean", "field" => field, "value" => expected_value},
         request
       ) do
    actual_value = get_boolean_field(field, request)
    expected_bool = parse_boolean(expected_value)

    if actual_value == expected_bool do
      {:match, %{boolean: %{field: field, expected: expected_bool, actual: actual_value}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "request_body"} = condition, request) do
    operator = Map.get(condition, "operator", "contains")
    expected_value = Map.get(condition, "value", "")

    # Get request body as string
    body = get_request_body_as_string(request)

    Logger.debug("[TestMatcher] Request body condition:")
    Logger.debug("  Operator: #{operator}")
    Logger.debug("  Expected: #{inspect(expected_value)}")
    Logger.debug("  Body length: #{byte_size(body)}")

    matched = match_body_text?(body, expected_value, operator)

    if matched do
      {:match, %{request_body: %{operator: operator, expected: expected_value, matched: true}}}
    else
      :no_match
    end
  rescue
    error ->
      Logger.error("[TestMatcher] Error evaluating request_body condition: #{inspect(error)}")
      :no_match
  end

  defp evaluate_condition(%{"type" => "request_body_json"} = condition, request) do
    operator = Map.get(condition, "operator", "json_path")
    json_path = Map.get(condition, "json_path", "$")
    # Normalize empty string to nil for existence checks
    expected_value =
      case Map.get(condition, "expected_value") do
        "" -> nil
        val -> val
      end

    # Get request body as string
    body = get_request_body_as_string(request)

    Logger.debug("[TestMatcher] Request body JSON condition:")
    Logger.debug("  JSON path: #{json_path}")

    Logger.debug(
      "  Expected: #{inspect(expected_value)} (existence check: #{expected_value == nil})"
    )

    case parse_json_body(body) do
      {:ok, json_data} ->
        case evaluate_json_path(json_data, json_path, expected_value, operator) do
          {:match, details} ->
            {:match, %{request_body_json: details}}

          :no_match ->
            :no_match
        end

      {:error, reason} ->
        Logger.warning("[TestMatcher] Failed to parse JSON body: #{reason}")
        :no_match
    end
  rescue
    error ->
      Logger.error(
        "[TestMatcher] Error evaluating request_body_json condition: #{inspect(error)}"
      )

      :no_match
  end

  defp evaluate_condition(%{"type" => "request_body_xml"} = condition, request) do
    operator = Map.get(condition, "operator", "xpath")
    xpath = Map.get(condition, "xpath", "//root")
    # Normalize empty string to nil for existence checks
    expected_value =
      case Map.get(condition, "expected_value") do
        "" -> nil
        val -> val
      end

    # Get request body as string
    body = get_request_body_as_string(request)

    Logger.debug("[TestMatcher] Request body XML condition:")
    Logger.debug("  XPath: #{xpath}")

    Logger.debug(
      "  Expected: #{inspect(expected_value)} (existence check: #{expected_value == nil})"
    )

    case parse_xml_body(body) do
      {:ok, xml_doc} ->
        case evaluate_xpath(xml_doc, xpath, expected_value, operator) do
          {:match, details} ->
            {:match, %{request_body_xml: details}}

          :no_match ->
            :no_match
        end

      {:error, reason} ->
        Logger.warning("[TestMatcher] Failed to parse XML body: #{reason}")
        :no_match
    end
  rescue
    error ->
      Logger.error("[TestMatcher] Error evaluating request_body_xml condition: #{inspect(error)}")
      :no_match
  end

  defp evaluate_condition(condition, _request) do
    Logger.debug("Unknown condition type: #{inspect(condition)}")
    # Unknown conditions don't match
    :no_match
  end

  defp build_request_url(request) do
    scheme = request[:scheme] || "http"
    host = request[:host] || HttpUtils.get_host_from_request(request)
    # For HTTP requests, path might be in :uri field, not :path
    path = extract_path_from_request(request)
    query_string = request[:query_string] || ""
    port = request[:port]

    base_url = build_url_with_port(scheme, host, port, path)
    if query_string != "", do: "#{base_url}?#{query_string}", else: base_url
  end

  # Extract path from request, handling both :path and :uri fields
  defp extract_path_from_request(request) do
    cond do
      # Prefer explicit :path field
      path = request[:path] ->
        path

      # Fall back to :uri field (used by HTTP/1.1 requests)
      uri = request[:uri] ->
        extract_path_from_uri(uri)

      true ->
        "/"
    end
  end

  # Extract path from various URI formats
  defp extract_path_from_uri({:abs_path, path}), do: path
  defp extract_path_from_uri({:absoluteURI, _scheme, _host, _port, path}), do: path

  defp extract_path_from_uri(uri) when is_binary(uri) do
    # Check if it's a full URL or just a path
    if String.starts_with?(uri, "/") do
      uri
    else
      case URI.parse(uri) do
        %URI{path: path} when is_binary(path) -> path
        _ -> "/"
      end
    end
  end

  defp extract_path_from_uri(_), do: "/"

  defp build_url_with_port(scheme, host, port, path) when port in [nil, 80] and scheme == "http",
    do: "#{scheme}://#{host}#{path}"

  defp build_url_with_port(scheme, host, port, path)
       when port in [nil, 443] and scheme == "https", do: "#{scheme}://#{host}#{path}"

  defp build_url_with_port(scheme, host, nil, path), do: "#{scheme}://#{host}#{path}"
  defp build_url_with_port(scheme, host, port, path), do: "#{scheme}://#{host}:#{port}#{path}"

  defp apply_url_operator_normalization("equals_without_query", request, pattern) do
    {strip_query_params(request), strip_query_params(pattern)}
  end

  defp apply_url_operator_normalization(_operator, request, pattern), do: {request, pattern}

  defp normalize_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: nil} -> url
      uri -> build_normalized_url(uri)
    end
  end

  defp normalize_url(url), do: url

  defp build_normalized_url(%URI{
         scheme: scheme,
         host: host,
         port: port,
         path: path,
         query: query
       }) do
    normalized_path = path || "/"
    base = build_url_base(scheme, host, port)
    if query, do: "#{base}#{normalized_path}?#{query}", else: "#{base}#{normalized_path}"
  end

  defp build_url_base("https", host, 443), do: "https://#{host}"
  defp build_url_base("http", host, 80), do: "http://#{host}"
  defp build_url_base(scheme, host, nil), do: "#{scheme}://#{host}"
  defp build_url_base(scheme, host, port), do: "#{scheme}://#{host}:#{port}"

  defp strip_query_params(url) when is_binary(url) do
    # Remove query string from URL
    case String.split(url, "?", parts: 2) do
      [base, _query] -> base
      [base] -> base
    end
  end

  defp strip_query_params(url), do: url

  defp match_pattern?(value, pattern, operator) do
    case operator do
      "equals" ->
        value == pattern

      "equals_without_query" ->
        # Query params already stripped before calling this function
        value == pattern

      "starts_with" ->
        String.starts_with?(value, pattern)

      "contains" ->
        String.contains?(value, pattern)

      "regex" ->
        case compile_regex(pattern) do
          {:ok, regex} -> Regex.match?(regex, value)
          {:error, _} -> false
        end

      "wildcard" ->
        match_wildcard?(value, pattern)

      _ ->
        # Default to equals
        value == pattern
    end
  end

  defp match_wildcard?(value, pattern) do
    # Convert wildcard pattern to regex
    regex_pattern =
      pattern
      # Escape special chars
      |> String.replace(~r/([.+?^${}()|[\]\\])/, "\\\\\\1")
      # Convert * to .*
      |> String.replace("*", ".*")

    regex_pattern = "^#{regex_pattern}$"

    # Use cached regex compilation
    RegexCache.match_case_insensitive?(regex_pattern, value)
  end

  # Helper function for IP address pattern matching
  defp match_ip_pattern?(ip, pattern, operator) do
    case operator do
      "equals" ->
        ip == pattern

      "starts_with" ->
        String.starts_with?(ip, pattern)

      "contains" ->
        String.contains?(ip, pattern)

      "regex" ->
        case compile_regex(pattern) do
          {:ok, regex} -> Regex.match?(regex, ip)
          {:error, _} -> false
        end

      "wildcard" ->
        match_wildcard?(ip, pattern)

      "in_list" ->
        # Pattern is a comma-separated list of IPs
        pattern
        |> String.split(",")
        |> Enum.map(&String.trim/1)
        |> Enum.member?(ip)

      _ ->
        # Default to equals
        ip == pattern
    end
  end

  defp compile_regex(pattern) do
    # Delegate to centralized regex cache
    RegexCache.compile(pattern)
  end

  defp normalize_headers(headers) do
    HttpUtils.normalize_headers(headers)
  end

  # Helper function to get boolean field value from request
  defp get_boolean_field("ssl", request) do
    # Check if request is over HTTPS/SSL
    scheme = request[:scheme] || "http"
    String.downcase(to_string(scheme)) == "https"
  end

  defp get_boolean_field("has_request_body", request) do
    # Check if request has a body
    body = request[:body] || request[:request_body]
    body != nil and body != ""
  end

  defp get_boolean_field("has_query_params", request) do
    # Check if request has query parameters
    query_string = request[:query_string] || ""
    query_string != nil and query_string != ""
  end

  defp get_boolean_field(_field, _request) do
    # Unknown field defaults to false
    false
  end

  # Helper function to parse boolean value
  defp parse_boolean(true), do: true
  defp parse_boolean(false), do: false
  defp parse_boolean("true"), do: true
  defp parse_boolean("false"), do: false
  defp parse_boolean(1), do: true
  defp parse_boolean(0), do: false
  defp parse_boolean("1"), do: true
  defp parse_boolean("0"), do: false
  defp parse_boolean(_), do: false

  @doc """
  Initializes the ETS cache for compiled patterns.
  Should be called on application startup.
  """
  def init_cache do
    # Create ETS table if it doesn't exist
    case :ets.info(:test_pattern_cache) do
      :undefined ->
        :ets.new(:test_pattern_cache, [:set, :public, :named_table])
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Clears the pattern cache.
  """
  def clear_cache do
    case :ets.info(:test_pattern_cache) do
      :undefined ->
        :ok

      _ ->
        :ets.delete_all_objects(:test_pattern_cache)
        :ok
    end
  end

  # Body condition helpers

  defp get_request_body_as_string(request) do
    cond do
      # Check for body key (standard)
      Map.has_key?(request, :body) && request.body != nil ->
        ensure_string(request.body)

      # Check for request_body key (alternative)
      Map.has_key?(request, :request_body) && request.request_body != nil ->
        ensure_string(request.request_body)

      # No body found
      true ->
        ""
    end
  end

  defp ensure_string(body) when is_binary(body), do: body
  defp ensure_string(body) when is_list(body), do: IO.iodata_to_binary(body)
  defp ensure_string(_body), do: ""

  defp match_body_text?(body, expected, operator) do
    case operator do
      "equals" ->
        body == expected

      "contains" ->
        String.contains?(body, expected)

      "regex" ->
        case compile_regex(expected) do
          {:ok, regex} -> Regex.match?(regex, body)
          {:error, _} -> false
        end

      _ ->
        # Default to contains
        String.contains?(body, expected)
    end
  end

  defp parse_json_body(body) when body == "" or body == nil do
    {:error, "Empty body"}
  end

  defp parse_json_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, data} -> {:ok, data}
      {:error, error} -> {:error, "JSON parse error: #{inspect(error)}"}
    end
  end

  defp parse_json_body(_body) do
    {:error, "Invalid body type"}
  end

  defp evaluate_json_path(json_data, json_path, expected_value, operator) do
    case Warpath.query(json_data, json_path) do
      {:ok, nil} ->
        Logger.debug("[TestMatcher] JSON path returned no results")
        :no_match

      {:ok, actual_value} ->
        Logger.debug("[TestMatcher] JSON path result: #{inspect(actual_value)}")

        # Check if result matches the expected value
        matched =
          case operator do
            "json_path" when expected_value == nil ->
              # Just check that path exists and has a non-nil value
              actual_value != nil

            "json_path" ->
              # Check if value matches expected value
              # Handle both single values and arrays
              if is_list(actual_value) do
                Enum.any?(actual_value, fn item ->
                  match_json_value?(item, expected_value)
                end)
              else
                match_json_value?(actual_value, expected_value)
              end

            _ ->
              false
          end

        if matched do
          {:match,
           %{
             json_path: json_path,
             expected: expected_value,
             actual: actual_value,
             operator: operator
           }}
        else
          :no_match
        end

      {:error, error} ->
        Logger.warning("[TestMatcher] JSON path query failed: #{inspect(error)}")
        :no_match
    end
  end

  defp match_json_value?(actual, expected) when actual == expected, do: true

  defp match_json_value?(actual, expected)
       when (is_map(actual) or is_list(actual)) and is_binary(expected) do
    if String.starts_with?(expected, ["{", "["]) do
      match_json_structure(actual, expected)
    else
      serialize_json_value(actual) == expected
    end
  end

  defp match_json_value?(actual, expected) when is_binary(actual) and is_binary(expected) do
    String.downcase(actual) == String.downcase(expected)
  end

  defp match_json_value?(actual, expected) when is_number(actual) or is_number(expected) do
    to_string(actual) == to_string(expected)
  end

  defp match_json_value?(actual, expected), do: actual == expected

  defp match_json_structure(actual, expected) do
    case Jason.decode(expected) do
      {:ok, expected_structure} -> actual == expected_structure
      {:error, _} -> serialize_json_value(actual) == expected
    end
  end

  # Serialize a JSON value (map or list) to a JSON string
  defp serialize_json_value(value) when is_map(value) or is_list(value) do
    case Jason.encode(value) do
      {:ok, json_string} -> json_string
      {:error, _} -> inspect(value)
    end
  end

  defp serialize_json_value(value), do: to_string(value)

  # XML/XPath helpers

  defp parse_xml_body(body) when body == "" or body == nil do
    {:error, "Empty body"}
  end

  defp parse_xml_body(body) when is_binary(body) do
    # SweetXml.parse can throw or exit on invalid XML
    import SweetXml, only: [parse: 1]
    doc = parse(body)
    {:ok, doc}
  rescue
    error ->
      {:error, "XML parse error: #{inspect(error)}"}
  catch
    :exit, reason ->
      {:error, "XML parse error: #{inspect(reason)}"}

    :throw, reason ->
      {:error, "XML parse error: #{inspect(reason)}"}
  end

  defp parse_xml_body(_body) do
    {:error, "Invalid body type"}
  end

  defp evaluate_xpath(xml_doc, xpath, expected_value, operator) do
    xpath_charlist =
      xpath
      |> ReactiveProxy.XPathUtils.normalize_namespace_wildcards()
      |> String.to_charlist()

    raw_result = :xmerl_xpath.string(xpath_charlist, xml_doc)

    Logger.debug("[TestMatcher] Raw XPath result: #{inspect(raw_result)}")

    # For existence checks (no expected value), just check if XPath returned anything
    # For value checks, determine if we need to compare serialized XML or text values
    {matched, actual_value} =
      case expected_value do
        nil ->
          # Existence check - element exists if XPath returned any nodes
          element_exists = raw_result != []
          Logger.debug("[TestMatcher] XPath existence check: #{element_exists}")
          {element_exists, "exists"}

        expected when is_binary(expected) ->
          # Value check - determine comparison method based on expected value
          # If expected value looks like XML, serialize and compare XML
          # Otherwise extract text and compare text values
          is_xml_comparison = String.starts_with?(expected, ["<?xml", "<"])

          if is_xml_comparison do
            Logger.debug("[TestMatcher] XPath XML comparison mode")

            # Serialize matched elements and compare
            serialized_results =
              raw_result
              |> Enum.map(&serialize_xml_element/1)
              |> Enum.reject(&is_nil/1)

            Logger.debug("[TestMatcher] Serialized #{length(serialized_results)} elements")

            is_match =
              Enum.any?(serialized_results, fn serialized ->
                match_xml_value?(serialized, expected)
              end)

            {is_match, List.first(serialized_results)}
          else
            # Text comparison mode
            normalized_result =
              raw_result
              |> Enum.map(&extract_xml_node_value/1)
              |> Enum.reject(&(&1 == nil || &1 == ""))

            Logger.debug("[TestMatcher] XPath extracted values: #{inspect(normalized_result)}")

            is_match =
              case normalized_result do
                [] ->
                  false

                results ->
                  Enum.any?(results, fn actual ->
                    match_xml_value?(actual, expected)
                  end)
              end

            {is_match, normalized_result}
          end
      end

    if matched do
      {:match,
       %{
         xpath: xpath,
         expected: expected_value,
         actual: actual_value,
         operator: operator
       }}
    else
      :no_match
    end
  rescue
    error ->
      Logger.warning("[TestMatcher] XPath evaluation failed: #{inspect(error)}")
      :no_match
  catch
    :exit, error ->
      Logger.warning("[TestMatcher] XPath evaluation failed: #{inspect(error)}")
      :no_match
  end

  # Extract value from different XML node types returned by :xmerl_xpath
  defp extract_xml_node_value({:xmlElement, _, _, _, _, _, _, _, text_nodes, _, _, _}) do
    # Element with text content - extract all text nodes
    text_nodes
    |> Enum.filter(fn
      {:xmlText, _, _, _, _, _} -> true
      _ -> false
    end)
    |> Enum.map_join("", fn {:xmlText, _, _, _, value, _} ->
      if is_list(value), do: List.to_string(value), else: ""
    end)
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp extract_xml_node_value({:xmlAttribute, _, _, _, _, _, _, _, value, _})
       when is_list(value) do
    # Attribute value
    List.to_string(value)
  end

  defp extract_xml_node_value({:xmlText, _, _, _, value, _}) when is_list(value) do
    # Text node
    List.to_string(value)
  end

  defp extract_xml_node_value(_), do: nil

  # Serialize an XML element to a string for comparison
  defp serialize_xml_element({:xmlElement, _, _, _, _, _, _, _, _, _, _, _} = element) do
    [element]
    |> :xmerl.export_simple(:xmerl_xml)
    |> IO.iodata_to_binary()
  rescue
    _error -> nil
  end

  defp serialize_xml_element(_), do: nil

  defp match_xml_value?(actual, expected) do
    # Similar to JSON value matching
    cond do
      # Exact match
      actual == expected ->
        true

      # String comparison (case-insensitive if both strings)
      is_binary(actual) && is_binary(expected) ->
        String.downcase(String.trim(actual)) == String.downcase(String.trim(expected))

      # Numeric comparison
      is_number(actual) || is_number(expected) ->
        to_string(actual) == to_string(expected)

      # Default to strict equality
      true ->
        actual == expected
    end
  end
end
