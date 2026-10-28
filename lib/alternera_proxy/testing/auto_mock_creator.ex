defmodule AlterneraProxy.Testing.AutoMockCreator do
  @moduledoc """
  Automatically creates or updates mock tests from proxied exchanges.

  Triggered by special request headers:
  - `ALTERNERA-PROXY-TEST-CREATE=true` + `ALTERNERA-PROXY-TEST-ID=<id>` — creates a new mock
  - `ALTERNERA-PROXY-TEST-UPDATE=true` + `ALTERNERA-PROXY-TEST-ID=<id>` — updates existing mock
  - `ALTERNERA-PROXY-TEST-CREATE-INCLUDE-URL=<regex>` — only create mocks for URLs matching the regex
  - `ALTERNERA-PROXY-TEST-CREATE-EXCLUDE-URL=<regex>` — skip URLs matching the regex; wins over include

  Both modes forward the request to upstream normally and use the real response
  to populate the mock test data.

  ## Idempotent CREATE

  CREATE is idempotent: if the request already matches an existing mock (using the
  full test matching logic including all conditions), it is skipped. This means you
  can re-run a CREATE session to add new endpoints without duplicating existing ones.
  """

  require Logger

  # Stable id so UPDATE can find and re-baseline the assertion it created.
  @auto_request_body_assertion_id "auto-request-body-presence"
  require Ash.Query

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.HostPattern.Upgrade
  alias AlterneraProxy.Proxy.HeaderUtils
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.RegexCache
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.ExchangeSnapshot
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestFromExchange
  alias AlterneraProxy.Testing.TestIdHeader
  alias AlterneraProxy.Testing.TestMatcher

  @doc """
  Creates a mock and/or spy test from a completed exchange.

  Options:
  - `types` — list of types to create, e.g. `[:mock]`, `[:spy]`, `[:mock, :spy]` (default: `[:mock]`)
  - `include_url` — regex; only create if the exchange URL matches
  - `exclude_url` — regex; skip creation for URLs matching this (wins over include)
  - `spy_url` — regex; URLs matching this become spies (when types includes :spy)
  - `mock_url` — regex; URLs matching this become mocks (when types includes :mock)
  - `spy_seq` — comma-separated `ALTERNERA-PROXY-TEST-SEQ` values whose calls
    become spies; the token `null` (or an empty token) matches the entry
    request, which carries no seq header
  - `create_max_depth` — non-negative integer; skip creation for calls nested
    deeper than this (see `call_depth/1`)
  - `request_data` — original request map for duplicate detection via TestMatcher
  - `delay` — `:real` to mirror the exchange's upstream response time, or a
    non-negative integer (ms) for an explicit delay; defaults to `0`

  When both `spy_url` and `mock_url` are set:
  - URL matches `mock_url` → mock
  - URL matches `spy_url` → spy
  - URL matches neither → mock (default)
  - URL matches both → mock wins

  `spy_seq` narrows the spy selection further: every spy filter that is present
  must hold (AND), so `spy_url` + `spy_seq` selects only the calls that match
  both. A `mock_url` match still wins over any spy match.

  Idempotent: skips creation if the request already matches an existing test.
  """
  def create_test(exchange_id, test_id, tenant_id, opts \\ []) do
    actor = SystemActor.new()

    case Ash.get(AlterneraProxy.Proxy.HttpExchange, exchange_id,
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

  # Feature 038: both the DB path and the in-memory view path funnel through
  # here, so one gate covers them — an aborted exchange never becomes a mock.
  defp do_create_test(exchange, exchange_id, test_id, tenant_id, actor, opts) do
    if TestFromExchange.completed?(exchange) do
      do_create_deliverable_test(exchange, exchange_id, test_id, tenant_id, actor, opts)
    else
      Logger.info(
        "[AutoMockCreator] not creating a test from exchange #{exchange_id}: " <>
          TestFromExchange.not_completed_message(exchange)
      )

      {:error, :not_completed}
    end
  end

  defp do_create_deliverable_test(exchange, exchange_id, test_id, tenant_id, actor, opts) do
    include_url = Keyword.get(opts, :include_url)
    exclude_url = Keyword.get(opts, :exclude_url)
    request_data = Keyword.get(opts, :request_data)
    labels = Keyword.get(opts, :labels, %{})
    types = Keyword.get(opts, :types, [:mock])
    spy_url = Keyword.get(opts, :spy_url)
    mock_url = Keyword.get(opts, :mock_url)
    spy_seq = Keyword.get(opts, :spy_seq)
    create_max_depth = Keyword.get(opts, :create_max_depth)
    delay = Keyword.get(opts, :delay)

    call_seq = get_header_case_insensitive(exchange.request_headers, "alternera-proxy-test-seq")

    test_type = determine_test_type(exchange.url, types, spy_url, mock_url, spy_seq, call_seq)
    assert_mode = assert_request_body_mode(opts, test_type)

    gate = %{
      call_seq: call_seq,
      create_max_depth: create_max_depth,
      exclude_url: exclude_url,
      include_url: include_url,
      request_data: request_data,
      tenant_id: tenant_id,
      test_type: test_type
    }

    case creation_skip_reason(exchange, gate) do
      {:skipped, _reason} = skip ->
        skip

      nil ->
        Logger.info(
          "[AutoMockCreator] Creating #{test_type} from exchange #{exchange_id} with test_id=#{test_id}"
        )

        case test_type do
          :mock ->
            create_mock_from_exchange(
              exchange,
              test_id,
              tenant_id,
              actor,
              labels,
              delay,
              assert_mode
            )

          :spy ->
            create_spy_from_exchange(
              exchange,
              test_id,
              tenant_id,
              actor,
              labels,
              delay,
              assert_mode
            )
        end
    end
  end

  @doc """
  Why a CREATE should not capture `exchange` as a pipeline test (spec 067):
  the same depth and URL filters a mock's capture obeys
  (`ALTERNERA-PROXY-TEST-CREATE-MAX-DEPTH`, `-INCLUDE-URL`, `-EXCLUDE-URL`).
  `{:skipped, reason}`, or nil to capture. The already-saved check is the
  pipeline test's own (`PipelineTestCreator`).
  """
  @spec capture_skip_reason(map(), String.t(), map()) :: {:skipped, atom()} | nil
  def capture_skip_reason(exchange, tenant_id, opts) do
    creation_skip_reason(exchange, %{
      call_seq: get_header_case_insensitive(exchange.request_headers, "alternera-proxy-test-seq"),
      create_max_depth: Map.get(opts, :create_max_depth),
      exclude_url: Map.get(opts, :exclude_url),
      include_url: Map.get(opts, :include_url),
      request_data: nil,
      tenant_id: tenant_id,
      test_type: :pipeline
    })
  end

  # Every reason NOT to record this call, in the order the operator would expect
  # to be told about them: how deep they asked to go, then which URLs they asked
  # for, then whether the test is already there. Extracted from `do_create_test/6`
  # so the create path stays one decision plus one action.
  defp creation_skip_reason(exchange, gate) do
    case depth_verdict(gate.call_seq, gate.create_max_depth) do
      {:skipped, :invalid_max_depth} = skip ->
        Logger.warning(
          "[AutoMockCreator] Skipping - ALTERNERA-PROXY-TEST-CREATE-MAX-DEPTH " <>
            "#{inspect(gate.create_max_depth)} is not a non-negative integer; refusing to " <>
            "record #{exchange.url} rather than ignoring the limit"
        )

        skip

      {:skipped, :too_deep} = skip ->
        Logger.debug(
          "[AutoMockCreator] Skipping - #{exchange.url} is at depth " <>
            "#{call_depth(gate.call_seq)}, past the requested max of #{gate.create_max_depth}"
        )

        skip

      :ok ->
        url_skip_reason(exchange, gate)
    end
  end

  defp url_skip_reason(exchange, gate) do
    cond do
      gate.exclude_url != nil and url_matches_regex?(exchange.url, gate.exclude_url) ->
        Logger.debug(
          "[AutoMockCreator] Skipping - URL #{exchange.url} matches exclude pattern #{gate.exclude_url}"
        )

        {:skipped, :excluded}

      gate.include_url != nil and not url_matches_regex?(exchange.url, gate.include_url) ->
        Logger.debug(
          "[AutoMockCreator] Skipping - URL #{exchange.url} does not match include pattern #{gate.include_url}"
        )

        {:skipped, :not_included}

      gate.request_data != nil and
          test_of_type_already_exists?(gate.request_data, gate.tenant_id, gate.test_type) ->
        Logger.info(
          "[AutoMockCreator] Skipping - #{gate.test_type} already exists for " <>
            "#{exchange.method} #{exchange.url}"
        )

        {:skipped, :already_exists}

      true ->
        nil
    end
  end

  # The request-body assertion is on by default; the mode header turns it off
  # or upgrades it to an exact-value check, and the skip list drops it for one
  # test type while leaving the other alone.
  defp assert_request_body_mode(opts, test_type) do
    mode = Keyword.get(opts, :assert_request_body, :auto)
    skip = Keyword.get(opts, :assert_request_body_skip, [])

    if test_type in skip, do: :off, else: mode
  end

  # The auto-generated request-body assertion, mirroring what the observed
  # request actually carried. `nil` when the mode is `:off`.
  #
  # `:auto` (the default) pins the payload it saw — a request that carried one
  # asserts `equals` against those bytes, a request that carried none asserts
  # `is_empty`. `:presence` stops at whether a payload was there, which is the
  # softer option for endpoints whose payload legitimately varies per call.
  #
  # A payload we couldn't record as text (binary, file-backed, over the cap)
  # falls back to `not_empty`: there is no value to pin, and inventing one
  # would fail every request from here on.
  defp auto_request_body_assertion(:off, _exchange), do: nil

  defp auto_request_body_assertion(mode, exchange) do
    body = Map.get(exchange, :request_text_body)
    present? = request_body_present?(exchange)

    base = %{
      "id" => @auto_request_body_assertion_id,
      "type" => "request_body",
      "enabled" => true,
      "description" => "Auto-generated: request body matches what was observed"
    }

    cond do
      not present? ->
        Map.put(base, "operator", "is_empty")

      mode == :auto and is_binary(body) and body != "" ->
        base
        |> Map.put("operator", "equals")
        |> Map.put("value", body)
        |> Map.put("normalize_json", json_body?(body))

      true ->
        Map.put(base, "operator", "not_empty")
    end
  end

  # `normalize_json` makes `equals` compare the two sides as parsed JSON, so
  # key order and whitespace stop mattering. It only holds for a body that IS
  # JSON: `RequestBodyAssertion.compare_json_bodies/2` fails outright on
  # anything Jason can't decode, so a form-encoded, XML or plain-text payload
  # would fail against the very bytes the assertion was generated from.
  defp json_body?(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, _} -> true
      _ -> false
    end
  end

  # A body can be recorded as text, as binary, or as a size with the payload
  # stored elsewhere — any of those means the request carried one.
  defp request_body_present?(exchange) do
    text = Map.get(exchange, :request_text_body)
    binary = Map.get(exchange, :request_binary_body)
    size = Map.get(exchange, :request_body_size)
    path = Map.get(exchange, :request_body_file_path)

    (is_binary(text) and String.trim(text) not in ["", "null"]) or
      (is_binary(binary) and binary != "") or
      (is_integer(size) and size > 0) or
      is_binary(path)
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
  Deletes all tests with the given ALTERNERA-PROXY-TEST-ID condition.

  Options:
  - `types` — list of types to delete, e.g. `[:mock]`, `[:spy]`, `[:mock, :spy]` (default: all types)
  """
  def delete_mocks(test_id, tenant_id, types \\ nil) do
    type_desc = if types, do: " (types: #{inspect(types)})", else: ""
    Logger.info("[AutoMockCreator] Deleting tests with test_id=#{test_id}#{type_desc}")

    actor = SystemActor.new()

    query =
      Test
      # `:response_body_file_path` so the destroy hook can reclaim a
      # file-backed body — without it the hook silently leaks the file.
      |> Ash.Query.select([:id, :type, :conditions, :response_body_file_path])
      |> Ash.Query.filter(
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_each(?) c WHERE c.value->>'type' = 'header' AND upper(c.value->>'field') = 'ALTERNERA-PROXY-TEST-ID' AND c.value->>'value' = ?)",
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

  Finds the test by matching the ALTERNERA-PROXY-TEST-ID condition value,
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

    case Ash.get(AlterneraProxy.Proxy.HttpExchange, exchange_id,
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

  # Feature 038: same gate as the create path (`do_create_test/6`) — both the
  # DB path and the in-memory view path funnel through here. An aborted
  # exchange's body is a prefix of the endpoint's real response, and the
  # `truncated_response?/1` guard below does NOT catch it (that flag is about
  # the CAPTURE limit, not about who ended the exchange). Refusing keeps the
  # previous good mock body in place — overwriting it would be strictly worse
  # than the create path's refusal, which at least leaves nothing behind.
  defp do_update_mock_from_exchange(exchange, exchange_id, test_id, tenant_id, actor, opts) do
    if TestFromExchange.completed?(exchange) do
      do_update_deliverable_mock(exchange, exchange_id, test_id, tenant_id, actor, opts)
    else
      Logger.info(
        "[AutoMockCreator] not updating test #{test_id} from exchange #{exchange_id}: " <>
          TestFromExchange.not_completed_message(exchange) <> ". Keeping the existing mock body."
      )

      {:error, :not_completed}
    end
  end

  defp do_update_deliverable_mock(exchange, exchange_id, test_id, tenant_id, actor, opts) do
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
              delay,
              assert_request_body_mode(opts, test.type)
            )
          end)

        Enum.find(results, List.first(results), fn
          {:ok, _} -> true
          _ -> false
        end)
    end
  end

  @doc """
  How deep in the call tree a request sits, from its `ALTERNERA-PROXY-TEST-SEQ`.

  The instrumenting policy stamps a plain integer on a call the entry request
  made, and extends it with `.N` for each further hop, so the depth is the
  COMPONENT count — not the dot count, which is one lower:

      nil / ""  -> 0   a request carrying no seq (the entry request)
      "22"      -> 1   a call the entry made
      "22.1"    -> 2   a call that call made

  ⚠️ A seq is only a depth if the caller EXTENDS it per hop. `TEST-SEQ` is also
  used as a plain step number on the entry request itself (see "Creating
  mocks from traffic" in `docs/internals/chapters/interception.adoc`), and
  such a request reports depth 1 rather than 0 — a flow that numbers its own
  entry calls needs `MAX-DEPTH` one higher.
  Nothing in the proxy stamps or validates the nesting.

  Empty components are dropped, so a seq built by string-joining that ends in a
  separator (`"22."`) is not read as one level deeper than it is.

  Public because the depth is a wire-visible concept operators reason about
  when they set `ALTERNERA-PROXY-TEST-CREATE-MAX-DEPTH`.
  """
  @spec call_depth(String.t() | nil) :: non_neg_integer()
  def call_depth(call_seq) when is_binary(call_seq) do
    call_seq
    |> String.split(".", trim: true)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> length()
  end

  def call_depth(_call_seq), do: 0

  # Without a cap the whole call tree is recorded: mocking one API also mints
  # mocks for every backend that API talks to, because the CREATE header travels
  # with the request. The cap is the operator saying how far down they meant.
  #
  # The header arrives raw (`TestMatcher.check_test_header/1` runs per request
  # and must not pay for parsing it). Failure is CLOSED: a cap nobody can read
  # is not "no cap" — treating it as unlimited would produce exactly the runaway
  # the operator was reaching for, silently. Skipping is loud by comparison, and
  # the request itself is proxied either way.
  @spec depth_verdict(String.t() | nil, term()) :: :ok | {:skipped, atom()}
  defp depth_verdict(_call_seq, nil), do: :ok

  defp depth_verdict(call_seq, max_depth) do
    case parse_max_depth(max_depth) do
      {:ok, depth} ->
        if call_depth(call_seq) > depth, do: {:skipped, :too_deep}, else: :ok

      :error ->
        {:skipped, :invalid_max_depth}
    end
  end

  defp parse_max_depth(value) when is_integer(value) and value >= 0, do: {:ok, value}

  defp parse_max_depth(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {depth, ""} when depth >= 0 -> {:ok, depth}
      _ -> :error
    end
  end

  defp parse_max_depth(_value), do: :error

  # Determines whether a call should become a mock or spy based on the spy
  # filters and types.
  #
  # An explicit `mock_url` match always wins. Otherwise every spy filter that is
  # PRESENT must hold — `spy_url` on the URL and `spy_seq` on the call's
  # `ALTERNERA-PROXY-TEST-SEQ` value — so the two together narrow rather than
  # widen (a same-host downstream call can be excluded from a `spy_url` match by
  # a `spy_seq` that only names the entry request). With no spy filter present
  # at all, the types default decides.
  #
  # If types only contains one type, that type is always used (filters ignored).
  defp determine_test_type(_url, [:mock], _spy_url, _mock_url, _spy_seq, _call_seq), do: :mock
  defp determine_test_type(_url, [:spy], _spy_url, _mock_url, _spy_seq, _call_seq), do: :spy

  defp determine_test_type(url, types, spy_url, mock_url, spy_seq, call_seq) do
    cond do
      mock_url != nil and url_matches_regex?(url, mock_url) -> :mock
      spy_selected?(url, spy_url, spy_seq, call_seq) -> :spy
      :mock in types -> :mock
      :spy in types -> :spy
      true -> :mock
    end
  end

  # No spy filter at all leaves the choice to the types default; otherwise every
  # filter that IS present has to hold.
  defp spy_selected?(_url, nil, nil, _call_seq), do: false

  defp spy_selected?(url, spy_url, spy_seq, call_seq) do
    (spy_url == nil or url_matches_regex?(url, spy_url)) and
      (spy_seq == nil or spy_seq_match?(call_seq, spy_seq))
  end

  # Matches the call's own `ALTERNERA-PROXY-TEST-SEQ` value against the
  # comma-separated token list from `ALTERNERA-PROXY-TEST-SPY-SEQ`.
  #
  # The seq is opaque: `22.1` matches only `22.1`, never `22`. The entry request
  # carries no seq header at all and is addressed by the `null` token (or an
  # empty one).
  defp spy_seq_match?(call_seq, spy_seq_header) when is_binary(spy_seq_header) do
    tokens =
      spy_seq_header
      |> String.split(",")
      |> Enum.map(&String.trim/1)

    case normalize_call_seq(call_seq) do
      nil -> Enum.any?(tokens, &(&1 == "" or String.downcase(&1) == "null"))
      seq -> Enum.any?(tokens, &(&1 == seq))
    end
  end

  defp spy_seq_match?(_call_seq, _spy_seq_header), do: false

  defp normalize_call_seq(call_seq) when is_binary(call_seq) do
    case String.trim(call_seq) do
      "" -> nil
      seq -> seq
    end
  end

  defp normalize_call_seq(_call_seq), do: nil

  defp create_spy_from_exchange(exchange, test_id, tenant_id, actor, labels, delay, assert_mode) do
    assertions =
      exchange
      |> build_default_spy_assertions()
      |> Map.merge(request_assertions_section(assert_mode, exchange))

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

    # The spy evaluates the response after the pipelines' response steps, so
    # the body it is pinned to is the one the client got.
    client_body = TestFromExchange.client_response_text_body(exchange)

    assertions =
      if client_body && client_body != "" do
        body_assertion = %{
          "id" => "auto-response-body",
          "type" => "response_body",
          "operator" => "equals",
          "value" => client_body,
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
  defp rebaseline_assertion_values(assertions_structure, exchange, assert_mode) do
    updated_assertions =
      (assertions_structure["assertions"] || [])
      |> Enum.map(fn assertion ->
        # OUR assertion: rebuild it from the current mode, so a mock recorded
        # under an older default picks up the newer one on the next UPDATE.
        # Anything the operator wrote keeps its shape.
        if assertion["id"] == @auto_request_body_assertion_id and assert_mode != :off do
          auto_request_body_assertion(assert_mode, exchange)
        else
          rebaseline_authored_assertion(assertion, exchange)
        end
      end)

    updated_groups =
      (assertions_structure["groups"] || [])
      |> Enum.map(&rebaseline_assertion_values(&1, exchange, assert_mode))

    assertions_structure
    |> Map.put("assertions", updated_assertions)
    |> Map.put("groups", updated_groups)
    |> rebaseline_request_section(exchange, assert_mode)
  end

  # Both test types get their auto-generated assertions re-pointed at the new
  # exchange: a spy's live at the top level, a mock's under "request". A test
  # that carries no request-body assertion yet gains one, so an UPDATE asking
  # for it is never a silent no-op.
  defp rebaselined_assertions(test, exchange, assert_mode) do
    rebaselined =
      test
      |> rebaseline_existing_assertions(exchange, assert_mode)
      |> ensure_auto_request_body_assertion(exchange, assert_mode)

    if rebaselined == (Map.get(test, :assertions) || %{}) do
      %{}
    else
      %{assertions: rebaselined}
    end
  end

  defp rebaseline_existing_assertions(
         %{type: :spy, assertions: assertions},
         exchange,
         assert_mode
       )
       when assertions not in [nil, %{}] do
    rebaseline_assertion_values(assertions, exchange, assert_mode)
  end

  defp rebaseline_existing_assertions(
         %{type: :mock, assertions: %{"request" => request} = assertions},
         exchange,
         assert_mode
       )
       when is_map(request) do
    Map.put(assertions, "request", rebaseline_assertion_values(request, exchange, assert_mode))
  end

  defp rebaseline_existing_assertions(test, _exchange, _assert_mode),
    do: Map.get(test, :assertions) || %{}

  # A mock created with `ASSERT-REQUEST-BODY: off` — or one predating the
  # feature entirely — carries no request-body assertion for
  # `rebaseline_assertion_values/3` to re-point. Turning the header on in a
  # later UPDATE has to ADD one, or the header does nothing at all.
  #
  # A test that ALREADY asserts on the request body is left alone, whoever
  # wrote that assertion: ours gets re-pointed above, and a hand-written one
  # is the operator's call — adding a second, value-pinning assertion beside
  # it would tighten a test they deliberately kept loose.
  defp ensure_auto_request_body_assertion(assertions, _exchange, :off), do: assertions

  defp ensure_auto_request_body_assertion(assertions, exchange, assert_mode) do
    if request_body_assertion?(assertions) do
      assertions
    else
      put_request_assertion(assertions, auto_request_body_assertion(assert_mode, exchange))
    end
  end

  defp request_body_assertion?(structure) when is_map(structure) do
    Enum.any?(
      structure["assertions"] || [],
      &(is_map(&1) and &1["type"] == "request_body")
    ) or
      Enum.any?(structure["groups"] || [], &request_body_assertion?/1) or
      request_body_assertion?(structure["request"])
  end

  defp request_body_assertion?(_), do: false

  # Request assertions hang off "request" for both types — same slot
  # `request_assertions_section/2` builds at CREATE time.
  defp put_request_assertion(assertions, assertion) do
    case Map.get(assertions, "request") do
      %{} = section ->
        Map.put(
          assertions,
          "request",
          Map.put(section, "assertions", (section["assertions"] || []) ++ [assertion])
        )

      _ ->
        Map.merge(assertions, %{
          "request" => %{
            "enabled" => true,
            "combinator" => "and",
            "not" => false,
            "groups" => [],
            "assertions" => [assertion]
          }
        })
    end
  end

  # Everything the operator wrote themselves: values refresh, shapes stay.
  defp rebaseline_authored_assertion(assertion, exchange) do
    case assertion["type"] do
      "status_code" ->
        Map.put(assertion, "value", to_string(exchange.status_code || 200))

      "response_body" ->
        Map.put(assertion, "value", TestFromExchange.client_response_text_body(exchange) || "")

      # An UPDATE re-baselines what CREATE recorded: a request that used to
      # carry a payload and no longer does (or the reverse) flips the
      # operator instead of failing on every request from here on.
      "request_body" ->
        rebaseline_request_body_assertion(assertion, exchange)

      _ ->
        assertion
    end
  end

  # Request assertions hang off "request" for both types; recurse into it so an
  # UPDATE re-baselines them wherever they live.
  defp rebaseline_request_section(
         %{"request" => %{} = request_section} = structure,
         exchange,
         assert_mode
       ) do
    Map.put(
      structure,
      "request",
      rebaseline_assertion_values(request_section, exchange, assert_mode)
    )
  end

  defp rebaseline_request_section(structure, _exchange, _assert_mode), do: structure

  # Re-point a request-body assertion at the newly observed request. Only the
  # operators this module generates are touched — a hand-written `contains`,
  # `matches` or JSONPath assertion is left exactly as the operator wrote it.
  defp rebaseline_request_body_assertion(assertion, exchange) do
    present? = request_body_present?(exchange)
    body = Map.get(exchange, :request_text_body)

    case assertion["operator"] do
      op when op in ["is_empty", "not_empty"] ->
        Map.put(assertion, "operator", if(present?, do: "not_empty", else: "is_empty"))

      "equals" ->
        cond do
          present? and is_binary(body) and body != "" ->
            assertion
            |> Map.put("value", body)
            |> Map.put("normalize_json", json_body?(body))

          present? ->
            # A payload we can't pin any more (binary, file-backed, over the
            # cap): assert it is THERE, exactly as CREATE does for the same
            # data. Asserting its absence would fail every request from here
            # on, since every request to this endpoint still carries one.
            assertion
            |> Map.put("operator", "not_empty")
            |> Map.delete("value")
            |> Map.delete("normalize_json")

          true ->
            # No payload any more: assert the absence.
            assertion
            |> Map.put("operator", "is_empty")
            |> Map.delete("value")
            |> Map.delete("normalize_json")
        end

      _ ->
        assertion
    end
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
      # ALTERNERA-PROXY-TEST-ID). A duplicate therefore exists only when an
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
    Map.get(normalized, "ALTERNERA-PROXY-TEST-ID")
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
          "EXISTS (SELECT 1 FROM jsonb_each(?) c WHERE c.value->>'type' = 'header' AND upper(c.value->>'field') = 'ALTERNERA-PROXY-TEST-ID' AND c.value->>'value' = ?)",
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
  # `find_all_tests_by_test_id/2` already matched on the ALTERNERA-PROXY-TEST-ID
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

  # `filter` is the value of a request header (`-CREATE-INCLUDE-URL` and its
  # siblings), so it is matched without entering the compiled-pattern cache
  # and under the match limit.
  defp url_matches_regex?(url, filter) do
    case RegexCache.match_untrusted(filter, url || "") do
      {:ok, matched?} ->
        matched?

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
         delay,
         assert_mode
       ) do
    cond do
      test.type == :mock and truncated_response?(exchange) ->
        # Same contract as the create path: a truncated capture must never
        # become a replayable "complete" response. Refusing leaves the previous
        # (good) mock body in place rather than overwriting it with a prefix.
        Logger.error(
          "[AutoMockCreator] Refusing to update mock #{test.id} from exchange #{exchange_id}: " <>
            "the recorded response body is TRUNCATED (#{truncation_detail(exchange)}). Keeping " <>
            "the existing mock body."
        )

        {:error, :truncated_response_body}

      test.type == :mock and not TestFromExchange.mockable_status?(exchange) ->
        Logger.info(
          "[AutoMockCreator] Not updating mock #{test.id} from exchange #{exchange_id}: " <>
            TestFromExchange.not_mockable_status_message(exchange) <>
            ". Keeping the existing mock."
        )

        {:skipped, :not_final_status}

      true ->
        do_apply_exchange_update(
          test,
          exchange,
          exchange_id,
          tenant_id,
          actor,
          labels,
          test_id,
          delay,
          assert_mode
        )
    end
  end

  # A recorded body that is a PREFIX of what actually crossed the wire.
  # `BodyTee`'s `:truncate` overflow cuts at exactly the inline threshold, so
  # neither the bytes nor their size give this away — only the flag does.
  defp truncated_response?(exchange) do
    Map.get(exchange, :response_is_truncated) == true
  end

  defp truncation_detail(exchange) do
    stored =
      case Map.get(exchange, :response_text_body) do
        body when is_binary(body) -> byte_size(body)
        _ -> 0
      end

    "stored #{stored} of #{Map.get(exchange, :response_body_size) || 0} bytes"
  end

  defp do_apply_exchange_update(
         test,
         exchange,
         exchange_id,
         tenant_id,
         actor,
         labels,
         test_id,
         delay,
         assert_mode
       ) do
    updates = build_update_map(test, exchange, labels, test_id, delay, assert_mode)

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

  defp build_update_map(test, exchange, labels, test_id, delay, assert_mode) do
    conditions = maybe_add_seq_condition(test.conditions || %{}, exchange.request_headers)

    auto_labels = TestFromExchange.default_labels(exchange, test_id)

    merged_labels = Map.merge(test.labels || %{}, Map.merge(auto_labels, labels))

    assertion_updates = rebaselined_assertions(test, exchange, assert_mode)

    # No delay asked for means no delay: an UPDATE without
    # ALTERNERA-PROXY-TEST-DELAY refreshes the mock to answer immediately
    # rather than silently keeping whatever delay it carried before.
    delay_updates = %{response_delay_ms: resolve_response_delay_ms(delay, exchange)}

    # An update re-derives the served headers under the SAME rules as a create —
    # otherwise refreshing a mock would quietly restore a header creation
    # stripped.
    build_response_updates(exchange, conditions, merged_labels, test.type, test.tenant_id)
    |> Map.merge(assertion_updates)
    |> Map.merge(delay_updates)
  end

  defp build_response_updates(exchange, conditions, labels, type, tenant_id) do
    %{
      conditions: conditions,
      labels: labels,
      status_code: exchange.status_code,
      response_headers: mock_response_headers(exchange, type, tenant_id),
      response_text_body: exchange.response_text_body,
      response_binary_body: exchange.response_binary_body,
      response_body_file_path: exchange.response_body_file_path,
      response_content_type: Test.cap_metadata(exchange.response_content_type),
      response_body_size: exchange.response_body_size,
      response_storage_type: exchange.response_storage_type,
      response_is_truncated: exchange.response_is_truncated,
      response_time_us: exchange.response_time_us,
      response_content_encoding: TestFromExchange.response_content_encoding(exchange, type),
      last_updated_from_exchange_id: exchange.id,
      source_exchange_snapshot: ExchangeSnapshot.build_snapshot(exchange),
      source_exchange_snapshot_at: DateTime.utc_now()
    }
  end

  defp create_mock_from_exchange(exchange, test_id, tenant_id, actor, labels, delay, assert_mode) do
    cond do
      is_nil(exchange.status_code) ->
        Logger.error("[AutoMockCreator] Exchange #{exchange.id} has no response")
        {:error, :no_response}

      # A WebSocket handshake answers 101: recorded, but no answer a mock can
      # serve (`Validations.StatusCode`). Skipped, as a URL filter skips.
      not TestFromExchange.mockable_status?(exchange) ->
        Logger.info(
          "[AutoMockCreator] Skipping mock from exchange #{exchange.id}: " <>
            TestFromExchange.not_mockable_status_message(exchange)
        )

        {:skipped, :not_final_status}

      truncated_response?(exchange) ->
        Logger.error(
          "[AutoMockCreator] Refusing to create a mock from exchange #{exchange.id}: the " <>
            "recorded response body is TRUNCATED (#{truncation_detail(exchange)}). A mock built " <>
            "from a prefix replays it as a complete response, so consumers fail mid-parse " <>
            "instead of seeing an error. Requests carrying ALTERNERA-PROXY-TEST-CREATE/UPDATE " <>
            "spill the full body to disk; a truncated capture here means the body was recorded " <>
            "without that header."
        )

        {:error, :truncated_response_body}

      true ->
        do_create_mock(exchange, test_id, tenant_id, actor, labels, delay, assert_mode)
    end
  end

  defp do_create_mock(
         exchange,
         test_id,
         tenant_id,
         actor,
         labels,
         delay,
         assert_mode
       ) do
    create_test_from_exchange(
      :mock,
      exchange,
      test_id,
      tenant_id,
      actor,
      labels,
      request_assertions_section(assert_mode, exchange),
      delay
    )
  end

  # Request assertions live under "request" for BOTH types — that is the panel
  # the editor renders and, for a spy, the structure
  # `TestExecutor.merge_request_assertions/1` folds back in at evaluation time.
  # For a mock they are validation only: the response is served either way.
  defp request_assertions_section(assert_mode, exchange) do
    case auto_request_body_assertion(assert_mode, exchange) do
      nil ->
        %{}

      assertion ->
        %{
          "request" => %{
            "enabled" => true,
            "combinator" => "and",
            "not" => false,
            "groups" => [],
            "assertions" => [assertion]
          }
        }
    end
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

    seq_value = get_header_case_insensitive(exchange.request_headers, "alternera-proxy-test-seq")

    labels = Map.merge(TestFromExchange.default_labels(exchange, test_id), labels)

    conditions = %{
      "0" => %{
        "type" => "method",
        "operator" => "equals",
        "value" => exchange.method || "GET"
      },
      "1" => TestFromExchange.path_condition(strip_query_string(exchange.url || "/")),
      "2" => TestIdHeader.condition(test_id)
    }

    conditions =
      if seq_value do
        Map.put(conditions, "3", %{
          "type" => "header",
          "field" => "ALTERNERA-PROXY-TEST-SEQ",
          "operator" => "equals",
          "value" => seq_value
        })
      else
        conditions
      end

    # The Host field takes no port: a port other than the scheme's default
    # becomes a Port condition (`HostPattern.Upgrade`).
    {:ok, field_host, conditions} =
      Upgrade.upgrade(HostPattern.exact_for_url(exchange.url), conditions)

    # The client spells the header however it likes, so write back under the key
    # already there — a plain `Map.put/3` of the canonical name leaves the stored
    # request carrying the same header under two spellings.
    #
    # Stored as recorded. Which headers are too sensitive to keep is the
    # tenant's call, made once by `DataRedactor` before the exchange was
    # written — a mock built from a redacted exchange inherits `[REDACTED]`,
    # and one built from an unredacted exchange copies a value the tenant chose
    # to store. A second, narrower rule here only made auto mode disagree with
    # the four operator-driven surfaces about the same exchange.
    request_headers = TestIdHeader.put(exchange.request_headers || %{}, test_id)

    filtered_response_headers = mock_response_headers(exchange, type, tenant_id)

    test_params = %{
      tenant_id: tenant_id,
      name: "#{exchange.method} #{url_without_query}",
      description: "",
      enabled: true,
      type: type,
      priority: 100,
      host_pattern: if(field_host == :any, do: nil, else: field_host),
      labels: labels,
      conditions: conditions,
      request_headers: request_headers,
      query_params: exchange.query_params,
      request_text_body: exchange.request_text_body,
      request_binary_body: exchange.request_binary_body,
      request_body_file_path: exchange.request_body_file_path,
      request_content_type: Test.cap_metadata(exchange.request_content_type),
      request_body_size: exchange.request_body_size,
      request_storage_type: exchange.request_storage_type,
      request_is_truncated: exchange.request_is_truncated,
      status_code: exchange.status_code,
      response_headers: filtered_response_headers,
      response_text_body: exchange.response_text_body,
      response_binary_body: exchange.response_binary_body,
      response_body_file_path: exchange.response_body_file_path,
      response_content_type: Test.cap_metadata(exchange.response_content_type),
      response_body_size: exchange.response_body_size,
      response_storage_type: exchange.response_storage_type,
      response_is_truncated: exchange.response_is_truncated,
      response_time_us: exchange.response_time_us,
      response_delay_ms: resolve_response_delay_ms(delay, exchange),
      response_content_encoding: TestFromExchange.response_content_encoding(exchange, type),
      assertions: assertions,
      client_ip: exchange.client_ip,
      # `HttpExchange.user_agent` is derived from `request_headers`; read it
      # from the same headers so no caller has to load the calculation.
      user_agent: Test.cap_metadata(HttpExchange.user_agent(exchange.request_headers)),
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

  # Add ALTERNERA-PROXY-TEST-SEQ condition if present in request but missing from conditions
  defp maybe_add_seq_condition(conditions, request_headers) do
    seq_value = get_header_case_insensitive(request_headers, "alternera-proxy-test-seq")

    has_seq_condition =
      Enum.any?(conditions, fn {_key, c} ->
        c["type"] == "header" &&
          String.upcase(c["field"] || "") == "ALTERNERA-PROXY-TEST-SEQ"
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
        "field" => "ALTERNERA-PROXY-TEST-SEQ",
        "operator" => "equals",
        "value" => seq_value
      })
    else
      conditions
    end
  end

  defp strip_query_string(url) do
    uri = URI.parse(url)
    %{uri | query: nil, fragment: nil} |> URI.to_string()
  end

  @doc "Case-insensitive lookup of a header value from a map of headers."
  defdelegate get_header_case_insensitive(headers, name), to: HeaderUtils

  # Response headers to persist on a test built from `exchange`.
  # `TestFromExchange.response_headers/3` owns every rule (reserved names,
  # redacted values, the tenant's strip list, stale `content-encoding`) — auto
  # mode builds its own params but must not disagree with the operator
  # surfaces about what a test may keep.
  defp mock_response_headers(exchange, type, tenant_id) do
    TestFromExchange.response_headers(exchange, type, tenant_id)
  end
end
