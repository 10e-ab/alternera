defmodule Alternera.Pipelines.TestRun do
  @moduledoc """
  Runs one pipeline test (spec 067): a saved request through the tenant's
  pipelines as live traffic takes it, with everything outside the
  pipelines answered from the test's stubs, in-process.

  The request side is the live cascade (`Evaluator.run_cascade/3`): the
  pipelines' priority order, `Pipelines.Matcher`, the continue rules, On
  error and the response cache's lookup. The body phases and the response
  side are `Runner.run_body/6` and `Runner.run_response/3` over the
  pipelines the cascade applied, as the codecs run them. Where the cascade
  would reach the upstream, the test's upstream stub answers; where a
  Request step would call, its call stub answers (`Runner`'s
  `recorded_output/3`, one stub per call in order, `no_stub` when none is
  left). The run is a dry run on a private store (`Store.Scope`): it
  opens no connection, fetches no token (Authorize names its profile),
  records no exchange or execution and never reads or writes the
  tenant's stores. Every secret reference stays a reference
  (`WireSecrets.unstamp_term/1`).

  `run/3` takes the test as a map:

    * `owner_id` — the pipeline the test belongs to;
    * `input` — `%{method, url, headers, body}`, the request as the client
      sent it (`headers` a map, `body` a binary or nil);
    * `upstream` — the upstream's answer as it sent it, nil when the
      exchange never reached it: a map with a recorded exchange's fields
      (`status_code`, `response_headers`, the response body columns);
      or a function that is given the request the pipelines forwarded and
      answers with such a map or nil;
    * `calls` — the call stubs, each such a map with `pipeline_id`,
      `step_id` and `ordinal` (0 for the step's first call);
    * `call_answers` — in place of `calls`, a function that answers a call
      by what it is, whichever step makes it (`Testing.RecordedAnswers`);
    * `alone?` — true to run the owner alone, not the tenant's other
      pipelines before or after it. The ones it calls are still found;
    * `seed` — `[%{store, key, value, age_ms, ttl_ms}]`, the private store
      before the run;
    * `expectations` — compared by `TestRun.Compare` (nil: none);
    * `ignore_fields` — body paths left out of every body comparison (the
      test's and the tenant's ignore rules).

  and the tenant's pipelines in stored form, disabled ones included (the
  editor passes the owner's draft in place of its saved version). The
  result is contracts/run-result.md's.

  A call test (`call?/1`, `input.kind` `"call"`) runs its owner as another
  pipeline calls it: its `input` adds `inputs`, the values the call is
  passed, and `context`, the context it sees, and its request is the one
  the call runs on. The cascade is only the owner's caller
  (`CallHarness`), so the owner runs whether a request would match it or
  not, a private one above all, whose tests are all call tests. The run
  observes the call (`call`: `outcome` `:returned`, `:answered` or
  `:failed`, its `result` or `error`, and the request it was `given`), and
  the request as the call left it is the request the request checks read:
  no request goes upstream from a call.
  """

  require Logger

  alias Alternera.HeaderUtils
  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.CallHarness
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.Constructs.Async
  alias Alternera.Pipelines.Evaluator
  alias Alternera.Pipelines.Matcher
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.StepWatchdog
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.Store.Sweeper
  alias Alternera.Pipelines.TestRun.Compare
  alias Alternera.Pipelines.TestRun.Spy
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.RecordedBody
  alias Alternera.Proxy.Streaming.BodyRewrite
  alias Alternera.Proxy.Streaming.BodyRewrite.Unheld
  alias Alternera.Proxy.Streaming.LocalAnswer
  alias Alternera.Settings

  @default_timeout_ms 30_000

  @type outcome ::
          :passed | :failed | :stopped_matching | :answered_by_another | :disabled | :error

  @type result :: %{
          outcome: outcome(),
          detail: map(),
          assertion_results: map() | nil,
          observed: map() | nil,
          duration_us: non_neg_integer(),
          timings: timings() | nil,
          pipeline_version_id: String.t() | nil
        }

  @typedoc """
  Where a run's time went, in microseconds, measured in the run's task:
  `setup_us` seeding the private store, reading the call stubs (and
  preparing the pipelines they belong to, for the whole run) and
  building the request; `match_us` matching the pipelines the cascade
  tried (`Pipelines.Matcher`); `prepare_us` preparing the ones that
  matched; `request_us` their request head phase; `request_body_us` the
  request body phase (where a flow whose steps read the body runs them);
  `response_us` the upstream stub and the response side (head and body);
  `collect_us` reading back what the run did (its call's answer, its
  store writes); `assert_us` comparing the run
  with the test's expectations. A run that stopped while setting up has
  `setup_us` alone, and one stopped at its cap or crashed none
  (`timings` nil). What `duration_us` holds beyond their sum is the run's
  own cost: its task, its private store dropped.
  """
  @type timings :: %{optional(atom()) => non_neg_integer()}

  @doc """
  Runs `test` against `pipelines` (stored form) of `opts[:tenant_id]`.
  Options: `:tenant_id` (required), `:timeout_ms` (default
  #{@default_timeout_ms}, at most half of `Store.Sweeper.stale_scope_ms/0`,
  so the sweeper never drops a running test's store), `:pipeline_version_id` (recorded on the
  result), `:body_transformations_enabled` and `:body_cap` (default the
  tenant's settings).
  """
  @spec run(map(), [map()], keyword()) :: result()
  def run(test, pipelines, opts) do
    started = System.monotonic_time(:microsecond)

    timeout_ms =
      opts
      |> Keyword.get(:timeout_ms, @default_timeout_ms)
      |> min(div(Sweeper.stale_scope_ms(), 2))

    result =
      case owner(pipelines, test.owner_id) do
        nil ->
          error(%{reason: :crash, message: "the test's pipeline does not exist"})

        %{enabled: false} = owner ->
          %{outcome: :disabled, detail: %{pipeline_id: id_of(owner)}, observed: nil}

        owner ->
          if Map.get(owner, :private) == true and not call?(test) do
            error(%{
              reason: :crash,
              message:
                "#{Map.get(owner, :name) || "the pipeline"} is private: no request matches it, " <>
                  "so its tests are call tests (what a caller passes it)"
            })
          else
            run_owned(Map.put(test, :owner, owner), pipelines, opts, timeout_ms)
          end
      end

    result
    |> Map.put_new(:assertion_results, nil)
    |> Map.put_new(:timings, nil)
    |> Map.put(:duration_us, System.monotonic_time(:microsecond) - started)
    |> Map.put(:pipeline_version_id, Keyword.get(opts, :pipeline_version_id))
    |> WireSecrets.unstamp_term()
  end

  defp run_owned(test, pipelines, opts, timeout_ms) do
    scoped = Scope.new(Keyword.fetch!(opts, :tenant_id))

    # The private store is dropped here, after the run ended or was
    # stopped at its cap: a killed run has no `after` of its own.
    try do
      guarded(fn -> run_enabled(test, pipelines, scoped, opts) end, timeout_ms)
    after
      drop_scope(scoped)
    end
  end

  defp drop_scope(scoped) do
    case Store.drop_tenant(scoped) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Pipeline test run: could not drop its private store #{scoped} " <>
            "(Store.Sweeper drops it within 10 minutes): #{inspect(reason)}"
        )
    end
  end

  # A run never outlives its cap, nor takes its caller down with it: it
  # runs unlinked, and an exception, a throw or an exit in it is its
  # error result. The task may be killed by a step's timeout
  # (`Pipelines.StepWatchdog`): the run's error then names the step. The
  # task reads the caller's settings cache: under test that is an isolated
  # instance named in the caller's process dictionary, and without it the
  # run read the empty global one (body transformations off, so every body
  # step failed body_unavailable).
  defp guarded(fun, timeout_ms) do
    pdict = Alternera.SettingsCache.instance_pdict_entries()

    task =
      Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
        Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
        StepWatchdog.enable()
        safe(fun)
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> error(%{reason: :crash, message: exit_message(task.pid, reason)})
      nil -> error(%{reason: :timeout, limit_ms: timeout_ms})
    end
  end

  defp exit_message(pid, reason) do
    case StepWatchdog.verdict(pid) do
      nil -> "the run exited: #{inspect(reason)}"
      verdict -> Runner.killed_step_error(verdict).message
    end
  end

  defp safe(fun) do
    fun.()
  rescue
    exception ->
      Logger.debug(
        "Pipeline test run crashed: " <> Exception.format(:error, exception, __STACKTRACE__)
      )

      error(%{reason: :crash, message: Exception.message(exception)})
  catch
    kind, reason ->
      Logger.debug("Pipeline test run stopped: #{inspect(kind)} #{inspect(reason)}")
      error(%{reason: :crash, message: "the run #{kind}: #{inspect(reason)}"})
  end

  defp run_enabled(test, pipelines, scoped, opts) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    setup_started = now_us()

    enabled = Enum.filter(pipelines, &(Map.get(&1, :enabled) != false))
    # Prepared as a call first finds one: the run's task owns their table.
    targets = CallTargets.lazy_by_id_and_name(enabled, tenant_id)

    with :ok <- seed(scoped, Map.get(test, :seed) || []),
         owner = call_owner(test, tenant_id),
         {:ok, outputs} <-
           call_outputs(Map.get(test, :calls) || [], pipelines, tenant_id, {targets, owner}) do
      request =
        test.input
        |> request(tenant_id, scoped, outputs, targets)
        |> Map.put(:pipeline_call_answers, Map.get(test, :call_answers))
        |> with_call_context(test)

      # The phase checks get no request: the pipelines carry the ones their
      # Call steps find (`CallTargets.with_callees/2`).
      cascade =
        test
        |> cascade(tenant_id, enabled, owner)
        |> CallTargets.with_callees(%{targets: targets})

      cascade_started = now_us()

      {request, applied, cascade_timings} =
        Evaluator.run_cascade_timed(request, tenant_id, cascade)

      response_started = now_us()

      run = through(test, request, applied, body_options(tenant_id, opts))
      collect_started = now_us()

      run =
        run
        |> with_call(test, request)
        |> with_store_writes(scoped, Map.get(test, :seed) || [])

      assert_started = now_us()
      result = judged(run, test, applied)
      request_body_us = Map.get(run, :request_body_us, 0)

      Map.put(result, :timings, %{
        setup_us: cascade_started - setup_started,
        match_us: cascade_timings.match_us,
        prepare_us: cascade_timings.prepare_us,
        request_us: cascade_timings.transform_us,
        request_body_us: request_body_us,
        response_us: collect_started - response_started - request_body_us,
        collect_us: assert_started - collect_started,
        assert_us: now_us() - assert_started
      })
    else
      {:error, detail} ->
        Map.put(error(detail), :timings, %{setup_us: now_us() - setup_started})
    end
  end

  defp now_us, do: System.monotonic_time(:microsecond)

  # -- a call test ---------------------------------------------------------

  @doc """
  Whether `test` is a call test: its input is what a caller passes the
  owner (`input.kind` `"call"`, `inputs`, `context`), not a request a
  client sends. A run's test, a stored test and an editor's draft alike:
  `input` and `kind` under atom or string keys.
  """
  @spec call?(map()) :: boolean()
  def call?(%{} = test) do
    case Map.get(test, :input) || Map.get(test, "input") do
      %{} = input -> to_string(Map.get(input, :kind) || Map.get(input, "kind")) == "call"
      _none -> false
    end
  end

  def call?(_test), do: false

  # What the cascade runs: the tenant's enabled pipelines, or for a call
  # test only the owner's caller (`CallHarness`), which every request
  # matches. The pipelines it may call stay the tenant's (`request/5`).
  defp cascade(test, tenant_id, enabled, owner) do
    cond do
      call?(test) ->
        [CallHarness.caller(owner, test.input.inputs || %{}, tenant_id: tenant_id)]

      Map.get(test, :alone?) == true ->
        Enum.filter(enabled, &(to_string(id_of(&1)) == to_string(test.owner_id)))

      true ->
        enabled
    end
  end

  # A call test's owner, prepared once for the run: the caller runs it, and
  # its own stubs read their steps off it (`stub_steps/4`), with the same
  # schemas. nil for a request test.
  defp call_owner(test, tenant_id) do
    if call?(test) do
      test.owner
      |> plain_map()
      |> CallTargets.with_tenant_id(tenant_id)
      |> then(
        &Runner.prepare_pipeline(&1, %{
          tenant_id: tenant_id,
          pipeline_id: Map.get(&1, :id),
          pipeline_name: Map.get(&1, :name),
          schemas: :newest
        })
      )
    end
  end

  defp with_call_context(request, test) do
    if call?(test), do: CallHarness.with_context(request, test.input.context), else: request
  end

  defp plain_map(%{__struct__: _} = struct), do: Map.from_struct(struct)
  defp plain_map(map), do: map

  # A call test's run with the call as the caller saw it (`call/3`), and
  # the request as the call left it, for the request checks: no request
  # goes upstream from a call.
  defp with_call(run, test, request) do
    if call?(test) do
      run
      |> Map.put(:call, run |> call(request) |> Map.put(:given, given(test.input)))
      |> Map.put(:forwarded, %{
        method: request.method,
        url: forwarded_url(request),
        headers: request.headers,
        body: Map.get(request, :body) || ""
      })
    else
      run
    end
  end

  # The request the test gave, which the call may change: a snapshot keeps
  # only what it changed (`Compare.snapshot/1`). Its URL is spelled as the
  # forwarded one is, so a URL the call left alone compares equal.
  defp given(input) do
    %{
      method: input.method |> to_string() |> String.upcase(),
      url: (input.url || "") |> url_parts() |> forwarded_url(),
      headers: Map.new(input.headers || %{}, fn {name, value} -> {to_string(name), value} end),
      body: Map.get(input, :body) || ""
    }
  end

  # How the call ended: `:failed` with its error, `:answered` when a step
  # of it answered the request itself (Respond), else `:returned` with its
  # result, which the harness made the response body (JSON decoded when it
  # is JSON). A call that returned nothing leaves the harness's To row
  # nothing to write, and the harness, whose Implementation is the call
  # alone, then fails `no_response` (a callee's own steps never do: a call
  # skips the pivot). That is the call returning nil, not its result: the
  # error answer is the harness's.
  defp call(run, request) do
    harness = CallHarness.call_outcome(call_outcomes(run)) || %{}
    stop = Map.get(run, :stop) || Map.get(request, :pipeline_result)

    cond do
      Map.get(harness, :outcome) == :failed or is_binary(Map.get(harness, :error)) ->
        %{
          outcome: :failed,
          result: nil,
          error: %{type: Map.get(harness, :error_type), message: Map.get(harness, :error)}
        }

      # The caller's own answer (`own`) is the result it made the body.
      match?(%{status: :respond}, stop) and Map.get(stop, :own) != true ->
        %{outcome: :answered, result: nil, error: nil}

      match?(%{status: :error, error: %{type: "no_response"}}, stop) ->
        %{outcome: :returned, result: nil, error: nil}

      true ->
        body = get_in(run, [:response, :body]) || ""
        %{outcome: :returned, result: decoded(body), error: nil}
    end
  end

  defp call_outcomes(run) do
    for pipeline <- Map.get(run, :applied) || [],
        outcome <- Map.get(pipeline, :step_outcomes) || [],
        do: outcome
  end

  defp decoded(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, value} -> value
      {:error, _not_json} -> body
    end
  end

  defp decoded(body), do: body

  # -- before the run ----------------------------------------------------

  defp seed(scoped, entries) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      opts =
        [age_ms: Map.get(entry, :age_ms) || 0]
        |> then(&if(ttl = Map.get(entry, :ttl_ms), do: [{:ttl_ms, ttl} | &1], else: &1))

      case Store.put(scoped, {:named, entry.store}, entry.key, entry.value, opts) do
        :ok ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt,
           {:error,
            %{
              reason: :crash,
              message: "the seed #{entry.store}/#{entry.key} was refused: #{reason}"
            }}}
      end
    end)
  end

  # Each call stub as the output its step takes for that call (`ApiActions.
  # output_from_call/5`), in the shape the runner reads a test run's:
  # pipeline id => step id => outputs in call order.
  # A step's stubs are served by position, so their ordinals must be 0, 1,
  # 2, …: a gap or a duplicate is the first call left without its own stub.
  # A stub whose answer the step does not take (a status outside a Request
  # step's `success_statuses`) carries the failure a live call would give
  # under `"failure"` (`ApiActions.call_failure/4`): the runner fails the
  # step with it, or takes the step's next stub when its retry covers it
  # (`Runner`'s `recorded_output/3`).
  defp call_outputs(calls, pipelines, tenant_id, prepared) do
    sorted = Enum.sort_by(calls, &{&1.pipeline_id, &1.step_id, &1.ordinal})

    case ordinal_gap(sorted) do
      nil -> outputs_of(sorted, pipelines, tenant_id, prepared)
      gap -> {:error, Map.put(gap, :reason, :no_stub_for_call)}
    end
  end

  defp ordinal_gap(sorted) do
    sorted
    |> Enum.group_by(&{&1.pipeline_id, &1.step_id})
    |> Enum.find_value(fn {{pipeline_id, step_id}, stubs} ->
      stubs
      |> Enum.map(& &1.ordinal)
      |> Enum.with_index()
      |> Enum.find_value(fn {ordinal, expected} ->
        if ordinal != expected,
          do: %{pipeline_id: pipeline_id, step_id: step_id, ordinal: expected}
      end)
    end)
  end

  # Each stub's pipeline is prepared once for all its stubs, and once for
  # the run: a call test's owner is the one the run prepared for its
  # caller (`call_owner/2`), and an enabled one is the run's callee
  # (`targets`, `CallTargets.find/3`), so the call that reaches it later
  # finds it prepared (`ApiActions.prepared_steps/1` reads it as it is).
  # Preparing it per stub, and again for the call, was most of a run's
  # time for a test of a pipeline whose steps make several calls.
  defp outputs_of(sorted, pipelines, tenant_id, prepared) do
    steps =
      sorted
      |> Enum.map(& &1.pipeline_id)
      |> Enum.uniq()
      |> Map.new(&{&1, stub_steps(&1, pipelines, tenant_id, prepared)})

    sorted
    |> Enum.reduce_while({:ok, %{}}, fn call, {:ok, acc} ->
      meta = %{tenant_id: tenant_id, source: "pipeline_test"}

      with %{} = pipeline <- owner(pipelines, call.pipeline_id),
           {:ok, output} <-
             ApiActions.output_from_call(
               pipeline,
               call.step_id,
               call,
               nil,
               meta,
               steps[call.pipeline_id]
             ) do
        failure =
          ApiActions.call_failure(pipeline, call.step_id, call,
            steps: steps[call.pipeline_id],
            tenant_id: tenant_id
          )

        output = if failure, do: Map.put(output, "failure", failure), else: output
        by_step = Map.get(acc, call.pipeline_id, %{})
        outputs = Map.get(by_step, call.step_id, []) ++ [output]
        {:cont, {:ok, Map.put(acc, call.pipeline_id, Map.put(by_step, call.step_id, outputs))}}
      else
        _unusable ->
          {:halt,
           {:error,
            %{
              reason: :no_stub_for_call,
              pipeline_id: call.pipeline_id,
              step_id: call.step_id,
              ordinal: call.ordinal
            }}}
      end
    end)
  end

  defp stub_steps(id, pipelines, tenant_id, {targets, owner}) do
    key = to_string(id)

    if owner && to_string(Map.get(owner, :id)) == key,
      do: ApiActions.prepared_steps(owner),
      else: target_steps(key, pipelines, tenant_id, targets)
  end

  defp target_steps(key, pipelines, tenant_id, targets) do
    with true <- Map.has_key?(targets, key),
         {:ok, prepared} <- CallTargets.find(%{targets: targets}, tenant_id, key) do
      ApiActions.prepared_steps(prepared)
    else
      _not_a_target ->
        if pipeline = owner(pipelines, key), do: ApiActions.prepared_steps(pipeline)
    end
  end

  @doc """
  Whether `pipeline`'s conditions match `input`, a test's request, as a run
  of it would find. Its host pattern is not asked.
  """
  @spec conditions_match?(map(), map(), String.t()) :: boolean()
  def conditions_match?(pipeline, input, tenant_id),
    do: Matcher.conditions_match?(pipeline, request(input, tenant_id, nil, %{}, %{}))

  # The request as a door hands it to the cascade, with the run's own
  # token, as a dry run on the run's private store whose outside steps the
  # stubs answer. The pipelines it may call are the ones given.
  defp request(input, tenant_id, scoped, outputs, call_targets) do
    url = input.url || ""
    parts = url_parts(url)
    body = Map.get(input, :body) || ""

    %{
      method: input.method |> to_string() |> String.upcase(),
      url: url,
      headers: Map.new(input.headers || %{}),
      host: parts.host,
      path: parts.path,
      query_string: parts.query_string,
      query_params: decode_query(parts.query_string),
      scheme: parts.scheme,
      port: parts.port,
      tenant_id: tenant_id,
      body: body,
      has_body: body != "",
      secret_token: WireSecrets.new_token(),
      pipeline_dry_run: true,
      pipeline_test_run: true,
      # What each step got and left (`TestRun.Spy`), for a test's spies.
      pipeline_trace_steps: true,
      pipeline_store_scope: scoped,
      pipeline_recorded_outputs: outputs,
      pipeline_call_targets: call_targets
    }
  end

  defp decode_query(""), do: %{}

  defp decode_query(query) do
    URI.decode_query(query)
  rescue
    error ->
      Logger.debug("Pipeline test run: malformed query #{inspect(query)}: #{inspect(error)}")
      %{}
  end

  # -- the run -------------------------------------------------------------

  # What the cascade led to: an answer or a failure on the request side, or
  # the request forwarded to the upstream, whose stub answers.
  defp through(test, request, applied, body_opts) do
    stop = request_stop(request)

    case LocalAnswer.for_stop(stop) do
      {:fail_closed, answer} ->
        %{forwarded: nil, response: plain_answer(answer), stop: stop, applied: applied}

      {:respond, answer} ->
        answered(request, applied, answer, stop, body_opts)

      nil ->
        forwarded(test, request, applied, body_opts)
    end
  end

  defp request_stop(request) do
    case Map.get(request, :pipeline_result) do
      %{status: status} = stop when status in [:respond, :error] -> stop
      _none -> nil
    end
  end

  # A request-side answer: the response side of the pipelines outside the
  # one that answered runs on it (`answered_at`), as on traffic.
  defp answered(request, applied, answer, stop, body_opts) do
    shared = Runner.exchange(request)
    head = %{status: answer.status, headers: Map.new(answer.headers)}
    body = read_body(answer.body)

    {response, shared, head_outcomes} = response_head(applied, head, shared)
    {response, body_outcomes} = response_body(applied, response, body, shared, body_opts)

    %{
      forwarded: nil,
      response: response,
      stop: stop,
      applied: applied,
      phase_outcomes: [head_outcomes, body_outcomes]
    }
  end

  # The request body phase's time rides on the run (`request_body_us`),
  # split from the response side's in `timings/0`.
  defp forwarded(test, request, applied, body_opts) do
    shared = Runner.exchange(request)
    sent = Map.get(request, :body) || ""
    type = header(request.headers, "content-type")

    body_started = now_us()

    {body, new_type, shared, body_stop, request_outcomes} =
      request_body(applied, sent, type, shared, body_opts)

    request_body_us = now_us() - body_started

    # The head as the body phase left it: a body step that wrote, changed
    # or removed a request header did so on the exchange's request, as the
    # codecs read it back (`H1PoolForwarder`'s `request_head_changes/2`)
    # and the preview does (`Preview`'s `forwarded_request/4`).
    headers =
      shared
      |> phase_headers(:request, request.headers)
      |> with_content_type(type, new_type)

    headers = if body == sent, do: headers, else: reframed(headers, body)

    body_stop
    |> LocalAnswer.for_stop()
    |> case do
      {:fail_closed, answer} ->
        %{
          forwarded: nil,
          response: plain_answer(answer),
          stop: body_stop,
          applied: applied,
          phase_outcomes: [request_outcomes]
        }

      {:respond, answer} ->
        Map.update!(
          answered(
            Map.put(request, :pipeline_result, body_stop),
            applied,
            answer,
            body_stop,
            body_opts
          ),
          :phase_outcomes,
          &[request_outcomes | &1]
        )

      nil ->
        forwarded = %{
          method: request.method,
          url: forwarded_url(request),
          headers: headers,
          body: body
        }

        case upstream_stub(test, forwarded) do
          nil ->
            %{
              error: %{reason: :no_stub_for_upstream},
              forwarded: forwarded,
              applied: applied,
              phase_outcomes: [request_outcomes]
            }

          stub ->
            head = %{
              status: stub.status_code,
              headers: Map.new(Map.get(stub, :response_headers) || %{})
            }

            {response, shared, head_outcomes} = response_head(applied, head, shared)

            {response, body_outcomes} =
              response_body(applied, response, stub_body(stub), shared, body_opts)

            %{
              forwarded: forwarded,
              response: response,
              stop: nil,
              applied: applied,
              phase_outcomes: [request_outcomes, head_outcomes, body_outcomes]
            }
        end
    end
    |> Map.put(:request_body_us, request_body_us)
  end

  defp upstream_stub(test, forwarded) do
    case Map.get(test, :upstream) do
      answer when is_function(answer, 1) -> answer.(forwarded)
      stub -> stub
    end
  end

  # The URL of `request`'s parts, its port left out only when it is its
  # scheme's own (`https` on 443, `http` on 80).
  defp forwarded_url(request) do
    query = if request.query_string in [nil, ""], do: "", else: "?" <> request.query_string

    port =
      if request.port in [nil, URI.default_port(request.scheme)],
        do: "",
        else: ":#{request.port}"

    "#{request.scheme}://#{request.host}#{port}#{request.path}#{query}"
  end

  # The parts of a test's URL as its request carries them.
  defp url_parts(url) do
    uri = URI.parse(url)

    %{
      host: uri.host || "",
      path: if(uri.path in [nil, ""], do: "/", else: uri.path),
      query_string: uri.query || "",
      scheme: uri.scheme || "http",
      port: uri.port
    }
  end

  defp stub_body(stub) do
    case RecordedBody.read(stub, :response) do
      {:ok, body} -> body
      {:error, _none} -> ""
    end
  end

  # The request body phase as the codecs run it (`body_phase/6`), keeping
  # the request body for the response side when a step reads it.
  # Each phase also gives its steps' outcomes, per applied pipeline
  # (`[[outcome]]`, [] when the phase did not run), for `pipeline_steps`.
  defp request_body(applied, body, type, shared, body_opts) do
    case body_phase(applied, :request_body, body, type, shared, body_opts) do
      {nil, shared} ->
        {body, type, shared, nil, []}

      {result, shared} ->
        {read_body(result.body), result.content_type, shared, Runner.stop(result.exchange),
         Map.get(result, :outcomes) || []}
    end
  end

  # The headers of `side`'s head on the exchange after a body phase, which
  # hold what its steps wrote (`Plugin.Location`); `head_headers`, the head
  # phase's, when the exchange carries none.
  defp phase_headers(shared, side, head_headers) do
    case Map.get(shared, side) do
      %{headers: headers} when is_map(headers) or is_list(headers) -> headers
      _none -> head_headers
    end
  end

  # The content type a body step set goes on the head, as the codecs put it.
  defp with_content_type(headers, type, new_type) do
    if new_type && new_type != type,
      do: put_header(Map.new(headers || %{}), "content-type", new_type),
      else: headers
  end

  defp response_head(applied, head, shared) do
    result = Runner.run_response(applied, Map.put(head, :body, <<>>), shared)
    response = Map.take(result.message, [:status, :headers])

    outcomes = result.outcomes || []

    case LocalAnswer.for_stop(Runner.stop(result.exchange)) do
      nil ->
        {%{head: response, answer: nil}, result.exchange, outcomes}

      {_kind, answer} ->
        {%{head: response, answer: plain_answer(answer)}, result.exchange, outcomes}
    end
  end

  # A response step that answered or failed ends the exchange: its answer
  # goes out and no body step runs.
  defp response_body(_applied, %{answer: %{} = answer}, _body, _shared, _body_opts),
    do: {answer, []}

  defp response_body(applied, %{head: head}, body, shared, body_opts) do
    type = header(head.headers, "content-type")

    case body_phase(applied, :response_body, body, type, shared, body_opts) do
      {nil, _shared} ->
        {Map.put(head, :body, body), []}

      {result, shared} ->
        # The head as the body phase left it, as on the request side.
        head = %{head | headers: phase_headers(shared, :response, head.headers)}
        {response_of(head, type, result), Map.get(result, :outcomes) || []}
    end
  end

  defp response_of(head, type, result) do
    case LocalAnswer.for_stop(Runner.stop(result.exchange)) do
      nil ->
        headers = with_content_type(head.headers, type, result.content_type)
        body = read_body(result.body)
        %{status: head.status, headers: reframed(headers, body), body: body}

      {_kind, answer} ->
        plain_answer(answer)
    end
  end

  # A body a step rewrote goes on framed by its own length, as the codecs
  # re-frame it: the upstream's (or the client's) `content-length` and
  # `transfer-encoding` no longer describe it.
  defp reframed(headers, body) do
    headers
    |> Enum.reject(fn {name, _value} ->
      String.downcase(to_string(name)) in ["content-length", "transfer-encoding"]
    end)
    |> Map.new()
    |> Map.put("content-length", Integer.to_string(byte_size(body)))
  end

  # One body phase as the codecs run it: not at all when no step runs in
  # it; without the body when traffic would not hold it (no body, body
  # transformations off, over the cap: `BodyRewrite.unheld/5`, a refusing
  # pipeline's `refused/5`); else on the body. nil when nothing ran.
  defp body_phase(applied, phase, body, type, shared, opts) do
    side = if phase == :request_body, do: :request, else: :response
    hold = BodyRewrite.hold_cap(applied, side, opts.cap)

    cond do
      not Runner.needs_phase?(applied, phase) ->
        {nil, shared}

      body == "" ->
        unheld(applied, side, Unheld.no_body(side), type, shared)

      not opts.enabled? ->
        unheld(applied, side, Unheld.transformations_off(), type, shared)

      byte_size(body) <= BodyRewrite.cap_bytes(hold) ->
        result =
          Runner.run_body(applied, phase, body, type, shared, BodyRewrite.run_opts(hold, side))

        {result, result.exchange}

      hold.over_limit == :refuse ->
        {:unchanged, outcomes, new_shared} =
          BodyRewrite.refused(applied, side, hold, type, shared)

        {%{body: body, content_type: type, exchange: new_shared, outcomes: outcomes}, new_shared}

      true ->
        unheld(applied, side, Unheld.over_hold(hold, side), type, shared)
    end
  end

  defp unheld(applied, side, unheld, type, shared) do
    case BodyRewrite.unheld(applied, side, unheld, type, shared) do
      {:skip, _reason} ->
        {nil, shared}

      {:unchanged, outcomes, new_shared} ->
        {%{body: "", content_type: type, exchange: new_shared, outcomes: outcomes}, new_shared}
    end
  end

  defp body_options(tenant_id, opts) do
    %{
      enabled?:
        Keyword.get_lazy(opts, :body_transformations_enabled, fn ->
          Settings.body_transformations_enabled?(tenant_id)
        end),
      cap:
        Keyword.get_lazy(opts, :body_cap, fn ->
          case Settings.get_body_inspect_max_bytes(tenant_id) do
            n when is_integer(n) and n > 0 -> n
            _none -> nil
          end
        end)
    }
  end

  # -- after the run ---------------------------------------------------------

  # What the run left in its private store against the seed: every entry
  # written, changed or removed.
  defp with_store_writes(run, scoped, seed) do
    seeded = Map.new(seed, &{{&1.store, &1.key}, &1.value})

    listed =
      for %{ref: {:named, store}} <- Store.list_stores(scoped),
          listing = list_store(scoped, store),
          listing != nil,
          do: listing

    final =
      for {store, entries, _truncated} <- listed,
          entry <- entries,
          into: %{},
          do: {{store, entry.key}, entry.value}

    cut = for {store, _entries, true} <- listed, do: store

    if cut != [],
      do:
        Logger.warning(
          "Pipeline test run: more than 1000 entries in store(s) #{Enum.join(cut, ", ")}; " <>
            "the store writes list only the first 1000 of each"
        )

    written =
      for {{store, key} = id, value} <- final, Map.get(seeded, id, :absent) != value do
        %{
          op: :put,
          store: store,
          key: key,
          value: value,
          ttl_ms: lifetime(scoped, store, key),
          deleted: false
        }
      end

    # A seeded entry beyond a cut store's first 1000 is not known gone.
    deleted =
      for {{store, key} = id, _value} <- seeded,
          store not in cut,
          not Map.has_key?(final, id) do
        %{op: :delete, store: store, key: key, value: nil, ttl_ms: nil, deleted: true}
      end

    run
    |> Map.put(:store_writes, Enum.sort_by(written ++ deleted, &{&1.store, &1.key}))
    |> Map.put(:store_writes_cut, cut)
  end

  defp list_store(scoped, store) do
    case Store.entries(scoped, {:named, store}, limit: 1000) do
      {:ok, entries, meta} ->
        {store, entries, meta.truncated}

      {:error, reason} ->
        Logger.error(
          "Pipeline test run: could not list store #{store} of #{scoped}: #{inspect(reason)}"
        )

        nil
    end
  end

  defp lifetime(scoped, store, key) do
    case Store.lifetime_ms(scoped, {:named, store}, key) do
      {:ok, ms} -> ms
      _gone -> nil
    end
  end

  # The outcome: an error the run met, the owner not among the pipelines
  # that ran, another pipeline's answer before the owner's turn, else the
  # comparison with the expectations. An owner that runs alone and did not
  # match is why there was no answer.
  defp judged(%{error: %{reason: :no_stub_for_upstream}} = run, %{alone?: true} = test, []),
    do: not_reached(Map.put(run, :stop, nil), test, to_string(test.owner_id), observed(run))

  defp judged(%{error: detail} = run, _test, _applied),
    do: Map.merge(error(detail), %{observed: observed(run)})

  defp judged(run, test, applied) do
    owner_id = to_string(test.owner_id)
    ids = Enum.map(applied, &to_string(Runner.pipeline_id(&1)))
    observed = observed(run)

    cond do
      no_stub = no_stub(applied) ->
        %{error(no_stub) | observed: observed}

      owner_id not in ids ->
        not_reached(run, test, owner_id, observed)

      true ->
        compared(test, observed)
    end
  end

  defp not_reached(run, test, owner_id, observed) do
    case run.stop do
      %{status: :respond} = stop ->
        by = Map.get(stop, :handled_by) || Map.get(stop, :pipeline_id)

        %{
          outcome: :answered_by_another,
          detail: %{
            pipeline_id: by,
            pipeline_name: name_of(run.applied, by),
            step_id: Map.get(stop, :step_id)
          },
          observed: observed
        }

      _forwarded_or_failed ->
        %{
          outcome: :stopped_matching,
          detail:
            %{pipeline_id: owner_id, condition: failing_condition(test, owner_id)}
            |> put_ran_first(run.applied),
          observed: observed
        }
    end
  end

  defp compared(test, observed) do
    case Map.get(test, :expectations) do
      nil ->
        %{outcome: :passed, detail: %{}, observed: observed}

      expectations ->
        case Compare.compare(expectations, observed, Map.get(test, :ignore_fields) || []) do
          {:passed, results} ->
            %{outcome: :passed, detail: %{}, assertion_results: results, observed: observed}

          {:failed, results, failed} ->
            %{
              outcome: :failed,
              detail: %{failed: failed},
              assertion_results: results,
              observed: observed
            }
        end
    end
  end

  # Any step's, a called pipeline's at any depth included, but not an
  # Async's: its run is in place here (`Runner`'s `async_in_place`) and
  # its failure, a missing answer too, stays under the step
  # (`summary.run_error`) without failing the test, as it never reaches
  # the answer.
  defp no_stub(applied) do
    applied
    |> Enum.flat_map(&(Map.get(&1, :step_outcomes) || []))
    |> with_called()
    |> Enum.find_value(fn outcome ->
      if Map.get(outcome, :error_type) == "no_stub" do
        %{
          reason: :no_stub_for_call,
          pipeline_id: Map.get(outcome, :pipeline_id),
          step_id: Map.get(outcome, :id),
          message: Map.get(outcome, :error)
        }
      end
    end)
  end

  defp with_called(outcomes),
    do: Enum.flat_map(outcomes, &[&1 | with_called(called(&1))])

  defp called(outcome),
    do: if(Async.outcome?(outcome), do: [], else: List.wrap(Map.get(outcome, :calls)))

  # The owner's first condition that does not hold for the request as the
  # client sent it; the host pattern when that is what fails.
  defp failing_condition(test, owner_id) do
    case Map.get(test, :owner) do
      %{} = owner ->
        request = %{
          host: URI.parse(test.input.url || "").host || "",
          url: test.input.url,
          path: URI.parse(test.input.url || "").path || "/",
          method: test.input.method |> to_string() |> String.upcase(),
          headers: Map.new(test.input.headers || %{})
        }

        failing_condition_of(owner, request)

      _none ->
        %{pipeline_id: owner_id}
    end
  end

  defp failing_condition_of(owner, request) do
    alias Alternera.Pipelines.Private

    cond do
      # A private pipeline matches no request (`Pipelines.Private`).
      Private.private?(owner) ->
        %{kind: "private"}

      Matcher.host_matches?(owner, request) ->
        owner
        |> Map.get(:conditions, [])
        |> List.wrap()
        |> Enum.find(&(not Matcher.conditions_match?(%{conditions: [&1]}, request)))

      true ->
        %{kind: "host", host_pattern: Map.get(owner, :host_pattern)}
    end
  end

  # Unstamped before it is compared: a saved expectation holds the
  # reference as the setting writes it, `{{secret.NAME}}`, never this run's
  # token.
  defp observed(run) do
    stop = Map.get(run, :stop)
    applied = Map.get(run, :applied) || []

    call = Map.get(run, :call)

    WireSecrets.unstamp_term(%{
      upstream_request: Map.get(run, :forwarded),
      response: Map.get(run, :response),
      # A call test's (`with_call/3`): nil for a request test.
      call: call,
      answered_by: if(call, do: nil, else: answered_by(stop, applied, Map.get(run, :forwarded))),
      store_writes: Map.get(run, :store_writes, []),
      # The stores whose writes went past what a run lists (1000 each).
      store_writes_cut: Map.get(run, :store_writes_cut, []),
      calls: calls(applied),
      steps:
        applied
        |> Enum.flat_map(&(Map.get(&1, :step_outcomes) || []))
        |> CallHarness.unwrapped()
        |> Spy.drop(),
      # Every phase's, by the pipeline that ran them (its id as a string):
      # the flow view draws the test's run on each pipeline's own steps.
      pipeline_steps: pipeline_steps(applied, Map.get(run, :phase_outcomes, []))
    })
  end

  # The request head's outcomes (on each applied pipeline) and then each
  # later phase's, which come per pipeline in the same order.
  defp pipeline_steps(applied, phases) do
    applied
    |> Enum.with_index()
    |> Map.new(fn {pipeline, index} ->
      later = Enum.flat_map(phases, &(&1 |> Enum.at(index) |> List.wrap()))

      # A call test's caller holds the owner's steps under its Call step.
      {to_string(Runner.pipeline_id(pipeline)),
       Spy.keep(CallHarness.unwrapped((Map.get(pipeline, :step_outcomes) || []) ++ later))}
    end)
  end

  defp answered_by(%{status: :respond} = stop, applied, _forwarded) do
    by = Map.get(stop, :handled_by) || Map.get(stop, :pipeline_id)

    %{
      pipeline_id: by,
      pipeline_name: name_of(applied, by),
      step_id: Map.get(stop, :step_id),
      kind: :answer
    }
  end

  defp answered_by(_stop, applied, %{}) do
    last = List.last(applied)
    id = last && Runner.pipeline_id(last)
    %{pipeline_id: id, pipeline_name: name_of(applied, id), step_id: nil, kind: :forward}
  end

  defp answered_by(_stop, _applied, _forwarded), do: nil

  # The calls the run's Request steps would have made, as their dry runs
  # describe them (P2): shown, not expected.
  defp calls(applied) do
    for pipeline <- applied,
        outcome <- Map.get(pipeline, :step_outcomes) || [],
        %{call: %{} = call} <- [Map.get(outcome, :summary) || %{}] do
      Map.merge(
        %{pipeline_id: Runner.pipeline_id(pipeline), step_id: Map.get(outcome, :id)},
        call
      )
    end
  end

  # -- helpers ---------------------------------------------------------------

  defp owner(pipelines, id),
    do: Enum.find(pipelines, &(to_string(id_of(&1)) == to_string(id)))

  defp id_of(pipeline), do: Map.get(pipeline, :id) || Map.get(pipeline, :pipeline_id)

  # When the owner's own conditions hold, the pipelines that ran are why it
  # did not: one of them forwarded the request before the owner's turn.
  defp put_ran_first(%{condition: nil} = detail, [_ | _] = applied),
    do:
      Map.put(
        detail,
        :ran_first,
        Enum.map(applied, &(Map.get(&1, :name) || to_string(Runner.pipeline_id(&1))))
      )

  defp put_ran_first(detail, _applied), do: detail

  defp name_of(applied, id) do
    Enum.find_value(applied, fn pipeline ->
      if to_string(Runner.pipeline_id(pipeline)) == to_string(id), do: Map.get(pipeline, :name)
    end)
  end

  defp plain_answer(answer) do
    %{
      status: answer.status,
      headers: Map.new(answer.headers || []),
      body: read_body(Map.get(answer, :body))
    }
  end

  defp read_body(nil), do: ""
  defp read_body(body) when is_binary(body), do: body
  defp read_body(body), do: body |> Body.wrap() |> Body.read()

  defp error(detail), do: %{outcome: :error, detail: detail, observed: nil}

  defp header(headers, name), do: HeaderUtils.get_header_case_insensitive(headers || %{}, name)

  defp put_header(headers, name, value) do
    key =
      Enum.find_value(Map.keys(headers), name, fn key ->
        if String.downcase(to_string(key)) == name, do: key
      end)

    Map.put(headers, key, value)
  end
end
