defmodule ReactiveProxy.Testing.AutoMockCreator do
  @moduledoc """
  Automatically creates or updates mock tests from proxied exchanges.

  Triggered by special request headers:
  - `REACTIVE-PROXY-TEST-CREATE=true` + `REACTIVE-PROXY-TEST-ID=<id>` — creates a new mock
  - `REACTIVE-PROXY-TEST-UPDATE=true` + `REACTIVE-PROXY-TEST-ID=<id>` — updates existing mock
  - `REACTIVE-PROXY-TEST-CREATE-FILTER=<regex>` — only create mocks for URLs matching the regex

  Both modes forward the request to upstream normally and use the real response
  to populate the mock test data.

  ## Idempotent CREATE

  CREATE is idempotent: if the request already matches an existing mock (using the
  full test matching logic including all conditions), it is skipped. This means you
  can re-run a CREATE session to add new endpoints without duplicating existing ones.
  """

  require Logger
  require Ash.Query

  alias ReactiveProxy.Proxy.HeaderUtils
  alias ReactiveProxy.RegexCache
  alias ReactiveProxy.SystemActor
  alias ReactiveProxy.Testing.ExchangeSnapshot
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestMatcher

  @doc """
  Creates a mock and/or spy test from a completed exchange.

  Options:
  - `types` — list of types to create, e.g. `[:mock]`, `[:spy]`, `[:mock, :spy]` (default: `[:mock]`)
  - `include_url` — regex; only create if the exchange URL matches
  - `exclude_url` — regex; skip creation for URLs matching this (wins over include)
  - `spy_url` — regex; URLs matching this become spies (when types includes :spy)
  - `mock_url` — regex; URLs matching this become mocks (when types includes :mock)
  - `request_data` — original request map for duplicate detection via TestMatcher
  - `delay` — `:real` to mirror the exchange's upstream response time, or a
    non-negative integer (ms) for an explicit delay; defaults to `0`

  When both `spy_url` and `mock_url` are set:
  - URL matches `mock_url` → mock
  - URL matches `spy_url` → spy
  - URL matches neither → mock (default)
  - URL matches both → mock wins

  Idempotent: skips creation if the request already matches an existing test.
  """
  def create_test(exchange_id, test_id, tenant_id, opts \\ []) do
    actor = SystemActor.new()

    case Ash.get(ReactiveProxy.Proxy.HttpExchange, exchange_id,
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, exchange} when not is_nil(exchange) ->
        result = do_create_test(exchange, exchange_id, test_id, tenant_id, actor, opts)

        # Invalidate caches after creation so subsequent requests see the new mock
        case result do
          {:ok, _} ->
            TestMatcher.invalidate_host_no_match_cache(tenant_id)
            TestMatcher.invalidate_test_list_cache(tenant_id)

          _ ->
            :ok
        end

        result

      {:ok, nil} ->
        Logger.error("[AutoMockCreator] Exchange #{exchange_id} not found")
        {:error, :exchange_not_found}

      {:error, error} ->
        Logger.error("[AutoMockCreator] Failed to fetch exchange: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Same contract as `create_test/4`, but accepts the in-memory exchange
  view (a map shaped like `Ash.get(HttpExchange, _, ...)` would
  return) instead of an `exchange_id` — produced by
  `HttpExchangeRecorder.build_and_record_async/4` and threaded
  through `Recording.emit/2`.

  Used by the streaming H1 pool's `maybe_trigger_auto_mock/4` so the
  caller doesn't need to poll the DB waiting for the async commit to
  land. The exchange view carries every field the downstream
  `create_test_from_exchange/*` helpers read (method, url, headers,
  bodies, storage metadata, response_time_us, ...) — see
  `HttpExchangeRecorder.build_exchange_from_attrs/3`.
  """
  def create_test_from_view(exchange_view, test_id, tenant_id, opts \\ [])
      when is_map(exchange_view) do
    actor = SystemActor.new()
    exchange_id = Map.get(exchange_view, :id)

    result = do_create_test(exchange_view, exchange_id, test_id, tenant_id, actor, opts)

    case result do
      {:ok, _} ->
        TestMatcher.invalidate_host_no_match_cache(tenant_id)
        TestMatcher.invalidate_test_list_cache(tenant_id)

      _ ->
        :ok
    end

    result
  end

  defp do_create_test(exchange, exchange_id, test_id, tenant_id, actor, opts) do
    include_url = Keyword.get(opts, :include_url)
    exclude_url = Keyword.get(opts, :exclude_url)
    request_data = Keyword.get(opts, :request_data)
    labels = Keyword.get(opts, :labels, %{})
    types = Keyword.get(opts, :types, [:mock])
    spy_url = Keyword.get(opts, :spy_url)
    mock_url = Keyword.get(opts, :mock_url)
    delay = Keyword.get(opts, :delay)

    test_type = determine_test_type(exchange.url, types, spy_url, mock_url)

    cond do
      exclude_url != nil and url_matches_regex?(exchange.url, exclude_url) ->
        Logger.debug(
          "[AutoMockCreator] Skipping - URL #{exchange.url} matches exclude pattern #{exclude_url}"
        )

        {:skipped, :excluded}

      include_url != nil and not url_matches_regex?(exchange.url, include_url) ->
        Logger.debug(
          "[AutoMockCreator] Skipping - URL #{exchange.url} does not match include pattern #{include_url}"
        )

        {:skipped, :not_included}

      request_data != nil and
          test_of_type_already_exists?(request_data, tenant_id, test_type) ->
        Logger.info(
          "[AutoMockCreator] Skipping - #{test_type} already exists for #{exchange.method} #{exchange.url}"
        )

        {:skipped, :already_exists}

      true ->
        Logger.info(
          "[AutoMockCreator] Creating #{test_type} from exchange #{exchange_id} with test_id=#{test_id}"
        )

        case test_type do
          :mock -> create_mock_from_exchange(exchange, test_id, tenant_id, actor, labels, delay)
          :spy -> create_spy_from_exchange(exchange, test_id, tenant_id, actor, labels, delay)
        end
    end
  end

  # Resolves the :delay opt against an exchange to a concrete response_delay_ms value.
  # `nil` (header absent) → 0 (default).
  # `:real` → observed upstream response time, converted µs → ms.
  # integer → that value, clamped to >= 0.
  defp resolve_response_delay_ms(nil, _exchange), do: 0

  defp resolve_response_delay_ms(:real, exchange) do
    case exchange.response_time_us do
      us when is_integer(us) and us >= 0 -> div(us, 1000)
      _ -> 0
    end
  end

  defp resolve_response_delay_ms(ms, _exchange) when is_integer(ms) and ms >= 0, do: ms
  defp resolve_response_delay_ms(_, _exchange), do: 0

  @doc """
  Creates a mock test from a completed exchange. Delegates to create_test with type: :mock.
  Kept for backward compatibility.
  """
  def create_mock(exchange_id, test_id, tenant_id, opts \\ []) do
    create_test(exchange_id, test_id, tenant_id, Keyword.put_new(opts, :types, [:mock]))
  end

  @doc """
  Deletes all tests with the given REACTIVE-PROXY-TEST-ID condition.

  Options:
  - `types` — list of types to delete, e.g. `[:mock]`, `[:spy]`, `[:mock, :spy]` (default: all types)
  """
  def delete_mocks(test_id, tenant_id, types \\ nil) do
    type_desc = if types, do: " (types: #{inspect(types)})", else: ""
    Logger.info("[AutoMockCreator] Deleting tests with test_id=#{test_id}#{type_desc}")

    actor = SystemActor.new()

    query =
      Test
      |> Ash.Query.select([:id, :type, :conditions])
      |> Ash.Query.filter(
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_each(?) c WHERE c.value->>'type' = 'header' AND upper(c.value->>'field') = 'REACTIVE-PROXY-TEST-ID' AND c.value->>'value' = ?)",
          conditions,
          ^test_id
        )
      )

    query =
      if types do
        Ash.Query.filter(query, type in ^types)
      else
        query
      end

    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, matching} ->
        deleted =
          Enum.count(matching, fn test ->
            case Ash.destroy(test, actor: actor, tenant: tenant_id) do
              :ok ->
                true

              {:error, error} ->
                Logger.error(
                  "[AutoMockCreator] Failed to delete test #{test.id}: #{inspect(error)}"
                )

                false
            end
          end)

        Logger.info("[AutoMockCreator] Deleted #{deleted} tests with test_id=#{test_id}")
        TestMatcher.invalidate_host_no_match_cache(tenant_id)
        TestMatcher.invalidate_test_list_cache(tenant_id)
        {:ok, deleted}

      {:error, error} ->
        Logger.error("[AutoMockCreator] Failed to load tests for deletion: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Updates an existing mock or spy test with fresh response data from a completed exchange.

  Finds the test by matching the REACTIVE-PROXY-TEST-ID condition value,
  then updates its response data.

  Options:
  - `types` — list of types to update, e.g. `[:mock]`, `[:spy]`, `[:mock, :spy]` (default: all types)
  - `delay` — `:real` to mirror the exchange's upstream response time, or a
    non-negative integer (ms) for an explicit delay; when omitted the mock is
    updated with no delay (`response_delay_ms` set to `0`)
  """
  def update_mock(exchange_id, test_id, tenant_id, opts \\ []) do
    Logger.info(
      "[AutoMockCreator] Updating test with test_id=#{test_id} from exchange #{exchange_id}"
    )

    actor = SystemActor.new()

    case Ash.get(ReactiveProxy.Proxy.HttpExchange, exchange_id,
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, exchange} when not is_nil(exchange) ->
        do_update_mock_from_exchange(exchange, exchange_id, test_id, tenant_id, actor, opts)

      {:ok, nil} ->
        Logger.error("[AutoMockCreator] Exchange #{exchange_id} not found for update")
        {:error, :exchange_not_found}

      {:error, error} ->
        Logger.error("[AutoMockCreator] Failed to fetch exchange for update: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Same contract as `update_mock/4`, but accepts the in-memory
  exchange view directly — see `create_test_from_view/4` for the
  rationale. Threaded from `Recording.emit/2` so the streaming H1
  pool's `maybe_trigger_auto_mock/4` doesn't need to poll the DB.
  """
  def update_mock_from_view(exchange_view, test_id, tenant_id, opts \\ [])
      when is_map(exchange_view) do
    exchange_id = Map.get(exchange_view, :id)

    Logger.info(
      "[AutoMockCreator] Updating test with test_id=#{test_id} from in-memory exchange #{exchange_id}"
    )

    actor = SystemActor.new()
    do_update_mock_from_exchange(exchange_view, exchange_id, test_id, tenant_id, actor, opts)
  end

  defp do_update_mock_from_exchange(exchange, exchange_id, test_id, tenant_id, actor, opts) do
    labels = Keyword.get(opts, :labels, %{})
    types = Keyword.get(opts, :types)
    delay = Keyword.get(opts, :delay)

    tests = find_all_tests_by_test_id(test_id, tenant_id)

    tests =
      if types do
        Enum.filter(tests, fn t -> t.type in types end)
      else
        tests
      end

    case tests do
      [] ->
        Logger.warning(
          "[AutoMockCreator] No matching test found for test_id=#{test_id}, skipping update"
        )

        {:error, :not_found}

      tests ->
        request_data = Keyword.get(opts, :request_data)
        matched_test = find_matching_test_for_update(request_data, tests, tenant_id)

        results =
          Enum.map(matched_test, fn test ->
            apply_exchange_update(
              test,
              exchange,
              exchange_id,
              tenant_id,
              actor,
              labels,
              test_id,
              delay
            )
          end)

        Enum.find(results, List.first(results), fn
          {:ok, _} -> true
          _ -> false
        end)
    end
  end

  # Determines whether a URL should become a mock or spy based on URL filters and types.
  #
  # Priority: mock_url match wins over spy_url match.
  # If neither filter matches, defaults to mock.
  # If types only contains one type, that type is always used (filters ignored).
  defp determine_test_type(_url, [:mock], _spy_url, _mock_url), do: :mock
  defp determine_test_type(_url, [:spy], _spy_url, _mock_url), do: :spy

  defp determine_test_type(url, types, spy_url, mock_url) do
    mock_match = mock_url != nil and url_matches_regex?(url, mock_url)
    spy_match = spy_url != nil and url_matches_regex?(url, spy_url)

    cond do
      mock_match -> :mock
      spy_match -> :spy
      :mock in types -> :mock
      :spy in types -> :spy
      true -> :mock
    end
  end

  defp create_spy_from_exchange(exchange, test_id, tenant_id, actor, labels, delay) do
    assertions = build_default_spy_assertions(exchange)

    create_test_from_exchange(
      :spy,
      exchange,
      test_id,
      tenant_id,
      actor,
      labels,
      assertions,
      delay
    )
  end

  defp build_default_spy_assertions(exchange) do
    status_assertion = %{
      "id" => "auto-status-code",
      "type" => "status_code",
      "operator" => "equals",
      "value" => to_string(exchange.status_code || 200),
      "enabled" => true,
      "description" => "Auto-generated: status code matches observed response"
    }

    assertions = [status_assertion]

    assertions =
      if exchange.response_text_body && exchange.response_text_body != "" do
        body_assertion = %{
          "id" => "auto-response-body",
          "type" => "response_body",
          "operator" => "equals",
          "value" => exchange.response_text_body,
          "normalize_json" => true,
          "enabled" => true,
          "description" => "Auto-generated: body matches observed response"
        }

        assertions ++ [body_assertion]
      else
        assertions
      end

    %{
      "enabled" => true,
      "combinator" => "and",
      "not" => false,
      "groups" => [],
      "assertions" => assertions
    }
  end

  # Updates assertion values in-place to match the latest exchange response.
  # Keeps the same assertion structure (no adding/removing), only updates values.
  defp update_spy_assertion_values(assertions_structure, exchange) do
    updated_assertions =
      (assertions_structure["assertions"] || [])
      |> Enum.map(fn assertion ->
        case assertion["type"] do
          "status_code" ->
            Map.put(assertion, "value", to_string(exchange.status_code || 200))

          "response_body" ->
            Map.put(assertion, "value", exchange.response_text_body || "")

          _ ->
            assertion
        end
      end)

    updated_groups =
      (assertions_structure["groups"] || [])
      |> Enum.map(&update_spy_assertion_values(&1, exchange))

    assertions_structure
    |> Map.put("assertions", updated_assertions)
    |> Map.put("groups", updated_groups)
  end

  # Check if a test of the given type already exists for this request.
  # Type-aware: a mock existing won't block spy creation and vice versa.
  # Caches are invalidated once in create_test before this is called.
  defp test_of_type_already_exists?(request_data, tenant_id, test_type) do
    test_id = get_test_id_from_request(request_data)

    if test_id do
      # A single test_id can group MANY tests of the same type — e.g. one mock
      # per upstream endpoint in a call flow (a primary request plus the
      # downstream sub-calls it triggers, all tagged with the same
      # REACTIVE-PROXY-TEST-ID). A duplicate therefore exists only when an
      # existing test of this id+type actually MATCHES this request's
      # URL/method/body — NOT merely when ANY test with this id exists.
      # (Keying on id alone made only the first sub-call create a mock and
      # skipped all the rest.) Loading by id straight from the DB avoids the
      # compiled-matcher cache being stale for tests created earlier in the
      # same flow.
      test_id
      |> find_all_tests_by_test_id(tenant_id)
      |> Enum.filter(&(&1.type == test_type))
      |> Enum.any?(&TestMatcher.matches?(&1, request_data))
    else
      # No test_id header — fall back to full pattern matching.
      case TestMatcher.find_matching_test(request_data, tenant_id) do
        {:ok, test, _match_info} -> test.type == test_type
        _ -> false
      end
    end
  end

  defp get_test_id_from_request(request_data) do
    headers = request_data[:headers] || %{}
    normalized = Map.new(headers, fn {k, v} -> {String.upcase(to_string(k)), v} end)
    Map.get(normalized, "REACTIVE-PROXY-TEST-ID")
  end

  defp find_all_tests_by_test_id(test_id, tenant_id) do
    actor = SystemActor.new()

    # Load full records (no restrictive `select`): the matched tests are fed
    # straight into `Ash.update/3`, whose `:update` change reads
    # `response_text_body` — a restricted select leaves it `%Ash.NotLoaded{}`
    # and the change crashes (`byte_size(NotLoaded)`).
    query =
      Test
      |> Ash.Query.filter(
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_each(?) c WHERE c.value->>'type' = 'header' AND upper(c.value->>'field') = 'REACTIVE-PROXY-TEST-ID' AND c.value->>'value' = ?)",
          conditions,
          ^test_id
        )
      )

    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, tests} ->
        tests

      {:error, error} ->
        Logger.error(
          "[AutoMockCreator] Failed to read tests for test_id=#{test_id}: #{inspect(error)}"
        )

        []
    end
  end

  # Find the specific test that matches this request using TestMatcher's
  # condition evaluation. Returns a list with the single matched test,
  # or all tests as fallback if request_data is unavailable.
  # A single test-id-matched candidate is unambiguous — update it directly.
  # `find_all_tests_by_test_id/2` already matched on the REACTIVE-PROXY-TEST-ID
  # header condition, so re-running the full `TestMatcher.find_matching_test/2`
  # here is both redundant and fragile (compiled-rule/mock cache misses make it
  # intermittently return `[]`, silently dropping the update).
  defp find_matching_test_for_update(_request_data, [single_test], _tenant_id),
    do: [single_test]

  defp find_matching_test_for_update(nil, _tests, _tenant_id) do
    Logger.warning("[AutoMockCreator] No request_data for update, skipping")
    []
  end

  defp find_matching_test_for_update(request_data, tests, tenant_id) do
    case TestMatcher.find_matching_test(request_data, tenant_id) do
      {:ok, matched_test, _match_info} ->
        matched_id = if is_map(matched_test), do: Map.get(matched_test, :id), else: nil

        case Enum.find(tests, fn t -> t.id == matched_id end) do
          nil ->
            Logger.warning(
              "[AutoMockCreator] Matched test #{inspect(matched_id)} not in candidate list, skipping update"
            )

            []

          test ->
            [test]
        end

      other ->
        Logger.warning(
          "[AutoMockCreator] No matching test found: #{inspect(other)}, skipping update"
        )

        []
    end
  end

  defp url_matches_regex?(url, filter) do
    case RegexCache.compile(filter) do
      {:ok, regex} ->
        Regex.match?(regex, url || "")

      {:error, reason} ->
        Logger.error(
          "[AutoMockCreator] Invalid filter regex #{inspect(filter)}: #{inspect(reason)}"
        )

        # Invalid regex should not match - treat as no match
        false
    end
  end

  defp apply_exchange_update(
         test,
         exchange,
         exchange_id,
         tenant_id,
         actor,
         labels,
         test_id,
         delay
       ) do
    updates = build_update_map(test, exchange, labels, test_id, delay)

    case Ash.update(test, updates, actor: actor, tenant: tenant_id) do
      {:ok, updated_test} ->
        Logger.info(
          "[AutoMockCreator] Updated mock #{updated_test.id} from exchange #{exchange_id}"
        )

        {:ok, updated_test}

      {:error, error} ->
        Logger.error("[AutoMockCreator] Failed to update mock: #{inspect(error)}")
        {:error, error}
    end
  end

  defp build_update_map(test, exchange, labels, test_id, delay) do
    conditions = maybe_add_seq_condition(test.conditions || %{}, exchange.request_headers)

    uri = URI.parse(exchange.url || "/")
    seq_value = get_header_case_insensitive(exchange.request_headers, "reactive-proxy-test-seq")

    auto_labels =
      %{
        "host" => uri.host,
        "method" => exchange.method,
        "test-id" => test_id,
        "test-seq" => seq_value
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)

    merged_labels = Map.merge(test.labels || %{}, Map.merge(auto_labels, labels))

    assertion_updates =
      if test.type == :spy and test.assertions != nil and test.assertions != %{} do
        %{assertions: update_spy_assertion_values(test.assertions, exchange)}
      else
        %{}
      end

    # No delay asked for means no delay: an UPDATE without
    # REACTIVE-PROXY-TEST-DELAY refreshes the mock to answer immediately
    # rather than silently keeping whatever delay it carried before.
    delay_updates = %{response_delay_ms: resolve_response_delay_ms(delay, exchange)}

    build_response_updates(exchange, conditions, merged_labels)
    |> Map.merge(assertion_updates)
    |> Map.merge(delay_updates)
  end

  defp build_response_updates(exchange, conditions, labels) do
    %{
      conditions: conditions,
      labels: labels,
      status_code: exchange.status_code,
      response_headers: mock_response_headers(exchange),
      response_text_body: exchange.response_text_body,
      response_binary_body: exchange.response_binary_body,
      response_body_file_path: exchange.response_body_file_path,
      response_content_type: exchange.response_content_type,
      response_body_size: exchange.response_body_size,
      response_storage_type: exchange.response_storage_type,
      response_is_truncated: exchange.response_is_truncated,
      response_time_us: exchange.response_time_us,
      last_updated_from_exchange_id: exchange.id,
      source_exchange_snapshot: ExchangeSnapshot.build_snapshot(exchange),
      source_exchange_snapshot_at: DateTime.utc_now()
    }
  end

  defp create_mock_from_exchange(exchange, test_id, tenant_id, actor, labels, delay) do
    if is_nil(exchange.status_code) do
      Logger.error("[AutoMockCreator] Exchange #{exchange.id} has no response")
      {:error, :no_response}
    else
      do_create_mock_from_exchange(exchange, test_id, tenant_id, actor, labels, delay)
    end
  end

  defp do_create_mock_from_exchange(exchange, test_id, tenant_id, actor, labels, delay) do
    create_test_from_exchange(
      :mock,
      exchange,
      test_id,
      tenant_id,
      actor,
      labels,
      %{},
      delay
    )
  end

  # Shared helper for creating mock or spy tests from an exchange.
  defp create_test_from_exchange(
         type,
         exchange,
         test_id,
         tenant_id,
         actor,
         labels,
         assertions,
         delay
       ) do
    url_string = exchange.url || "/"
    uri = URI.parse(url_string)

    url_without_query =
      %{uri | query: nil, fragment: nil} |> URI.to_string()

    seq_value = get_header_case_insensitive(exchange.request_headers, "reactive-proxy-test-seq")

    auto_labels =
      %{
        "host" => uri.host,
        "method" => exchange.method,
        "test-id" => test_id,
        "test-seq" => seq_value
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)

    labels = Map.merge(auto_labels, labels)

    conditions = %{
      "0" => %{
        "type" => "method",
        "operator" => "equals",
        "value" => exchange.method || "GET"
      },
      "1" => %{
        "type" => "url",
        "operator" => "equals_without_query",
        "pattern" => strip_query_string(exchange.url || "/")
      },
      "2" => %{
        "type" => "header",
        "field" => "REACTIVE-PROXY-TEST-ID",
        "operator" => "equals",
        "value" => test_id
      }
    }

    conditions =
      if seq_value do
        Map.put(conditions, "3", %{
          "type" => "header",
          "field" => "REACTIVE-PROXY-TEST-SEQ",
          "operator" => "equals",
          "value" => seq_value
        })
      else
        conditions
      end

    request_headers =
      (exchange.request_headers || %{})
      |> strip_sensitive_headers()
      |> Map.put("REACTIVE-PROXY-TEST-ID", test_id)

    filtered_response_headers = mock_response_headers(exchange)

    test_params = %{
      tenant_id: tenant_id,
      name: "#{exchange.method} #{url_without_query}",
      description: "",
      enabled: true,
      type: type,
      priority: 100,
      labels: labels,
      conditions: conditions,
      request_headers: request_headers,
      query_params: exchange.query_params,
      request_text_body: exchange.request_text_body,
      request_binary_body: exchange.request_binary_body,
      request_body_file_path: exchange.request_body_file_path,
      request_content_type: exchange.request_content_type,
      request_body_size: exchange.request_body_size,
      request_storage_type: exchange.request_storage_type,
      request_is_truncated: exchange.request_is_truncated,
      status_code: exchange.status_code,
      response_headers: filtered_response_headers,
      response_text_body: exchange.response_text_body,
      response_binary_body: exchange.response_binary_body,
      response_body_file_path: exchange.response_body_file_path,
      response_content_type: exchange.response_content_type,
      response_body_size: exchange.response_body_size,
      response_storage_type: exchange.response_storage_type,
      response_is_truncated: exchange.response_is_truncated,
      response_time_us: exchange.response_time_us,
      response_delay_ms: resolve_response_delay_ms(delay, exchange),
      assertions: assertions,
      client_ip: exchange.client_ip,
      user_agent: exchange.user_agent,
      created_from_request_id: exchange.id
    }

    # Note: no unique DB constraint on test_id — the mock_already_exists? check above
    # is a best-effort guard. Concurrent requests may create duplicates in rare cases.
    case Ash.create(Test, test_params, actor: actor, tenant: tenant_id) do
      {:ok, test} ->
        Logger.info("[AutoMockCreator] Created #{type} #{test.id} from exchange #{exchange.id}")
        TestMatcher.invalidate_host_no_match_cache(tenant_id)
        TestMatcher.invalidate_test_list_cache(tenant_id)
        {:ok, test}

      {:error, error} ->
        Logger.error("[AutoMockCreator] Failed to create #{type}: #{inspect(error)}")
        {:error, error}
    end
  end

  # Add REACTIVE-PROXY-TEST-SEQ condition if present in request but missing from conditions
  defp maybe_add_seq_condition(conditions, request_headers) do
    seq_value = get_header_case_insensitive(request_headers, "reactive-proxy-test-seq")

    has_seq_condition =
      Enum.any?(conditions, fn {_key, c} ->
        c["type"] == "header" &&
          String.upcase(c["field"] || "") == "REACTIVE-PROXY-TEST-SEQ"
      end)

    if seq_value && !has_seq_condition do
      next_key =
        conditions
        |> Map.keys()
        |> Enum.map(fn k ->
          case Integer.parse(k) do
            {num, ""} -> num
            _ -> -1
          end
        end)
        |> Enum.max(fn -> -1 end)
        |> Kernel.+(1)
        |> to_string()

      Map.put(conditions, next_key, %{
        "type" => "header",
        "field" => "REACTIVE-PROXY-TEST-SEQ",
        "operator" => "equals",
        "value" => seq_value
      })
    else
      conditions
    end
  end

  # Strip sensitive headers that shouldn't be persisted in mock definitions
  @sensitive_headers ~w(authorization cookie set-cookie x-api-key x-auth-token proxy-authorization)

  defp strip_sensitive_headers(headers) when is_map(headers) do
    Map.reject(headers, fn {k, _v} ->
      String.downcase(to_string(k)) in @sensitive_headers
    end)
  end

  defp strip_query_string(url) do
    uri = URI.parse(url)
    %{uri | query: nil, fragment: nil} |> URI.to_string()
  end

  @doc "Case-insensitive lookup of a header value from a map of headers."
  defdelegate get_header_case_insensitive(headers, name), to: HeaderUtils

  # Headers that must not appear in mock responses
  @illegal_response_headers ~w(transfer-encoding content-length)

  # Response headers to persist on a mock built from `exchange`. Beyond the
  # always-illegal headers, drop `content-encoding` when the stored body was
  # decompressed (capture-time on the streaming path, commit-time in the
  # recorder): serving the stored plaintext labeled `content-encoding: gzip`
  # would make clients that honor the header fail to decode the replay.
  # `== true` also guards against `%Ash.NotLoaded{}` from restricted selects.
  defp mock_response_headers(exchange) do
    headers = filter_illegal_headers(exchange.response_headers)

    if Map.get(exchange, :response_body_decompressed) == true do
      Map.reject(headers, fn {k, _v} ->
        String.downcase(to_string(k)) == "content-encoding"
      end)
    else
      headers
    end
  end

  defp filter_illegal_headers(nil), do: %{}

  defp filter_illegal_headers(headers) when is_map(headers) do
    Map.reject(headers, fn {k, _v} ->
      String.downcase(to_string(k)) in @illegal_response_headers
    end)
  end

  defp filter_illegal_headers(headers), do: headers
end
