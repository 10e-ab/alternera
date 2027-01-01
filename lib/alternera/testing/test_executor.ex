defmodule Alternera.Testing.TestExecutor do
  @moduledoc """
  Executes tests (mocks and assertions) against requests.
  Handles response generation for mocks and validation for assertions.
  """

  require Logger
  alias Alternera.BodyStorage
  alias Alternera.Compression
  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Proxy.Response

  alias Alternera.Proxy.Simulated

  alias Alternera.Testing.Assertions.{
    Evaluator,
    IgnoreFields,
    RequestBodyAssertion,
    RequestHeaderAssertion,
    RequestMethodAssertion,
    RequestQueryAssertion
  }

  alias Alternera.Testing.{
    AssertionSchemas,
    ExecutionRedaction,
    MockCompressionCache,
    MockConcurrency,
    MockScript,
    Test,
    TestExecutionBuffer,
    TestExecutionRecorder,
    TestMatcher,
    VariableSubstitutor
  }

  @doc false
  # Broadcast test execution result to LiveView. TWO deliveries are needed:
  # the PubSub message drives the badge on the tests list, the StreamBuffer
  # message is what the live Executions tab renders. Callers that send only
  # the former leave rows invisible until a manual refresh.
  # Handles both Ash structs and plain maps.
  def broadcast_execution_result(execution, tenant_id) do
    test_id = get_field(execution, :test_id)
    execution_result = get_field(execution, :execution_result)

    # Lightweight badge update for the tests list tab
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      "tenant:#{tenant_id}:tests",
      {:test_execution, test_id, execution_result}
    )

    # Full execution for the live-updating Executions tab (batched via StreamBuffer)
    tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = Alternera.StreamTypes.test_executions(tenant_id_str)

    Alternera.StreamBuffer.add_message(
      stream_type,
      {:test_execution, execution},
      %{tenant_id: tenant_id_str}
    )
  end

  defp get_field(struct, key) when is_struct(struct), do: Map.get(struct, key)
  defp get_field(map, key) when is_map(map), do: Map.get(map, key)

  @doc """
  Main entry point for test execution.
  Finds matching test and executes it based on type.
  """
  def execute(request, tenant_id) do
    {result, _lookup_us, _mode} = execute_timed(request, tenant_id)
    result
  end

  @doc """
  `execute/2` plus what the lookup cost and how it was answered:
  `{result, lookup_us, mode}`, `mode` as `find_match_measured/3` reports it.

  For a codec that records the request's test decision window
  (`test_matching_time_us`): `lookup_us` is the lookup alone, without the
  mock's execution or its response delay.
  """
  def execute_timed(request, tenant_id) do
    telemetry_start = System.monotonic_time(:microsecond)
    request = WireSecrets.unstamp_request(request)

    {result, timing_details, mode} = do_execute_with_timing(request, tenant_id)

    emit_matching_telemetry(result, timing_details, tenant_id, telemetry_start)

    {result, timing_details.lookup_us, mode}
  end

  @doc """
  Find the test that matches a request without executing it.

  Split out of `execute/2` for callers that need to do something between the
  match and the execution — a codec whose matched test asserts on the request
  body has to take that body off the socket first, and only once it knows a
  test that wants it actually matched.

  Returns whatever `TestMatcher.find_matching_test/2` returns:
  `{:ok, test, match_info}` or `{:error, reason}`.
  """
  def find_match(request, tenant_id) do
    TestMatcher.find_matching_test(WireSecrets.unstamp_request(request), tenant_id)
  end

  @doc """
  `find_match/2` plus the microseconds the lookup took.

  The two-phase caller is the only one holding that number, and
  `execute_matched/5` cannot measure a lookup that already happened — hand it
  straight back, or the telemetry and the recorded execution report a match
  that took no time at all.

  A miss emits the `[:alternera, :hot_path, :test_matching]` event here,
  since a caller that stops at a miss never reaches `execute_matched/5`; that
  is the same event `execute/2` emits for an unmatched request.
  """
  def find_match_timed(request, tenant_id) do
    {result, lookup_us, _mode} = find_match_measured(request, tenant_id)
    {result, lookup_us}
  end

  @doc """
  `find_match_timed/2` plus how the answer was reached:
  `{result, lookup_us, mode}`, `mode` one of `:compiled`, `:interpreted` or
  `:no_host_tests` (`TestMatcher.find_matching_test_with_mode/2`).

  `pass: 2` marks a second lookup of the same request
  (`Testing.BodyMatch.decide/3` matching the head again with body
  conditions failing). Nothing executes after it on its own account, so it
  emits its `[:alternera, :hot_path, :test_matching]` event whether it
  hit or missed, with `pass: 2` in the metadata: the time it adds is counted,
  and the second event for the request is told apart from the first.
  """
  def find_match_measured(request, tenant_id, opts \\ []) do
    started = System.monotonic_time(:microsecond)

    # Stripped of its secret stamps only when a test is evaluated: a host
    # with no tests is answered from the request as it came.
    {result, mode} =
      TestMatcher.find_matching_test_with_mode(request, tenant_id,
        prepare: &WireSecrets.unstamp_request/1
      )

    lookup_us = System.monotonic_time(:microsecond) - started
    pass = Keyword.get(opts, :pass, 1)

    case {result, pass} do
      {{:ok, _test, _match_info}, 1} ->
        :ok

      {result, 1} ->
        emit_matching_telemetry(result, lookup_timing(lookup_us), tenant_id, started)

      {result, pass} ->
        emit_matching_telemetry(
          lookup_outcome(result),
          lookup_timing(lookup_us),
          tenant_id,
          started,
          %{pass: pass}
        )
    end

    {result, lookup_us, mode}
  end

  @doc """
  The matching event of a request no test was asked for, since the tenant has
  none (`TestMatcher.no_tests?/2`): the miss `find_match_measured/3` emits.
  """
  @spec emit_no_tests(binary()) :: :ok
  def emit_no_tests(tenant_id) do
    emit_matching_telemetry(
      {:error, :no_match},
      lookup_timing(0),
      tenant_id,
      System.monotonic_time(:microsecond)
    )
  end

  defp lookup_timing(lookup_us),
    do: %{lookup_us: lookup_us, match_us: 0, execute_us: 0, tests_checked: 0}

  # A lookup reported on its own: a hit reads as matched, with the matched
  # test's type, without anything having executed.
  defp lookup_outcome({:ok, test, _match_info}) do
    case Map.get(test, :type) do
      type when type in [:spy, "spy"] -> {:spy_and_continue, %{}}
      _ -> {:ok, %{}}
    end
  end

  defp lookup_outcome(miss), do: miss

  @doc """
  Execute a test already resolved by `find_match/2`.

  Emits the same `[:alternera, :hot_path, :test_matching]` telemetry
  `execute/2` does, so the two-phase call is invisible downstream. `lookup_us`
  is the duration `find_match_timed/2` measured for the match that produced
  `test`; leaving it out reports the match as free.
  """
  def execute_matched(test, match_info, request, tenant_id, lookup_us \\ 0) do
    telemetry_start = System.monotonic_time(:microsecond)
    request = WireSecrets.unstamp_request(request)

    {result, timing_details} =
      run_matched_test(test, match_info, request, tenant_id, lookup_us, lookup_us)

    emit_matching_telemetry(result, timing_details, tenant_id, telemetry_start)

    result
  end

  @doc """
  The spy that watches an answer the proxy gave itself — a mock's, or a
  pipeline's (a Respond step, an On error, a failure closed) — for a codec
  to score on that answer: `{:spy_and_continue, info}` as `execute_spy/3`
  returns it, with the match context, or nil when no spy matches.

  Spies are matched among themselves (`TestMatcher.find_matching_spy/3`):
  the lookup that picked the mock, or never ran because a pipeline
  answered, chooses a spy only for a request no mock answers. Emits no
  matching telemetry; the request's own lookup already did.
  """
  @spec watching_spy(map(), binary() | nil) :: {:spy_and_continue, map()} | nil
  def watching_spy(_request, nil), do: nil

  def watching_spy(request, tenant_id) do
    started = System.monotonic_time(:microsecond)

    result =
      TestMatcher.find_matching_spy(request, tenant_id, prepare: &WireSecrets.unstamp_request/1)

    lookup_us = System.monotonic_time(:microsecond) - started

    case result do
      {:ok, %{type: type} = test, match_info} when type in [:spy, "spy"] ->
        test
        |> execute_spy(WireSecrets.unstamp_request(request), tenant_id)
        |> annotate_match_context(match_context(match_info, lookup_us, test))

      _miss ->
        nil
    end
  rescue
    e ->
      Logger.error(
        "[TestExecutor] Spy lookup for an answered request failed: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      nil
  end

  @doc """
  The mock that answers in place of a pipeline's own answer: the first
  enabled mock with `answer_over_pipeline` on that matches the request
  (`TestMatcher.find_switched_mock/3`), as `{{:ok, test, match_info} |
  {:error, reason}, lookup_us}`, for `execute_matched/5`. Emits no
  matching telemetry of its own; `execute_matched/5` reports a hit.
  """
  @spec find_switched_mock(map(), binary() | nil) ::
          {{:ok, map(), map()} | {:error, term()}, non_neg_integer()}
  def find_switched_mock(request, tenant_id) do
    started = System.monotonic_time(:microsecond)

    result =
      TestMatcher.find_switched_mock(request, tenant_id, prepare: &WireSecrets.unstamp_request/1)

    {result, System.monotonic_time(:microsecond) - started}
  end

  defp emit_matching_telemetry(result, timing_details, tenant_id, telemetry_start, extra \\ %{}) do
    duration = System.monotonic_time(:microsecond) - telemetry_start

    {matched, test_type} =
      case result do
        {:ok, _} -> {true, :mock}
        {:spy_and_continue, _} -> {true, :spy}
        _ -> {false, nil}
      end

    measurements = %{
      duration: duration,
      lookup_us: Map.get(timing_details, :lookup_us, 0),
      match_us: Map.get(timing_details, :match_us, 0),
      execute_us: Map.get(timing_details, :execute_us, 0),
      tests_checked: Map.get(timing_details, :tests_checked, 0)
    }

    metadata =
      Map.merge(
        %{
          tenant_id: tenant_id,
          matched: matched,
          test_type: test_type
        },
        extra
      )

    :telemetry.execute(
      [:alternera, :hot_path, :test_matching],
      measurements,
      metadata
    )
  end

  defp do_execute_with_timing(request, tenant_id) do
    start_time = System.monotonic_time(:microsecond)

    # Find matching test with timing
    lookup_start = System.monotonic_time(:microsecond)
    {match_result, mode} = TestMatcher.find_matching_test_with_mode(request, tenant_id)
    lookup_time = System.monotonic_time(:microsecond) - lookup_start

    case match_result do
      {:ok, test, match_info} ->
        match_time = System.monotonic_time(:microsecond) - start_time

        {result, timing_details} =
          run_matched_test(test, match_info, request, tenant_id, lookup_time, match_time)

        {result, timing_details, mode}

      error ->
        # No test matched - return timing for the lookup only
        {error, lookup_timing(lookup_time), mode}
    end
  end

  defp run_matched_test(test, match_info, request, tenant_id, lookup_time, match_time) do
    # Execute based on test type with timing
    execute_start = System.monotonic_time(:microsecond)

    # Only this function knows BOTH which engine matched (match_info) and
    # how long matching took; the execution row is written much later,
    # from spy_test_info / mock metadata. Build the context here so both
    # paths can record it without every codec threading it through.
    match_context = match_context(match_info, lookup_time, test)

    result =
      case test.type do
        # A simulation run's recorded answer (`Simulator.recorded_mock/1`):
        # no test, so no assertions, no script and no execution to record.
        :mock when is_map_key(test, :recorded_answer) ->
          recorded_answer(test)

        :mock ->
          execute_mock(test, request, tenant_id, match_context)

        :spy ->
          execute_spy(test, request, tenant_id)

        _ ->
          {:error, :unknown_test_type}
      end

    # Record what was actually slept, not just what was configured, so
    # overshoot is visible rather than hidden.
    match_context = put_waits(match_context, result)

    result = annotate_match_context(result, match_context)

    # A mock's response delay is a Process.sleep inside this window —
    # deliberate waiting, not cost. So is its queue. Excluding the MEASURED
    # waits keeps the recorded execution time meaningful; they are recorded
    # separately.
    execute_time =
      subtract_response_delay(
        System.monotonic_time(:microsecond) - execute_start,
        result
      )

    timing_details = %{
      lookup_us: lookup_time,
      match_us: match_time,
      execute_us: execute_time,
      tests_checked: Map.get(match_info, :tests_checked, 1)
    }

    # Already in microseconds from System.monotonic_time(:microsecond)
    unless already_recorded?(result) or is_map_key(test, :recorded_answer) do
      record_execution(
        test,
        request,
        match_info,
        result,
        match_time,
        execute_time,
        tenant_id,
        match_context
      )
    end

    {result, timing_details}
  end

  defp recorded_answer(test) do
    response =
      drop_body_for_status(%{
        status_code: test.status_code,
        headers: test.response_headers,
        body: test.response_body,
        metadata: %{
          test_id: nil,
          test_name: test.name,
          test_type: :mock,
          mocked_at: DateTime.utc_now(),
          response_delay_ms: test.response_delay_ms
        }
      })

    slept_us = sleep_for_response_delay(test.response_delay_ms)
    {:ok, put_metadata(response, :response_delay_us, slept_us)}
  end

  # Record execution asynchronously, but skip if the execution will be created
  # elsewhere:
  # - execute_mock creates an execution when there are request assertions
  # - execute_spy: execution is created by HttpExchangeRecorder after the
  #   exchange is saved (so we have the exchange_id)
  defp already_recorded?({:ok, response}) when is_map(response) do
    response |> Map.get(:metadata, %{}) |> Map.get(:test_execution_id) != nil
  end

  defp already_recorded?({:spy_and_continue, _info}), do: true
  defp already_recorded?(_result), do: false

  @doc """
  Gets a test response by ID (for backward compatibility).

  `request` is the request the mock answers, as far as the caller has it —
  the mocked-CONNECT island passes the tunnelled request's headers so
  serve-time re-compression can read its `Accept-Encoding`; without them a
  mock with a remembered coding is served as identity, since a client that
  did not ask for a coding must not receive one.
  """
  def get_test_response(test_id, tenant_id, request \\ %{}) do
    Logger.debug(
      "[TestExecutor] get_test_response called with test_id=#{test_id}, tenant_id=#{tenant_id}"
    )

    case Ash.get(Test, test_id, actor: Alternera.SystemActor.new(), tenant: tenant_id) do
      {:ok, test} when not is_nil(test) and test.enabled == true and test.type == :mock ->
        Logger.debug("[TestExecutor] Test found and enabled: #{test.name}")
        execute_mock(test, request, tenant_id)

      {:ok, test} when not is_nil(test) and test.enabled == false ->
        Logger.debug("[TestExecutor] Test found but disabled: #{test.name}")
        {:error, :test_disabled}

      {:ok, test} when not is_nil(test) and test.type != :mock ->
        Logger.debug("[TestExecutor] Test found but not a mock: #{test.name}, type=#{test.type}")
        {:error, :not_a_mock}

      {:error, reason} ->
        Logger.warning("[TestExecutor] Ash.get returned error: #{inspect(reason)}")
        {:error, :test_not_found}

      other ->
        Logger.warning("[TestExecutor] Ash.get returned unexpected result: #{inspect(other)}")
        {:error, :test_not_found}
    end
  rescue
    e ->
      Logger.error("[TestExecutor] Exception in get_test_response: #{inspect(e)}")
      {:error, :test_not_found}
  end

  @doc """
  Executes a mock test - returns a predefined response.

  If the test has request assertions configured, they are evaluated for validation/logging.
  Failed assertions are logged but do NOT prevent the mock response from being returned.
  The mock response is always returned when conditions match.
  """
  def execute_mock(test, request, tenant_id, match_context \\ %{}) do
    Logger.debug("[TestExecutor] Executing mock test: #{test.name || test.id}")

    execute_start = System.monotonic_time(:microsecond)

    # Check for request assertions (for validation/logging only)
    # Request assertions are stored at test.assertions["request"]
    assertions_map = Map.get(test, :assertions, %{})
    request_assertions_structure = Map.get(assertions_map, "request", %{})

    {assertion_failed, assertion_status, assertion_results} =
      evaluate_mock_request_assertions(test, request, request_assertions_structure, tenant_id)

    # Always return mock response, but include assertion failure metadata
    {:ok, response} = execute_mock_response(test, request, tenant_id)

    # The execution row is written HERE, after the response exists, rather
    # than the moment the assertions finished: written early it could only
    # store a hardcoded 0 for execution_duration_us, so the assertion cost —
    # the whole reason this row exists — was invisible in the UI. Two values
    # are only knowable at this point: the measured window (assertion
    # evaluation + response build, minus the delay actually slept) and the
    # slept delay itself, which the assertion-free path records via
    # do_execute_with_timing/2 and this one previously missed.
    match_context = put_waits(match_context, {:ok, response})

    execution_duration_us =
      subtract_response_delay(
        System.monotonic_time(:microsecond) - execute_start,
        {:ok, response}
      )

    # Recorded only when the assertions had something to say; the common
    # 0-assertion mock is recorded by do_execute_with_timing/2 instead.
    # `:error` counts: a crashed evaluation still flags the exchange, and
    # without a row behind it the badge would link to nothing and the operator
    # would have only `logs/error.log` to go on.
    test_execution_id =
      record_mock_execution(
        assertion_status,
        assertion_results,
        test,
        request,
        tenant_id,
        match_context,
        execution_duration_us
      )

    formatted_assertion_results =
      safely(fn -> format_assertion_results(assertion_results) end, %{})

    # Extract request headers for response correlation
    seq_value = get_request_header_case_insensitive(request, "alternera-test-seq")
    request_test_id = get_request_header_case_insensitive(request, "alternera-test-id")

    # Add metadata about assertion results and execution
    updated_metadata =
      response.metadata
      |> Map.put(:assertion_failed, assertion_failed)
      |> Map.put(:assertion_results, formatted_assertion_results)
      |> Map.put(:test_execution_id, test_execution_id)
      |> Map.put(:test_seq, seq_value)
      |> Map.put(:request_test_id, request_test_id)

    updated_response = Map.put(response, :metadata, updated_metadata)

    {:ok, updated_response}
  end

  @doc false
  # The `match_type` / `matched_conditions` pair for an execution row.
  #
  # `match_type` records HOW the test was matched and only accepts
  # :header | :conditions. Compiled modules report :compiled — the ENGINE,
  # not the how — which would fail validation, so it normalizes to
  # :conditions and the engine is recorded in `matched_conditions` instead.
  #
  # Reads match_info with Map.get: compiled matches carry no
  # :matched_conditions key, and the previous dot access raised there,
  # taking the whole recording down with it.
  #
  # `match_context` is the context the executing code already built — it knows
  # the test, and therefore the response delay, which match_info alone does
  # not. Without it a delayed mock recorded no delay at all: the sleep was
  # correctly excluded from the execution time but then went unreported, so a
  # 5-second mock rendered as a few microseconds of work and nothing else.
  # nil rebuilds the context from match_info, for callers with no test in hand.
  def execution_match_fields(match_info, matching_duration_us, match_context \\ nil) do
    match_type =
      case Map.get(match_info, :match_type) do
        :header -> :header
        _ -> :conditions
      end

    context = match_context || match_context(match_info, matching_duration_us)

    matched_conditions =
      Map.merge(
        Map.get(match_info, :matched_conditions) || %{},
        match_context_map(context)
      )

    %{match_type: match_type, matched_conditions: matched_conditions}
  end

  @doc false
  # The engine/version slice of an execution's `matched_conditions`, built
  # from whatever the match annotated. Empty when the source predates the
  # annotation, so the UI can tell "not recorded" from a real value.
  def match_context_map(source) when is_map(source) do
    case Map.get(source, :evaluation_mode) do
      mode when mode in [:compiled, :interpreted] ->
        base = %{
          evaluation_mode: mode,
          compiled_tests_version: Map.get(source, :compiled_tests_version)
        }

        base
        |> maybe_put_delay(:response_delay_ms, Map.get(source, :response_delay_ms))
        |> maybe_put_delay(:response_delay_us, Map.get(source, :response_delay_us))
        |> maybe_put_delay(:queue_wait_us, Map.get(source, :queue_wait_us))
        |> maybe_put_over_limit(Map.get(source, :over_limit))
        |> maybe_put_name(Map.get(source, :test_name))

      _ ->
        %{}
    end
  end

  def match_context_map(_source), do: %{}

  defp maybe_put_delay(map, key, value) when is_integer(value) and value > 0,
    do: Map.put(map, key, value)

  defp maybe_put_delay(map, _key, _value), do: map

  defp maybe_put_over_limit(map, nil), do: map
  defp maybe_put_over_limit(map, reason), do: Map.put(map, :over_limit, reason)

  defp maybe_put_name(map, name) when is_binary(name) and name != "",
    do: Map.put(map, :test_name, name)

  defp maybe_put_name(map, _name), do: map

  # Which engine produced this match, and how long the lookup took. Compiled
  # test modules return `match_type: :compiled`; the interpreted matcher
  # returns :conditions (or :header for an explicit test-id header).
  @doc false
  def match_context(match_info, lookup_us, test \\ nil) do
    mode =
      case Map.get(match_info, :match_type) do
        :compiled -> :compiled
        _ -> :interpreted
      end

    %{
      evaluation_mode: mode,
      compiled_tests_version: Map.get(match_info, :version),
      matching_duration_us: lookup_us
    }
    # A mock's configured response delay is a deliberate sleep, not work. It
    # is recorded so the UI can show it apart from the execution time rather
    # than letting it masquerade as cost.
    |> maybe_put_delay(:response_delay_ms, test && Map.get(test, :response_delay_ms))
    # Snapshot the name. `test_name` on the execution resource is
    # expr(test.name) through the relationship, which resolves to nil when a
    # COMPILED module serves a test that was deleted after compilation — the
    # row then rendered as "Unknown".
    |> maybe_put_name(test && Map.get(test, :name))
  end

  @doc false
  # Removes the mock response delay ACTUALLY slept and the time queued for
  # its concurrency limit (stamped into the mock response metadata by
  # execute_mock_response/3) from a measured window, so scheduler overshoot
  # is not billed as work. Floors at 0.
  def subtract_response_delay(measured_us, {:ok, response}) when is_map(response) do
    waited = (slept_response_delay_us({:ok, response}) || 0) + queue_wait_us({:ok, response})
    max(measured_us - waited, 0)
  end

  def subtract_response_delay(measured_us, _result), do: measured_us

  @doc false
  # The delay actually slept, for recording alongside the timings.
  def slept_response_delay_us({:ok, response}) when is_map(response) do
    case get_in(response, [Access.key(:metadata, %{}), Access.key(:response_delay_us)]) do
      us when is_integer(us) and us > 0 -> us
      _ -> nil
    end
  end

  def slept_response_delay_us(_result), do: nil

  defp queue_wait_us({:ok, response}) when is_map(response) do
    case get_in(response, [Access.key(:metadata, %{}), Access.key(:queue_wait_us)]) do
      us when is_integer(us) and us > 0 -> us
      _ -> 0
    end
  end

  defp queue_wait_us(_result), do: 0

  # What the mock waited for, for the execution row. A refused request
  # slept no delay, so the configured one `match_context/3` noted is taken
  # back out: read without a measured sleep, it would show as slept.
  defp put_waits(match_context, result) do
    match_context =
      case slept_response_delay_us(result) do
        nil -> match_context
        us -> Map.put(match_context, :response_delay_us, us)
      end

    match_context =
      case queue_wait_us(result) do
        0 -> match_context
        us -> Map.put(match_context, :queue_wait_us, us)
      end

    case result do
      {:ok, %{metadata: %{over_limit: reason}}} ->
        match_context |> Map.put(:over_limit, reason) |> Map.delete(:response_delay_ms)

      _ ->
        match_context
    end
  end

  defp annotate_match_context({:spy_and_continue, info}, context) when is_map(info) do
    {:spy_and_continue, Map.merge(info, context)}
  end

  defp annotate_match_context({:ok, response}, context) when is_map(response) do
    metadata = Map.get(response, :metadata) || %{}
    {:ok, Map.put(response, :metadata, Map.merge(metadata, context))}
  end

  defp annotate_match_context(result, _context), do: result

  # The response is BUILT by the time these run, so nothing they do may cost the
  # client the mock: the streaming codecs turn any exception out of
  # `execute_mock/4` into `{:no_mock, ...}` and forward the request to the real
  # upstream (`H1PoolForwarder.maybe_serve_url_header_mock/2`). Recording an
  # execution row is a DB write and snapshot build — worth doing, never worth
  # silently sending live traffic upstream for.
  defp record_mock_execution(
         assertion_status,
         assertion_results,
         test,
         request,
         tenant_id,
         match_context,
         execution_duration_us
       ) do
    if assertion_status in [:failed, :error] or assertion_results != [] do
      safely(
        fn ->
          create_mock_test_execution(
            test,
            request,
            tenant_id,
            assertion_results,
            assertion_status,
            match_context,
            execution_duration_us
          )
        end,
        nil
      )
    end
  end

  # Run post-response bookkeeping without ever letting it take the mock down.
  defp safely(fun, fallback) do
    fun.()
  rescue
    e ->
      Logger.error(
        "[TestExecutor] mock bookkeeping failed — serving the mock anyway: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      fallback
  end

  # Request assertions on a mock are DIAGNOSTIC: they are evaluated, recorded
  # and surfaced in the UI, but they never withhold the mock response — the
  # request matched the mock's conditions, so the mock answers.
  #
  # The whole evaluation is wrapped because a raise here used to take the mock
  # down with it: the caller's `rescue` in the streaming codec turned the
  # exception into `{:no_mock, ...}` and the request went to the REAL upstream,
  # silently, for every request whose body drifted from the recorded one.
  defp evaluate_mock_request_assertions(test, request, request_assertions_structure, tenant_id) do
    # The tenant-wide ignore paths are folded in HERE because a mock's request
    # assertions never reach `Assertions.Evaluator` — this function is their
    # whole evaluator. Spies and probes get the same paths through
    # `Evaluator.evaluate/4`'s `:global_ignore_fields`; without this line the
    # setting silently did nothing for mocks, which is where auto-created
    # request-body assertions (and their volatile timestamps) actually live.
    #
    # Compiled modules bake the paths that were current when they compiled
    # (`TestsCompiler.compile_time_global_ignore_paths/1`); this fold is a
    # union with them, so a newly added path applies without a recompile.
    #
    # A json_schema assertion's registry schemas are read here, per request,
    # as live traffic reads them (`AssertionSchemas`): a compiled module
    # bakes the assertion as written, so a schema saved since applies at
    # once. A structure that names none is not walked twice.
    structure =
      request_assertions_structure
      |> IgnoreFields.apply_global(tenant_assertion_ignore_patterns(tenant_id))
      |> AssertionSchemas.resolve(tenant_id, :live)

    evaluated = evaluate_request_assertions(test, request, structure)

    case withhold_credential_values(evaluated, request) do
      {:ok, results} ->
        Logger.debug(
          "[TestExecutor] Mock request assertions passed for test: #{test.name || test.id} (#{length(results)} assertions)"
        )

        {false, :success, results}

      {:error, failed_assertions} ->
        Logger.warning(
          "[TestExecutor] Mock request assertions failed for test: #{test.name || test.id} — serving the mock anyway"
        )

        Enum.each(failed_assertions, &log_failed_assertion/1)

        {true, :failed, failed_assertions}
    end
  rescue
    e ->
      credentials? = ExecutionRedaction.carries_credentials?(request)

      Logger.error(
        "[TestExecutor] Mock request assertion evaluation crashed for test " <>
          "#{test.name || test.id} — serving the mock anyway: " <>
          ExecutionRedaction.format_crash(e, __STACKTRACE__, credentials?)
      )

      {true, :error, []}
  end

  # A reason quotes the value it compared, and no redaction list reaches a log
  # file, so it is logged only for the types that compare nothing a client or
  # an upstream could put a secret in.
  @logged_reason_types ~w(group status_code response_time request_method)

  # The assertions ran on the real request. What leaves the evaluation — the
  # failure log lines, the mock's metadata, the execution row — carries
  # verdicts only when the request is one that carries credentials: a failing
  # body assertion reports the body it saw as `actual`.
  defp withhold_credential_values({verdict, results}, request) do
    if ExecutionRedaction.carries_credentials?(request) do
      {verdict, ExecutionRedaction.assertion_results(results)}
    else
      {verdict, results}
    end
  end

  # `reason` is whatever the assertion evaluator returned: a string for simple
  # comparisons, a MAP (reason/actual/expected) for JSON body diffs — either can
  # quote what a client or upstream sent. So the reason is logged only for the
  # types that never compare such a value (`@logged_reason_types`, shared with
  # the spy's own log line), by `inspect/1` and `Map.get/2`, since a log line
  # must never be the thing that breaks mock serving.
  defp log_failed_assertion({:failed, details}) when is_map(details) do
    type = Map.get(details, :type) || Map.get(details, :assertion_type)
    id = Map.get(details, :assertion_id) || get_in(details, [:config, "id"])

    said =
      if to_string(type) in @logged_reason_types,
        do: inspect(Map.get(details, :reason)),
        else: id && "(assertion #{id})"

    Logger.warning(
      "[TestExecutor] Failed assertion - type: #{inspect(type)}, " <>
        "operator: #{inspect(Map.get(details, :operator))}, reason: #{said}"
    )
  end

  defp log_failed_assertion(other) do
    Logger.warning("[TestExecutor] Failed assertion - #{inspect(other)}")
  end

  # A mock with a `concurrency_limit` answers under a slot, held through the
  # script and the delay. `try`/`after` gives it back on an exception; a
  # killed process is `MockConcurrency`'s monitor's to clean up.
  defp execute_mock_response(test, request, tenant_id) do
    run_id = request |> Map.get(:auth_info) |> Simulated.of() |> Simulated.run_id()

    case MockConcurrency.acquire(test, MockConcurrency, run_id) do
      {:ok, slot, waited_us} ->
        try do
          {:ok, response} = build_and_delay_mock_response(test, request, tenant_id)
          {:ok, put_metadata(response, :queue_wait_us, waited_us)}
        after
          MockConcurrency.release(slot)
        end

      {:over_limit, reason, waited_us} ->
        Logger.debug("[TestExecutor] Mock #{test.name || test.id} over its limit: #{reason}")
        {:ok, over_limit_response(test, reason, waited_us)}
    end
  end

  # The answer of a real server that has run out of workers, not the mock's
  # own: no script, no delay, no stored headers. `Retry-After` is what a
  # client reads on the two statuses that mean "try later" (RFC 9110
  # 10.2.3, RFC 6585 4).
  @retry_after_statuses [429, 503]
  @over_limit_body "The mock's concurrency limit is reached.\n"

  defp over_limit_response(test, reason, waited_us) do
    status = Map.get(test, :over_limit_status) || 503

    headers =
      if status in @retry_after_statuses,
        do: %{"content-type" => "text/plain", "retry-after" => "1"},
        else: %{"content-type" => "text/plain"}

    test
    |> Map.merge(%{status_code: status, response_headers: headers, response_delay_ms: nil})
    |> build_mock_response(@over_limit_body)
    |> drop_body_for_status()
    |> put_metadata(:over_limit, reason)
    |> put_metadata(:queue_wait_us, waited_us)
  end

  # Execute the actual mock response (after assertions pass)
  defp build_and_delay_mock_response(test, request, tenant_id) do
    # Build response with streaming for file-backed bodies
    {:ok, response_body} = retrieve_response_body(test, tenant_id)

    # A response script (`MockScript`) runs on the stored response before
    # it is compressed: what it returns is the body that is served. Its
    # store access is read-only and leaves out stores marked secret
    # (`MockScript`'s `store`).
    response =
      test
      |> build_mock_response(response_body)
      |> MockScript.apply(test, request, tenant_id)
      |> drop_body_for_status()
      |> maybe_recompress(test, request)

    # The delay is slept once the answer is built, so a script's `delay`
    # (in the metadata, `MockScript`) replaces the stored one. The sleep is
    # MEASURED rather than assumed: Process.sleep/1 can overshoot under
    # scheduler pressure, and subtracting the configured value would bill
    # that overshoot as work.
    slept_us = sleep_for_response_delay(Map.get(response.metadata, :response_delay_ms))

    # Carried in metadata, which already flows back up to the timing code.
    {:ok, put_metadata(response, :response_delay_us, slept_us)}
  end

  @doc """
  Whether executing `test` can take a while: it is a mock with a response
  delay, a concurrency limit it may queue for, or a response script, whose
  `delay` is not known until it runs. A codec that serves other requests
  from the same process executes such a mock apart from them.
  """
  @spec mock_waits?(map()) :: boolean()
  def mock_waits?(%{type: type} = test) when type in [:mock, "mock"] do
    (Map.get(test, :response_delay_ms) || 0) > 0 or
      is_integer(Map.get(test, :concurrency_limit)) or
      Map.get(test, :response_script) not in [nil, ""]
  end

  def mock_waits?(_test), do: false

  @doc """
  What `test` (a mock, saved or not: the editor passes its working copy)
  would answer `request` with: its stored response with the response
  script applied (`MockScript`), for the editor's preview. Nothing is
  recorded, no assertion runs, the delay is not slept, the body is not
  re-compressed (the script writes no store in any case). A
  file-backed body comes back as `{:stream_file, path, size}`.
  """
  @spec preview_mock(map(), map(), String.t() | nil) :: {:ok, map()}
  def preview_mock(test, request, tenant_id) do
    {:ok, body} = retrieve_response_body(test, tenant_id)

    response =
      test
      |> build_mock_response(body)
      |> MockScript.apply(test, request, tenant_id, dry_run: true)
      |> drop_body_for_status()

    {:ok, response}
  end

  # A 1xx, a 204, a 205 and a 304 carry no content (RFC 9110 15.2,
  # 15.3.5, 15.3.6, 15.4.5), whatever the mock holds or its script returned:
  # both codecs frame what they are handed, so a body here would go out
  # with a Content-Length and be read by a keep-alive client as the start
  # of the next response. The pipelines' local answers drop it the same way
  # (`H1PoolForwarder.answer_has_body?/2`). Emptied before re-compression,
  # which would otherwise turn the empty body into a gzip frame.
  @bodyless_statuses [204, 205, 304]

  defp drop_body_for_status(%{status_code: status} = response)
       when status in 100..199 or status in @bodyless_statuses,
       do: %{response | body: <<>>}

  defp drop_body_for_status(response), do: response

  # A mock built from a response the recorder decompressed stores plaintext
  # and remembers the origin's coding in `response_content_encoding`. Re-apply
  # it here so the replay keeps the origin's framing — but only when the
  # client said it accepts that coding: an origin that only speaks gzip
  # answers a `br`-only client with identity, and so does the mock. A missing
  # Accept-Encoding is identity too (see `Compression.accepted?/2`).
  #
  # `negotiate` (opt-in, never prefilled) drops the fidelity rule and picks
  # whatever the client prefers, like a CDN in front of the origin would.
  # Ties go to gzip: brotli and zstd cost real CPU per serve, and browsers
  # list all of them on every request.
  #
  # The compressed bytes are a pure function of the stored body and the
  # coding, so they are computed once per test version and coding and served
  # from `MockCompressionCache` after that — compressing on every serve made a
  # 1 MB brotli mock cost about a second of scheduler time per hit, and a
  # file-backed body (which the executor otherwise streams off disk) was read
  # whole into the serving process every time. Brotli and zstd run at a
  # CDN-style level rather than their libraries' maximum: the first
  # compression of a large body still happens on a request's critical path.
  #
  # The body is materialized for compression (a file-backed body arrives as a
  # stream marker); both codecs frame from the final bytes, so the smaller
  # body needs no further bookkeeping — a stored `content-length` is dropped
  # with the stale `content-encoding`, since it describes the plaintext. A
  # failure to read or compress is logged and the body is served as stored —
  # a plaintext replay is a degraded replay, a broken one is not.
  # Candidate order is the list's own — `Compression.negotiate/2` breaks q-ties
  # by the first candidate, and `Compression.serve_time_encodings/0` is ordered
  # for exactly that.
  @negotiable_codings Compression.serve_time_encodings()
  @serve_compression_opts [brotli_quality: 5, zstd_level: 3]
  @reframed_headers ~w(content-encoding content-length transfer-encoding)

  # No content, no coding: a gzip of nothing is twenty bytes of body.
  defp maybe_recompress(%{body: <<>>} = response, _test, _request), do: response

  defp maybe_recompress(response, test, request) do
    case Map.get(test, :response_content_encoding) do
      "negotiate" ->
        case Compression.negotiate(accept_encoding_of(request), @negotiable_codings) do
          nil -> response
          coding -> recompress(response, test, coding)
        end

      encoding when is_binary(encoding) and encoding != "" ->
        if Compression.accepted?(accept_encoding_of(request), encoding) do
          recompress(response, test, encoding)
        else
          response
        end

      _ ->
        response
    end
  end

  defp accept_encoding_of(request) do
    HeaderUtils.get_header_case_insensitive(request[:headers] || %{}, "accept-encoding")
  end

  defp recompress(response, test, encoding) do
    case compressed_body(response.body, test, encoding) do
      {:ok, compressed} ->
        headers =
          response.headers
          |> Enum.reject(fn {name, _} ->
            String.downcase(to_string(name)) in @reframed_headers
          end)
          |> Map.new()
          |> Map.put("content-encoding", encoding)

        %{response | headers: headers, body: compressed}

      {:error, reason} ->
        Logger.warning(
          "[TestExecutor] Serving mock #{Map.get(test, :id)} uncompressed: " <>
            "#{encoding} re-compression failed: #{inspect(reason)}"
        )

        response
    end
  end

  # A scripted mock's body differs per serve, so it is compressed each time
  # rather than kept per test version.
  defp compressed_body(body, test, encoding) do
    if MockScript.scripted?(test),
      do: compress_uncached(body, encoding),
      else: compressed_body_cached(body, test, encoding)
  end

  defp compress_uncached(body, encoding) do
    with {:ok, bytes} <- materialize_body(body),
         do: Compression.compress(bytes, encoding, @serve_compression_opts)
  end

  defp compressed_body_cached(body, test, encoding) do
    key = MockCompressionCache.key(test, encoding)

    with :miss <- MockCompressionCache.fetch(key),
         {:ok, bytes} <- materialize_body(body),
         {:ok, compressed} <- Compression.compress(bytes, encoding, @serve_compression_opts) do
      MockCompressionCache.put(key, compressed)
      {:ok, compressed}
    else
      {:hit, compressed} -> {:ok, compressed}
      {:error, _reason} = error -> error
    end
  end

  defp materialize_body(nil), do: {:ok, <<>>}
  defp materialize_body(bytes) when is_binary(bytes), do: {:ok, bytes}

  defp materialize_body({:stream_file, path, _size}) do
    BodyStorage.retrieve_body(%{storage_type: :file, file_path: path})
  end

  defp materialize_body(other), do: {:error, {:unexpected_body, other}}

  defp sleep_for_response_delay(ms) when is_integer(ms) and ms > 0 do
    started = System.monotonic_time(:microsecond)
    Process.sleep(ms)
    System.monotonic_time(:microsecond) - started
  end

  defp sleep_for_response_delay(_ms), do: 0

  defp put_metadata(response, _key, 0), do: response

  defp put_metadata(response, key, value) do
    metadata = Map.get(response, :metadata) || %{}
    Map.put(response, :metadata, Map.put(metadata, key, value))
  end

  @doc """
  Executes an assert test - marks the request for assertion validation.

  Unlike mock tests which return a predefined response, assert tests allow
  the request to proceed normally to the target server. The response is then
  validated against the test's assertion criteria after it's received.

  Returns `{:assert_and_continue, info}` to signal the proxy to:
  1. Let the request proceed to the target server
  2. Mark the request with test info for later assertion evaluation
  3. Evaluate assertions after receiving the response

  The actual assertion evaluation happens in `evaluate_assertions_post_response/5`.
  """
  def execute_spy(test, request, tenant_id) do
    Logger.info("[TestExecutor] Marking request for spy test: #{test.name || test.id}")

    # Don't create execution here - it will be created in record_spy_execution
    # after we have the exchange ID and assertion results

    # Return info for the proxy to continue with the request.
    # `environment_id` lets evaluate_assertions_post_response/5 resolve
    # variable substitutions without reloading the test resource — the
    # streaming spy path consumes this directly so the hot path doesn't
    # hit Ash.get/2 at HEADERS-arrival time.
    # `redact_credentials` is the request's mark, copied here because this
    # map is all that is left of the request when the response arrives: the
    # codec hands it to `SpyInjection.evaluate/4`, which passes the mark on to
    # evaluate_assertions_post_response/6.
    {:spy_and_continue,
     %{
       test_id: test.id,
       test_name: test.name,
       assertions: test.assertions,
       environment_id: Map.get(test, :environment_id),
       tenant_id: tenant_id,
       request_snapshot: build_request_snapshot(request),
       redact_credentials: ExecutionRedaction.carries_credentials?(request)
     }}
  end

  @doc false
  # A spy's request assertions are edited in their own panel and stored under
  # "request", the same place a mock keeps them; the evaluator only walks
  # "assertions" and "groups", so the request structure joins the top level as
  # one more group. Request-type assertions written directly into the flat list
  # (older spies, and anything hand-authored) keep working untouched.
  def merge_request_assertions(%{"request" => %{} = request_structure} = assertions) do
    groups = Map.get(assertions, "groups", [])

    assertions
    |> Map.put("groups", groups ++ [request_structure])
    |> Map.delete("request")
  end

  def merge_request_assertions(assertions), do: assertions

  @doc """
  Evaluates assertions against the actual request and response.

  This is called AFTER the response is received from the target server.
  It evaluates all configured assertions and records the results without
  modifying the response sent to the client.

  ## Parameters

  - `test` - The test resource with assertion configuration
  - `request` - The request data map
  - `response` - The response data map (including status, headers, body, response_time_us)
  - `response_time_us` - The time taken to receive the response
  - `tenant_id` - The tenant ID for multi-tenancy
  - `opts` - `redact_credentials: true` for a request that carries
    credentials (an auth-profile token fetch). A `request` that still has the
    mark on its `auth_info` needs no option. The assertions are evaluated on
    the real request and response either way; the results returned and
    logged then hold verdicts without the values that were compared.

  ## Returns

  `{status, assertion_results, evaluation_duration}` tuple where:
  - status is :success or :failure
  - assertion_results is a map of assertion results
  - evaluation_duration is the time in microseconds

  The caller should handle recording the execution asynchronously to avoid blocking the response.
  """
  def evaluate_assertions_post_response(
        test,
        request,
        response,
        response_time_us,
        tenant_id,
        opts \\ []
      ) do
    start_time = System.monotonic_time(:microsecond)

    Logger.debug("[TestExecutor] Evaluating assertions for test: #{test.name || test.id}")

    # Add response time to response data for ResponseTimeAssertion
    response_with_time = Map.put(response, :response_time_us, response_time_us)

    response_with_body = with_body_fields(response_with_time)

    # Load variables for assertion substitution. The secret ones are named:
    # an assertion that takes one reports its reference, never its value
    # (`Evaluator.evaluate_single_assertion/5`).
    {variables, secret_keys} =
      VariableSubstitutor.load_variables_with_secrets(tenant_id, test.environment_id)

    # Evaluate all assertions using the Evaluator (with variable substitution)
    {status, assertion_results} =
      Evaluator.evaluate(
        # Registry schemas as live traffic reads them (`AssertionSchemas`).
        test.assertions
        |> merge_request_assertions()
        |> AssertionSchemas.resolve(tenant_id, :live),
        request,
        response_with_body,
        variables: variables,
        secret_keys: secret_keys,
        global_ignore_fields: tenant_assertion_ignore_patterns(tenant_id)
      )

    # Withheld before anything reads the results: the log lines below, the
    # `alternera-test-failure-reason` header the codec builds from the
    # return value, and the execution row all take them from here.
    assertion_results =
      if Keyword.get(opts, :redact_credentials, false) or
           ExecutionRedaction.carries_credentials?(request) do
        ExecutionRedaction.assertion_results(assertion_results)
      else
        assertion_results
      end

    evaluation_duration = System.monotonic_time(:microsecond) - start_time

    # Log results
    case status do
      :success ->
        Logger.info(
          "[TestExecutor] Assertion test PASSED: #{test.name || test.id} (#{evaluation_duration}µs)"
        )

      :failure ->
        Logger.warning(
          "[TestExecutor] Assertion test FAILED: #{test.name || test.id} " <>
            "(#{evaluation_duration}µs) - #{summarize_assertion_failures(assertion_results)}"
        )
    end

    # Return the results - caller should record asynchronously
    {status, assertion_results, evaluation_duration, test, request, response, tenant_id}
  end

  # Add body fields for ResponseBodyAssertion. The response from the proxy has
  # a :body field, but ResponseBodyAssertion expects :response_text_body or
  # :response_binary_body: text when the body is valid UTF-8, binary otherwise.
  defp with_body_fields(response) do
    case Map.get(response, :body) do
      body when body in [nil, false] ->
        response
        |> Map.put(:response_text_body, nil)
        |> Map.put(:response_binary_body, nil)

      body ->
        if String.valid?(body) do
          response
          |> Map.put(:response_text_body, body)
          |> Map.put(:response_binary_body, nil)
        else
          response
          |> Map.put(:response_text_body, nil)
          |> Map.put(:response_binary_body, body)
        end
    end
  end

  # A failing assertion used to log `inspect(assertion_results, pretty: true)`:
  # the whole result tree, including every `expected` body verbatim. On a mock
  # recorded from a large JSON response that is kilobytes of log per failing
  # request, at warning level, forever — the log line cost more than the request
  # did. Log what identifies the failure; the values live in the execution row.
  @max_logged_assertion_value 120

  @doc false
  def summarize_assertion_failures(results) do
    case failed_assertions(results) do
      [] ->
        "no failing assertion reported"

      failures ->
        "#{length(failures)} failed: " <> Enum.map_join(failures, "; ", &format_failure/1)
    end
  end

  # Walks groups as well as the top level, and tolerates both key styles: the
  # Evaluator returns atom keys, `format_assertion_results/1` string ones.
  # A group that failed with no failing leaf beneath it (a negated group
  # whose inner assertions all passed) is reported as the failure itself —
  # otherwise the line would claim "no failing assertion reported".
  defp failed_assertions(node) when is_map(node) do
    own =
      node
      |> assertion_field(:assertions)
      |> Enum.filter(&failed_assertion?/1)

    nested =
      node
      |> assertion_field(:groups)
      |> Enum.flat_map(&failed_assertions/1)

    case own ++ nested do
      [] when is_map(node) ->
        if failed_assertion?(node), do: [group_failure(node)], else: []

      failures ->
        failures
    end
  end

  defp failed_assertions(_results), do: []

  defp group_failure(node) do
    negated? = assertion_value(node, :not) == true
    combinator = assertion_value(node, :combinator) || "and"

    %{
      assertion_type: "group",
      operator: if(negated?, do: "not #{combinator}", else: combinator),
      reason:
        if(negated?,
          do: "negated group failed: every inner assertion passed",
          else: "group failed with no failing inner assertion"
        )
    }
  end

  defp assertion_field(node, key) do
    case Map.get(node, key) || Map.get(node, to_string(key)) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp failed_assertion?(assertion) when is_map(assertion),
    do: Map.get(assertion, :passed, Map.get(assertion, "passed", true)) == false

  defp failed_assertion?(_assertion), do: false

  defp format_failure(assertion) do
    type = assertion_value(assertion, :assertion_type) || assertion_value(assertion, :type)
    operator = assertion_value(assertion, :operator)
    id = assertion_value(assertion, :assertion_id)

    said =
      if to_string(type) in @logged_reason_types,
        do: assertion_value(assertion, :reason) || assertion_value(assertion, :details),
        else: id && "(assertion #{id})"

    [type, operator, said]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.map_join(" ", &truncate_logged_value/1)
  end

  defp assertion_value(assertion, key),
    do: Map.get(assertion, key) || Map.get(assertion, to_string(key))

  defp truncate_logged_value(value) when is_binary(value) do
    if String.length(value) > @max_logged_assertion_value do
      String.slice(value, 0, @max_logged_assertion_value) <> "…"
    else
      value
    end
  end

  defp truncate_logged_value(value), do: value |> inspect() |> truncate_logged_value()

  # Tenant-wide assertion ignore paths, read from the settings ETS cache so the
  # assertion hot path never costs a tenant load. An unloaded cache or a tenant
  # with none configured both mean "no global rules", which is the strict
  # behaviour this feature started from.
  @doc false
  def tenant_assertion_ignore_patterns(nil), do: []

  def tenant_assertion_ignore_patterns(tenant_id) do
    tenant_id
    |> Alternera.SettingsCache.get_settings()
    |> Map.get(:assertion_ignored_field_patterns, [])
  end

  @doc """
  Creates assertion test execution in the database with evaluation results.
  Called after evaluate_assertions_post_response when we have all the data.

  The exchange_id parameter is optional - if provided, links the execution to the HTTP exchange.
  """
  def record_assertion_execution(
        _test,
        request,
        response,
        status,
        assertion_results,
        evaluation_duration,
        tenant_id,
        exchange_id \\ nil
      ) do
    # Get test info from the request
    spy_test_info = get_in(request, [:spy_test_info]) || %{}
    test_id = spy_test_info[:test_id]
    request_snapshot = spy_test_info[:request_snapshot]

    if is_nil(test_id) do
      Logger.warning("[TestExecutor] No test_id found in request for spy execution")
      nil
    else
      # Build response snapshot from actual response received
      response_snapshot = build_actual_response_snapshot(response)

      execution_data = %{
        tenant_id: tenant_id,
        test_id: test_id,
        http_exchange_id: exchange_id,
        match_type: :conditions,
        # match_type says HOW the test was matched (header vs conditions);
        # which ENGINE matched it rides here, since the attribute is a plain
        # map and needs no migration. nil on paths that never saw a match.
        matched_conditions: match_context_map(spy_test_info),
        execution_type: :spy,
        execution_result: if(status == :success, do: :success, else: :failure),
        assertion_results: assertion_results,
        matching_duration_us: spy_test_info[:matching_duration_us] || 0,
        execution_duration_us: evaluation_duration,
        request_snapshot: request_snapshot,
        response_snapshot: response_snapshot
      }

      # Once, for the row and the broadcast.
      execution_data = TestExecutionRecorder.redact(execution_data)

      case TestExecutionRecorder.create(execution_data) do
        {:ok, execution_id} ->
          execution_map = TestExecutionRecorder.build_execution_map(execution_data, execution_id)

          Logger.debug(
            "[TestExecutor] Created assertion execution: #{execution_id} with result: #{execution_data.execution_result}, exchange_id: #{exchange_id || "nil"}"
          )

          broadcast_execution_result(execution_map, tenant_id)
          execution_id

        {:error, error} ->
          Logger.error("[TestExecutor] Failed to create assertion execution: #{inspect(error)}")
          nil
      end
    end
  end

  # Private functions

  # Retrieve response body for sending to client
  # For file-backed bodies, returns {:stream_file, path, size} to enable streaming
  # without loading the full file into memory. The proxy will stream in 64KB chunks.
  #
  # Public for tests: whether a mock serves its bytes, a file handle, or
  # silently nothing depends on the storage fields lining up across the
  # resource, the compiler and this function.
  #
  # `tenant_id` is the tenant the mock is being served for; a file-backed body
  # must lie in that tenant's storage. nil (tests calling this directly)
  # falls back to the storage-root check.
  @doc false
  def retrieve_response_body(test, tenant_id \\ nil) do
    # Map.get, not dot access: a COMPILED mock arrives as a plain map of the
    # baked response fields and has no :response_storage_type key at all, so
    # `test.response_storage_type` raised KeyError instead of falling into
    # the nil branch below (which exists for exactly this "not stamped" case).
    case Map.get(test, :response_storage_type) do
      :inline_text ->
        {:ok, Map.get(test, :response_text_body) || ""}

      :inline_binary ->
        {:ok, Map.get(test, :response_binary_body) || ""}

      :file ->
        file_backed_body(test, tenant_id)

      nil ->
        # No storage type stamped. A streaming/bridge-recorded exchange stores
        # its body inline in `response_text_body` but historically left
        # `response_storage_type` nil — keying purely on the storage type then
        # serves an EMPTY body for a mock that actually has one. Fall back to
        # whatever inline body is present.
        {:ok, inline_body_fallback(test)}

      _ ->
        Logger.warning("Unknown storage type: #{inspect(Map.get(test, :response_storage_type))}")
        {:ok, inline_body_fallback(test)}
    end
  end

  # File-backed bodies are handed back as a stream indicator so the proxy can
  # send them in chunks instead of loading the whole file into memory.
  defp file_backed_body(test, tenant_id) do
    path = Map.get(test, :response_body_file_path)

    cond do
      is_nil(path) ->
        {:ok, ""}

      # The column is writable over the API, so re-check containment here:
      # this value is about to be streamed verbatim to the client.
      not body_file_allowed?(path, tenant_id) ->
        Logger.error(
          "[TestExecutor] Test #{Map.get(test, :id)} references a body file outside " <>
            "tenant #{inspect(tenant_id)}'s storage, refusing to serve it: #{path}"
        )

        {:ok, ""}

      true ->
        size = Map.get(test, :response_body_size) || get_file_size(path)
        {:ok, {:stream_file, path, size}}
    end
  end

  # The compiled mock does not carry its tenant, so the serving tenant is
  # passed down instead; `Testing.Test` already refuses to store a path
  # outside it, this covers rows written before that check.
  defp body_file_allowed?(path, tenant_id) when is_binary(tenant_id),
    do: BodyStorage.within_tenant_storage?(path, tenant_id)

  defp body_file_allowed?(path, _tenant_id), do: BodyStorage.within_storage_root?(path)

  # Recover an inline body when `response_storage_type` is missing/unknown:
  # prefer text, then binary, else empty.
  defp inline_body_fallback(test) do
    text = Map.get(test, :response_text_body)
    binary = Map.get(test, :response_binary_body)

    cond do
      is_binary(text) and text != "" ->
        text

      is_binary(binary) and binary != "" ->
        binary

      true ->
        ""
    end
  end

  defp get_file_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      {:error, _} -> 0
    end
  end

  # Retrieve full response body (loads file into memory)
  # Used for snapshots where we need actual content for display
  defp retrieve_response_body_for_snapshot(test, tenant_id) do
    # See retrieve_response_body/1: compiled mocks are plain maps without a
    # :response_storage_type key, so dot access would raise here too.
    case Map.get(test, :response_storage_type) do
      :inline_text ->
        {:ok, Map.get(test, :response_text_body) || ""}

      :inline_binary ->
        {:ok, Map.get(test, :response_binary_body) || ""}

      :file ->
        path = Map.get(test, :response_body_file_path)

        cond do
          is_nil(path) ->
            {:ok, ""}

          not body_file_allowed?(path, tenant_id) ->
            Logger.error(
              "[TestExecutor] Test #{Map.get(test, :id)} snapshot skipped a body file outside " <>
                "tenant #{inspect(tenant_id)}'s storage: #{path}"
            )

            {:ok, ""}

          true ->
            BodyStorage.retrieve_body(%{storage_type: :file, file_path: path})
        end

      _ ->
        # nil/unknown: recover an inline body if one was stored without a
        # stamped storage type (streaming/bridge-recorded mocks).
        {:ok, inline_body_fallback(test)}
    end
  end

  defp build_mock_response(test, body) do
    # Every field here uses Map.get: a COMPILED mock arrives as a plain map of
    # baked response fields, so :conditions, :created_from_request_id and
    # :inserted_at are simply absent — dot access raised KeyError on them.
    conditions = Map.get(test, :conditions)
    original_url = extract_url_from_conditions(conditions)
    original_method = extract_method_from_conditions(conditions)

    %{
      status_code: Map.get(test, :status_code) || 200,
      headers: Map.get(test, :response_headers) || %{},
      body: body,
      # Metadata about the test
      metadata: %{
        test_id: Map.get(test, :id),
        test_name: Map.get(test, :name),
        test_type: :mock,
        original_request_id: Map.get(test, :created_from_request_id),
        original_url: original_url,
        original_method: original_method,
        original_timestamp: Map.get(test, :inserted_at),
        mocked_at: DateTime.utc_now(),
        response_delay_ms: Map.get(test, :response_delay_ms)
      }
    }
  end

  # What the concurrency limit did to this request, for a client's test to
  # assert on: the queue_full or queue_timeout that refused it, and the
  # milliseconds it queued.
  defp put_concurrency_headers(headers, metadata) do
    headers =
      case metadata[:over_limit] do
        nil -> headers
        reason -> Map.put(headers, "Alternera-Test-Over-Limit", to_string(reason))
      end

    case metadata[:queue_wait_us] do
      nil -> headers
      us -> Map.put(headers, "Alternera-Test-Queue-Ms", to_string(div(us, 1000)))
    end
  end

  defp extract_url_from_conditions(conditions) when is_map(conditions) do
    # Find URL condition and extract pattern
    Enum.find_value(conditions, nil, fn {_key, condition} ->
      if is_map(condition) && condition["type"] == "url" do
        condition["pattern"]
      else
        nil
      end
    end)
  end

  defp extract_url_from_conditions(_), do: nil

  defp extract_method_from_conditions(conditions) when is_map(conditions) do
    # Find method condition and extract value
    Enum.find_value(conditions, nil, fn {_key, condition} ->
      if is_map(condition) && condition["type"] == "method" do
        condition["value"]
      else
        nil
      end
    end)
  end

  defp extract_method_from_conditions(_), do: nil

  # Evaluate request assertions for mock tests
  defp evaluate_request_assertions(_test, _request, assertions)
       when assertions == %{} or assertions == nil or assertions == [] do
    # No assertions configured, pass automatically
    {:ok, []}
  end

  defp evaluate_request_assertions(test, request, assertions) when is_list(assertions) do
    # Flat list of assertions
    results =
      Enum.map(assertions, fn assertion ->
        evaluate_single_request_assertion(test, request, assertion)
      end)

    failed = Enum.filter(results, fn {status, _} -> status == :failed end)

    if Enum.empty?(failed) do
      {:ok, results}
    else
      {:error, failed}
    end
  end

  defp evaluate_request_assertions(test, request, assertion_structure)
       when is_map(assertion_structure) do
    # This is an AssertionBuilder structure with combinator, assertions, groups
    # Flatten it to a simple list of assertions
    flat_assertions = flatten_assertion_structure(assertion_structure)
    evaluate_request_assertions(test, request, flat_assertions)
  end

  # Flatten AssertionBuilder structure to a simple list of assertions
  defp flatten_assertion_structure(structure) when is_map(structure) do
    # Get assertions at this level
    assertions = Map.get(structure, "assertions", [])

    # Get groups if they exist (for full AssertionBuilder structure)
    groups = Map.get(structure, "groups", [])

    # Recursively flatten all groups
    group_assertions =
      Enum.flat_map(groups, fn group ->
        flatten_assertion_structure(group)
      end)

    assertions ++ group_assertions
  end

  defp flatten_assertion_structure(_), do: []

  # Evaluate a single request assertion
  defp evaluate_single_request_assertion(_test, request, assertion) do
    assertion_type = Map.get(assertion, "type")

    case get_evaluator_module(assertion_type) do
      nil ->
        {:failed,
         %{
           type: assertion_type,
           operator: Map.get(assertion, "operator"),
           reason: "Unknown assertion type: #{assertion_type}"
         }}

      module ->
        run_assertion_evaluation(module, assertion, request, assertion_type)
    end
  end

  defp get_evaluator_module("request_header"), do: RequestHeaderAssertion
  defp get_evaluator_module("request_body"), do: RequestBodyAssertion
  defp get_evaluator_module("request_method"), do: RequestMethodAssertion
  defp get_evaluator_module("request_query"), do: RequestQueryAssertion
  defp get_evaluator_module(_), do: nil

  defp run_assertion_evaluation(module, assertion, request, assertion_type) do
    case module.evaluate(assertion, request, %{}) do
      {:ok, message} ->
        {:passed,
         %{
           type: assertion_type,
           operator: Map.get(assertion, "operator"),
           message: message
         }}

      {:error, reason} ->
        {:failed,
         %{
           type: assertion_type,
           operator: Map.get(assertion, "operator"),
           reason: reason,
           config: assertion
         }}
    end
  end

  # Build 400 Bad Request response for failed assertions
  # Removed: build_assertion_failure_response - no longer needed since we always return mock response

  defp record_execution(
         test,
         request,
         match_info,
         result,
         matching_duration,
         execution_duration,
         tenant_id,
         match_context
       ) do
    # Extract scenario_execution_id from headers if present (when triggered by scenario)
    headers = request[:headers] || %{}
    scenario_execution_id = Map.get(headers, "ALTERNERA-SCENARIO-EXECUTION-ID")

    match_fields = execution_match_fields(match_info, matching_duration, match_context)

    execution_data = %{
      tenant_id: tenant_id,
      test_id: test.id,
      http_exchange_id: request[:id],
      scenario_execution_id: scenario_execution_id,
      match_type: match_fields.match_type,
      matched_conditions: match_fields.matched_conditions,
      execution_type: test.type,
      execution_result: determine_execution_result(result),
      matching_duration_us: matching_duration,
      execution_duration_us: execution_duration,
      request_snapshot: build_request_snapshot(request),
      redaction: redaction_scope(request, tenant_id)
    }

    # Add response snapshot for mock tests
    execution_data =
      if test.type == :mock do
        Map.put(execution_data, :response_snapshot, build_response_snapshot(test, tenant_id))
      else
        execution_data
      end

    # Add assertion results if this was a spy
    execution_data =
      case result do
        {:spy, _status, assertion_results} ->
          Map.put(execution_data, :assertion_results, assertion_results)

        _ ->
          execution_data
      end

    # Once, for the row and the broadcast, and not in the buffer's process.
    execution_data = TestExecutionRecorder.redact(execution_data)

    # Broadcast callback invoked after bulk insert completes
    broadcast_fn = fn record_id, exec_data ->
      execution_map = TestExecutionRecorder.build_execution_map(exec_data, record_id)
      Logger.debug("[TestExecutor] Recorded test execution: #{record_id}")
      broadcast_execution_result(execution_map, tenant_id)
    end

    if scenario_execution_id do
      # Scenario request - record synchronously so verify steps can find the
      # execution. Runs inline on the connection process, so it must not sleep
      # on a struggling database — create/2 does not retry by default.
      case TestExecutionRecorder.create(execution_data) do
        {:ok, execution_id} ->
          broadcast_fn.(execution_id, execution_data)

        {:error, error} ->
          Logger.error("[TestExecutor] Failed to record execution: #{inspect(error)}")
      end
    else
      # Normal request - batch via buffer to reduce DB pool pressure
      TestExecutionBuffer.record_async(execution_data, broadcast_fn)
    end
  end

  defp determine_execution_result(result) do
    case result do
      {:ok, _} -> :success
      {:spy, :success, _} -> :success
      {:spy, :failure, _} -> :failure
      {:error, _} -> :error
      {:error, _, _} -> :error
      _ -> :error
    end
  end

  # What the exchange's own row is redacted by: the tenant's lists and, as
  # the codec put them on the request (`directives`), those of the matched
  # Configuration steps.
  defp redaction_scope(request, tenant_id),
    do: DataRedactor.scope(tenant_id, request[:directives] || %{})

  # Create a TestExecution record for mock tests with request assertions
  defp create_mock_test_execution(
         test,
         request,
         tenant_id,
         assertion_results,
         status,
         match_context,
         execution_duration_us
       ) do
    # Convert status atom to execution_result atom
    execution_result =
      case status do
        :success -> :success
        :failed -> :failure
        :failure -> :failure
        :error -> :error
        _ -> :error
      end

    # Extract scenario_execution_id from headers if present (when triggered by scenario)
    headers = request[:headers] || %{}
    scenario_execution_id = Map.get(headers, "ALTERNERA-SCENARIO-EXECUTION-ID")

    execution_data = %{
      tenant_id: tenant_id,
      test_id: test.id,
      http_exchange_id: request[:id],
      scenario_execution_id: scenario_execution_id,
      match_type: :conditions,
      # Which ENGINE matched (compiled vs interpreted), stored in this
      # existing map attribute so no migration is needed.
      matched_conditions: match_context_map(match_context),
      execution_type: :mock,
      execution_result: execution_result,
      assertion_results: format_assertion_results(assertion_results),
      matching_duration_us: Map.get(match_context, :matching_duration_us) || 0,
      execution_duration_us: execution_duration_us,
      request_snapshot: build_request_snapshot(request),
      # Built here rather than by the caller so the (common) 0-assertion mock,
      # which never reaches this function, never pays for it.
      response_snapshot: build_response_snapshot(test, tenant_id),
      redaction: redaction_scope(request, tenant_id)
    }

    # Once, for the row and the broadcast.
    execution_data = TestExecutionRecorder.redact(execution_data)

    # Runs inline on the connection process, and this execution_id is folded
    # into the mock response the client is waiting for. Same rule as
    # record_mock_execution/7 above — nothing here may cost the client the
    # mock, and a retry ladder would cost it latency instead. create/2 does
    # not retry by default.
    case TestExecutionRecorder.create(execution_data) do
      {:ok, execution_id} ->
        execution_map = TestExecutionRecorder.build_execution_map(execution_data, execution_id)

        Logger.debug(
          "[TestExecutor] Created mock test execution: #{execution_id} with #{length(assertion_results)} assertion results"
        )

        broadcast_execution_result(execution_map, tenant_id)
        execution_id

      {:error, error} ->
        Logger.error("[TestExecutor] Failed to create mock test execution: #{inspect(error)}")
        nil
    end
  end

  # Format assertion results for storage
  # Convert list of assertion tuples to the same structure as Evaluator returns
  defp format_assertion_results(results) when is_list(results) do
    formatted_assertions =
      Enum.map(results, fn
        {:passed, details} when is_map(details) ->
          {:ok,
           %{
             "type" => "assertion",
             "assertion_type" => Map.get(details, :type),
             "operator" => Map.get(details, :operator),
             "passed" => true,
             "enabled" => true,
             "description" => "",
             "assertion_id" =>
               Map.get(details, :assertion_id) || get_in(details, [:config, "id"]) ||
                 Uniq.UUID.uuid7(),
             "message" => Map.get(details, :message)
           }}

        {:failed, details} when is_map(details) ->
          {reason, expected, actual} = failure_detail_fields(details)

          {:error,
           %{
             "type" => "assertion",
             "assertion_type" => Map.get(details, :type),
             "operator" => Map.get(details, :operator),
             "passed" => false,
             "enabled" => true,
             "description" => "",
             "assertion_id" =>
               Map.get(details, :assertion_id) || get_in(details, [:config, "id"]) ||
                 Uniq.UUID.uuid7(),
             "expected" => expected,
             "actual" => actual,
             "reason" => reason
           }}

        other ->
          {:error,
           %{
             "type" => "assertion",
             "passed" => false,
             "enabled" => true,
             "description" => "",
             "assertion_id" => Uniq.UUID.uuid7(),
             "error" => inspect(other)
           }}
      end)

    passed_count = Enum.count(formatted_assertions, fn {status, _} -> status == :ok end)
    failed_count = Enum.count(formatted_assertions, fn {status, _} -> status == :error end)

    assertion_list = Enum.map(formatted_assertions, fn {_, details} -> details end)

    # Return in the same format as Evaluator.evaluate (with string keys for JSON)
    %{
      "type" => "group",
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "total" => length(results),
      "passed" => passed_count > 0,
      "failed_count" => failed_count,
      "passed_count" => passed_count,
      "assertions" => assertion_list,
      "groups" => []
    }
  end

  defp format_assertion_results(_), do: %{}

  # Assertion evaluators report a failure reason as either a string or a MAP
  # (`RequestBodyAssertion` returns `%{reason:, expected:, actual:}` for a JSON
  # diff). Flatten the map here so `"reason"` is always a string: it is rendered
  # straight into HEEx in the exchange details and the Executions tab, and a map
  # there raises `Protocol.UndefinedError` at render time.
  defp failure_detail_fields(details) do
    case Map.get(details, :reason) do
      nested when is_map(nested) ->
        # `Map.get/3`, not `||`: an assertion whose expected (or actual) value
        # is literally `false` would fall through and render blank.
        {nested_field(nested, :reason),
         Map.get(details, :expected, nested_field(nested, :expected)),
         Map.get(details, :actual, nested_field(nested, :actual))}

      reason ->
        {reason, Map.get(details, :expected), Map.get(details, :actual)}
    end
  end

  # Same `false` trap as above: fetch, don't `||`.
  defp nested_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, to_string(key))
    end
  end

  defp build_request_snapshot(request) do
    body = request[:body]

    snapshot = %{
      method: request[:method],
      path: request[:path],
      host: request[:host],
      query_string: request[:query_string],
      headers: sanitize_headers(request[:headers] || %{}),
      body: truncate_body_for_snapshot(body),
      body_truncated: is_binary(body) && byte_size(body) > 10_000,
      body_redacted: false,
      timestamp: DateTime.utc_now()
    }

    # The body of a request that carries credentials is where they are. The
    # snapshot keeps what identifies the request and says why the body is
    # missing; `TestExecutionRecorder` reads the same flag to withhold the
    # rest of the execution's values.
    if ExecutionRedaction.carries_credentials?(request) do
      ExecutionRedaction.request_snapshot(snapshot)
    else
      snapshot
    end
  end

  defp sanitize_headers(headers) do
    # Remove sensitive headers from snapshot
    headers
    |> Map.drop(["authorization", "Authorization", "cookie", "Cookie"])
    |> Map.take(["user-agent", "User-Agent", "content-type", "Content-Type", "accept", "Accept"])
  end

  # Build a snapshot of the mock response at execution time
  defp build_response_snapshot(test, tenant_id) do
    # Retrieve body for snapshot (loads full file, not streaming)
    body =
      case retrieve_response_body_for_snapshot(test, tenant_id) do
        {:ok, body} -> truncate_body_for_snapshot(body)
        {:error, _} -> nil
      end

    %{
      status_code: test.status_code || 200,
      headers: normalize_headers_from_db(test.response_headers || %{}),
      body: body,
      body_truncated: body_needs_truncation?(test, tenant_id),
      timestamp: DateTime.utc_now()
    }
  end

  # Truncate body for snapshot storage (limit to 10KB for readability)
  # Handles binary data that may contain null bytes (not valid in PostgreSQL text columns)
  defp truncate_body_for_snapshot(nil), do: nil
  defp truncate_body_for_snapshot(""), do: ""

  defp truncate_body_for_snapshot(body) when is_binary(body) do
    max_size = 10_000

    # Check if body contains null bytes or is not valid UTF-8 (binary data)
    if contains_null_bytes?(body) or not String.valid?(body) do
      # For binary data, store a placeholder with size info
      "[Binary data: #{byte_size(body)} bytes]"
    else
      if byte_size(body) > max_size do
        String.slice(body, 0, max_size) <> "\n... [truncated]"
      else
        body
      end
    end
  end

  defp contains_null_bytes?(binary) do
    :binary.match(binary, <<0>>) != :nomatch
  end

  defp body_needs_truncation?(test, tenant_id) do
    case retrieve_response_body_for_snapshot(test, tenant_id) do
      {:ok, body} when is_binary(body) -> byte_size(body) > 10_000
      _ -> false
    end
  end

  # Build a snapshot of the actual response received from target server (for spy/probe tests)
  defp build_actual_response_snapshot(nil), do: %{}

  defp build_actual_response_snapshot(response) when is_map(response) do
    body = Map.get(response, :body) || Map.get(response, "body")
    headers = Map.get(response, :headers) || Map.get(response, "headers") || %{}

    status_code =
      Map.get(response, :status_code) || Map.get(response, "status_code") ||
        Map.get(response, :status) || Map.get(response, "status")

    %{
      status_code: status_code,
      headers: normalize_response_headers(headers),
      body: truncate_body_for_snapshot(body),
      body_truncated: is_binary(body) && byte_size(body) > 10_000,
      response_time_us:
        Map.get(response, :response_time_us) || Map.get(response, "response_time_us"),
      timestamp: DateTime.utc_now()
    }
  end

  # Normalize headers for storage - handles different header formats
  defp normalize_response_headers(headers) when is_map(headers), do: headers

  defp normalize_response_headers(headers) when is_list(headers) do
    Enum.into(headers, %{}, fn
      {k, v} when is_list(v) -> {to_string(k), Enum.join(v, ", ")}
      {k, v} -> {to_string(k), to_string(v)}
    end)
  end

  defp normalize_response_headers(_), do: %{}

  @doc """
  Creates a Response struct from the test response data.
  """
  def create_response(test_response) do
    %Response{
      status: test_response.status_code,
      headers: prepare_response_headers(test_response),
      body: test_response.body,
      private: %{}
    }
  end

  @doc """
  Creates an error response for test failures.
  """
  def create_error_response(status_code, error_message, test_id \\ nil) do
    body =
      Jason.encode!(%{
        error: error_message,
        test_id: test_id,
        timestamp: DateTime.utc_now()
      })

    %Response{
      status: status_code,
      headers: %{
        "content-type" => ["application/json"],
        "alternera-test-error" => ["true"]
      },
      body: body,
      private: %{}
    }
  end

  defp prepare_response_headers(test_response) do
    # Start with original headers and normalize them
    original_headers =
      test_response.headers
      |> normalize_headers_from_db()
      |> Kernel.||(%{})

    # Add test metadata headers (test-id is the test definition UUID)
    metadata_headers = %{
      "Alternera-Test-Executed" => "true",
      "Alternera-Test-Id" => to_string(test_response.metadata.test_id),
      "Alternera-Test-Type" => to_string(test_response.metadata.test_type),
      "Alternera-Test-Executed-At" => to_string(test_response.metadata.mocked_at)
    }

    # Add test name if present
    metadata_headers =
      if test_response.metadata.test_name do
        Map.put(metadata_headers, "Alternera-Test-Name", test_response.metadata.test_name)
      else
        metadata_headers
      end

    # Add seq header if present in original request
    metadata_headers =
      if test_response.metadata[:test_seq] do
        Map.put(metadata_headers, "Alternera-Test-Seq", test_response.metadata.test_seq)
      else
        metadata_headers
      end

    # Add assertion result only for mocks that have assertions (test_execution_id is set).
    # Name matches the spy paths (`SpyInjection.build_header_lines/4`,
    # `H2HolderCodec.inject_spy_result_headers/4`) so a consumer can read one
    # header for both test types. Was `Alternera-Assert-Result`.
    metadata_headers =
      if test_response.metadata[:test_execution_id] do
        result = if test_response.metadata.assertion_failed, do: "failure", else: "success"
        Map.put(metadata_headers, "Alternera-Test-Result", result)
      else
        metadata_headers
      end

    # Add delay if configured
    metadata_headers =
      if test_response.metadata.response_delay_ms do
        Map.put(
          metadata_headers,
          "Alternera-Test-Delay-Ms",
          to_string(test_response.metadata.response_delay_ms)
        )
      else
        metadata_headers
      end

    metadata_headers = put_concurrency_headers(metadata_headers, test_response.metadata)

    # Merge headers
    Map.merge(original_headers, metadata_headers)
    |> Enum.map(fn {k, v} ->
      {k, List.wrap(v)}
    end)
    |> Enum.into(%{})
  end

  # Normalize headers from database format to simple key-value pairs.
  # Handles both old structured format (with "name", "value", "enabled" keys)
  # and simple key-value format.
  defp normalize_headers_from_db(headers) when is_map(headers) do
    # Check if headers are in structured format (values are maps with "name" key)
    is_structured =
      headers
      |> Map.values()
      |> Enum.any?(fn v -> is_map(v) && Map.has_key?(v, "name") end)

    if is_structured do
      # Convert structured format to flat map
      headers
      |> Map.values()
      |> Enum.filter(fn header ->
        # Only include enabled headers
        Map.get(header, "enabled", true) == true
      end)
      |> Enum.map(fn header ->
        {Map.get(header, "name", ""), Map.get(header, "value", "")}
      end)
      |> Enum.reject(fn {name, _value} -> name == "" end)
      |> Map.new()
    else
      # Already in flat format, return as-is
      headers
    end
  end

  defp normalize_headers_from_db(_), do: %{}

  defp get_request_header_case_insensitive(request, header_name) do
    headers = request[:headers] || %{}
    HeaderUtils.get_header_case_insensitive(headers, header_name)
  end
end
