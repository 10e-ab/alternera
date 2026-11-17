defmodule AlterneraProxy.Pipelines.GuardsTest do
  @moduledoc """
  The Throttle and Circuit breaker containers and steps (`Pipelines.Guards`,
  Alternera Store findings F15 and F33): the save checks, and Request steps
  inside them through the runner, with the forward side stubbed
  (`:forward_call`), and the facade's order across the two kinds. Each
  gate on its own is tested in its package
  (`packages/alternera_plugin_throttle/test/gate_test.exs`,
  `packages/alternera_plugin_circuit_breaker/test/gate_test.exs`).

  Every test names its guards apart (`unique/1`), so the processes of one
  test never serve another's calls.

  async: false — the stub is installed through the application env.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.HoldTestPlugin
  alias AlterneraProxy.Pipelines.ErrorAnswer
  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.Guards
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Pipelines.Runner.Result

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    # Answers each call with the next entry of the test's script and tells
    # the test when it was made.
    @impl true
    def request(_call, _opts) do
      # The test is the first of the callers, a run in a task of its own
      # included.
      test = List.last(Process.get(:"$callers"))
      send(test, {:called, System.monotonic_time(:millisecond)})

      case Agent.get_and_update(__MODULE__, fn
             [next | rest] -> {next, rest}
             [] -> {{:ok, 200, []}, []}
           end) do
        {:ok, status, headers} ->
          {:ok, %{status: status, headers: headers, body: "{}", exchange_id: "call-#{status}"}}

        {:sleep, ms} ->
          Process.sleep(ms)
          {:ok, %{status: 200, headers: [], body: "{}", exchange_id: "late"}}

        {:error, type, message} ->
          {:error, type, message}
      end
    end
  end

  @user "0192f0c4-0000-7000-8000-000000000001"
  @tenant "tenant-guards"

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    start_supervised!(%{
      id: StubCall,
      start: {Agent, :start_link, [fn -> [] end, [name: StubCall]]}
    })

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    :ok
  end

  defp script(entries), do: Agent.update(StubCall, fn _ -> entries end)

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  describe "Guards" do
    test "Retry-After reads seconds and an HTTP date" do
      assert Guards.retry_after_ms({:response, 429, [{"Retry-After", "3"}]}) == 3000
      assert Guards.retry_after_ms({:response, 200, [{"Retry-After", "3"}]}) == nil
      assert Guards.retry_after_ms({:response, 503, [{"Retry-After", "soon"}]}) == nil

      date =
        DateTime.utc_now()
        |> DateTime.add(10, :second)
        |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

      assert Guards.retry_after_ms({:response, 503, [{"Retry-After", date}]}) in 8_000..10_000
    end

    defp facade_guard(kind, settings) do
      %{
        kind: kind,
        tenant_id: "tenant-guards-facade",
        name: "#{kind}-#{System.unique_integer([:positive])}",
        settings: Guards.settings(kind, settings)
      }
    end

    test "enter asks the breakers first: an open circuit takes no throttle turn" do
      open = facade_guard(:circuit_breaker, %{"failures" => 1, "open_ms" => 10_000})
      {:ok, passes} = Guards.enter([open], 100)
      Guards.leave(passes, {:response, 500, []})
      turn = facade_guard(:throttle, %{"max_concurrent" => 1})

      assert {:error, "circuit_open", message, retry_in_ms} = Guards.enter([turn, open], 1_000)
      assert retry_in_ms in 1..10_000
      assert message =~ open.name
      # The throttle's only turn was never taken.
      assert {:ok, passes} = Guards.enter([turn], 100)
      Guards.leave(passes, {:response, 200, []})
    end

    test "a refused throttle gives the breakers' passes back as not sent" do
      breaker = facade_guard(:circuit_breaker, %{"failures" => 1})

      full =
        facade_guard(:throttle, %{"max_concurrent" => 1, "max_wait_ms" => 50})

      {:ok, holding} = Guards.enter([full], 100)

      assert {:error, "throttled", _message, _retry_in_ms} = Guards.enter([breaker, full], 1_000)
      # Not sent counts as no failure: the breaker with failures 1 is closed.
      assert {:ok, passes} = Guards.enter([breaker], 100)
      Guards.leave(passes ++ holding, {:response, 200, []})
    end

    test "leave/2 hands each pass to its kind's gate and logs one of no kind" do
      breaker = facade_guard(:circuit_breaker, %{"failures" => 1})
      turn = facade_guard(:throttle, %{"max_concurrent" => 1})
      {:ok, passes} = Guards.enter([breaker, turn], 100)
      Logger.put_module_level(Guards, :error)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Guards.leave([:not_a_pass | passes], {:response, 500, []})
        end)

      Logger.delete_module_level(Guards)

      assert log =~ "skipped a pass it does not know: :not_a_pass"
      # The breaker counted the failure and the throttle's turn came back.
      assert {:error, "circuit_open", _message, _retry} = Guards.enter([breaker], 100)
      assert {:ok, again} = Guards.enter([turn], 100)
      Guards.leave(again, {:response, 200, []})
    end

    test "load!/0 wants a gate for each kind, and a breaker's vocabulary of the breaker" do
      configured = Application.fetch_env!(:alternera_proxy, :guards)

      try do
        Application.put_env(:alternera_proxy, :guards, Map.delete(configured, :throttle))

        assert_raise ArgumentError,
                     ~r/for throttle, which is not a loaded module/,
                     &Guards.load!/0

        # The throttle's gate has no failure_kinds/0: it cannot be a breaker.
        Application.put_env(
          :alternera_proxy,
          :guards,
          Map.put(configured, :circuit_breaker, configured.throttle)
        )

        assert_raise ArgumentError,
                     ~r/for circuit_breaker lacks failure_kinds\/0/,
                     &Guards.load!/0

        Application.put_env(:alternera_proxy, :guards, configured.throttle)
        assert_raise ArgumentError, ~r/not a map/, &Guards.load!/0
      after
        Application.put_env(:alternera_proxy, :guards, configured)
        Guards.load!()
      end
    end

    test "the vocabulary and the refusals come from each kind's gate" do
      assert "max_wait_ms" in Guards.setting_keys(:throttle)
      assert "on" in Guards.setting_keys(:circuit_breaker)
      assert Guards.default("max_wait_ms") == 10_000
      assert Guards.default("failures") == 5
      assert Guards.limit("calls") == 1..10_000
      assert Guards.limit("trial_calls") == 1..100
      assert Guards.refusal("throttled", 1_000) == %{status: 429, retry_after_ms: 1_000}
      assert Guards.refusal("circuit_open", nil) == %{status: 503, retry_after_ms: nil}
    end

    # `refusal_status/1` reads the status with no retry time; a gate whose
    # status depended on one would make the declared status disagree with
    # the refusal the runner sends.
    test "refusal_status/1 is the status a refusal answers, with or without a retry time" do
      for type <- ["throttled", "circuit_open"], retry <- [nil, 1, 60_000] do
        assert Guards.refusal_status(type) == Guards.refusal(type, retry).status
      end

      assert Guards.refusal_status("throttled") == 429
      assert Guards.refusal_status("circuit_open") == 503
      assert Guards.refusal_status("rate_limited") == nil
    end
  end

  # ── the save checks ───────────────────────────────────────────────────

  describe "FlowCheck" do
    defp request_step, do: %{"id" => "call", "plugin" => "request", "settings" => settings()}

    defp check(node), do: FlowCheck.check(%{"before" => [node]}, %{})

    test "a throttle needs a rate, a cap or both, and its numbers in range" do
      assert {:error, errors} =
               check(%{
                 "type" => "around",
                 "plugin" => "throttle",
                 "settings" => %{},
                 "id" => "t",
                 "steps" => [request_step()]
               })

      assert inspect(errors) =~ "calls with per_ms, max_concurrent or both"

      assert {:error, errors} =
               check(%{
                 "type" => "around",
                 "plugin" => "throttle",
                 "settings" => %{"calls" => 0},
                 "id" => "t",
                 "steps" => [request_step()]
               })

      assert inspect(errors) =~ "calls is a whole number from 1 to 10000"
      assert inspect(errors) =~ "calls and per_ms go together"

      assert {:ok, %{"before" => [node]}} =
               check(%{
                 "type" => "around",
                 "plugin" => "throttle",
                 "settings" => %{"name" => "accounting", "calls" => 25, "per_ms" => 5000},
                 "id" => "t",
                 "steps" => [request_step()]
               })

      assert node["settings"]["name"] == "accounting"
    end

    test "a circuit breaker checks its outcomes, and an unknown key is refused" do
      assert {:error, errors} =
               check(%{
                 "type" => "around",
                 "plugin" => "circuit_breaker",
                 "settings" => %{"on" => ["sometimes"], "calls" => 3},
                 "id" => "b",
                 "steps" => [request_step()]
               })

      assert inspect(errors) =~ "on lists outcomes of"
      assert inspect(errors) =~ "calls"

      assert {:ok, _} =
               check(%{
                 "type" => "around",
                 "plugin" => "circuit_breaker",
                 "settings" => %{},
                 "id" => "b",
                 "steps" => [request_step()]
               })
    end

    test "a guard needs steps" do
      assert {:error, errors} =
               check(%{
                 "type" => "around",
                 "plugin" => "circuit_breaker",
                 "settings" => %{},
                 "id" => "b",
                 "steps" => []
               })

      assert inspect(errors) =~ "needs at least one step"
    end
  end

  # ── through the runner ────────────────────────────────────────────────

  defp settings(overrides \\ %{}) do
    Map.merge(
      %{
        "method" => "POST",
        "url" => "https://partner.example.com/invoices",
        "target" => %{"in" => "vars", "name" => "result"},
        "proxy_user_id" => @user
      },
      overrides
    )
  end

  defp pipeline(nodes) do
    Map.merge(
      %{id: "p", name: "t", tenant_id: @tenant},
      Runner.prepare(%{on_receive: nodes}, %{tenant_id: @tenant, pipeline_id: "p"})
    )
  end

  @request %{id: "exchange-1", method: "GET", url: "http://h/x", path: "/x", headers: %{}}

  defp run(nodes), do: Runner.run_request(pipeline(nodes), @request)

  defp calls_made do
    receive do
      {:called, at} -> [at | calls_made()]
    after
      0 -> []
    end
  end

  describe "through the runner" do
    test "a throttle paces the calls of runs that share its name" do
      name = unique("accounting")

      node = %{
        "type" => "around",
        "plugin" => "throttle",
        "settings" => %{"name" => name, "calls" => 2, "per_ms" => 300},
        "id" => "t",
        "steps" => [%{"id" => "call", "plugin" => "request", "settings" => settings()}]
      }

      results =
        1..4
        |> Enum.map(fn _ -> Task.async(fn -> run([node]) end) end)
        |> Enum.map(&Task.await(&1, 5_000))

      assert Enum.all?(results, &(&1.status == :cont))
      [a, b, c, d] = Enum.sort(calls_made())
      assert c - a >= 290 and d - b >= 290
    end

    test "every retry passes the throttle, and the step's retry waits out Retry-After" do
      script([{:ok, 429, [{"Retry-After", "1"}]}, {:ok, 200, []}])
      retry = %{"max_attempts" => 2, "delay_ms" => 0, "on" => ["4xx"]}

      node = %{
        "type" => "around",
        "plugin" => "throttle",
        "settings" => %{"name" => unique("t"), "max_concurrent" => 1},
        "id" => "t",
        "steps" => [
          %{
            "id" => "call",
            "plugin" => "request",
            "settings" => settings(%{"retry" => retry}),
            "timeout_ms" => 5_000
          }
        ]
      }

      assert %Result{status: :cont} = run([node])
      [first, second] = Enum.sort(calls_made())
      assert second - first >= 900
    end

    test "an open breaker fails the call circuit_open, and a try catches it" do
      name = unique("erp")
      script(List.duplicate({:error, "connection", "refused"}, 2))

      breaker = fn ->
        %{
          "type" => "around",
          "plugin" => "circuit_breaker",
          "settings" => %{"name" => name, "failures" => 2, "open_ms" => 10_000},
          "id" => "b",
          "steps" => [%{"id" => "call", "plugin" => "request", "settings" => settings()}]
        }
      end

      for _ <- 1..2,
          do: assert(%Result{error: %Error{type: "connection"}} = run([breaker.()]))

      assert length(calls_made()) == 2

      assert %Result{status: :error, error: %Error{type: "circuit_open", status: 503}} =
               run([breaker.()])

      assert calls_made() == []

      caught = %{
        "type" => "try",
        "id" => "try",
        "steps" => [breaker.()],
        "catches" => [
          %{
            "errors" => ["circuit_open"],
            "steps" => [
              %{
                "id" => "later",
                "plugin" => "respond",
                "settings" => %{"status" => 503, "body" => "try later"}
              }
            ]
          }
        ]
      }

      assert %Result{status: :respond} = run([caught])
    end
  end

  # ── Throttle and Circuit breaker steps: the rest of the exchange ──────

  describe "a Throttle or Circuit breaker step in Before, closed in After" do
    defp opener(plugin, id, settings),
      do: %{"id" => id, "plugin" => plugin, "settings" => settings}

    defp close(of), do: %{"id" => "#{of}-close", "plugin" => "close", "settings" => %{"of" => of}}

    defp continue, do: [%{"id" => "continue", "type" => "continue"}]

    defp sections(before, after_nodes, implementation \\ continue()) do
      Map.merge(
        %{id: "p", name: "t", tenant_id: @tenant},
        Runner.prepare(%{before: before, implementation: implementation, after: after_nodes}, %{
          tenant_id: @tenant,
          pipeline_id: "p"
        })
      )
    end

    defp dry_sections(before, after_nodes) do
      Map.merge(
        %{id: "p", name: "t", tenant_id: @tenant},
        Runner.prepare(%{before: before, implementation: continue(), after: after_nodes}, %{
          tenant_id: @tenant,
          pipeline_id: "p",
          dry_run?: true
        })
      )
    end

    # The guard a step of `p` enters, as `Plugins.Throttle` and `Plugins.CircuitBreaker` name it.
    defp guard_of(p, step_id) do
      %{opts: opts} = Enum.find(p.flow.request, &(&1.id == step_id))
      %{kind: opts.kind, tenant_id: @tenant, name: opts.name, settings: opts.settings}
    end

    # The request side in a task of its own, as the door runs it: the
    # turn belongs to the request's owner, here the test.
    defp request_side(p, request \\ @request) do
      request = Map.put(request, :pipeline_owner, self())
      Task.async(fn -> Runner.run_request(p, request) end) |> Task.await(5_000)
    end

    defp response_back(p, result, status) do
      Runner.run_response(
        [Runner.applied(p, result)],
        %{status: status, headers: %{}},
        Runner.exchange(result.message)
      )
    end

    defp close_outcome(result, of),
      do: result.outcomes |> List.flatten() |> Enum.find(&(&1.id == "#{of}-close"))

    test "a throttle step holds its turn until its Close" do
      settings = %{"name" => unique("partner"), "max_concurrent" => 1, "max_wait_ms" => 50}
      p = sections([opener("throttle", "turn", settings)], [close("turn")])

      assert %Result{status: :cont} = first = request_side(p)
      assert [%{id: "turn", outcome: :applied, summary: %{held: 1}}] = first.outcomes

      # The task that ran the step is gone; the turn is still out.
      assert %Result{status: :error, error: %Error{type: "throttled", status: 429} = error} =
               request_side(p)

      # The client is told when to come back: the cap frees no turn at a
      # known time, so a second.
      assert error.retry_after_ms == 1_000

      assert {"Retry-After", "1"} in ErrorAnswer.build(
               error,
               :pipeline,
               "req-1",
               "application/json"
             ).headers

      back = response_back(p, first, 200)

      assert %{outcome: :applied, summary: %{released: "turn", status: 200}} =
               close_outcome(back, "turn")

      assert %Result{status: :cont} = second = request_side(p)
      # An exchange that ends before its Close gives the turn back too.
      Runner.abandon_response_fills(Runner.exchange(second.message))
      assert %Result{status: :cont} = request_side(p)
    end

    test "the steps before it run outside the turn" do
      settings = %{"name" => unique("partner"), "max_concurrent" => 1, "max_wait_ms" => 50}
      early = %{"id" => "early", "plugin" => "respond", "settings" => %{"status" => 204}}

      choice = %{
        "type" => "choice",
        "id" => "which",
        "branches" => [
          %{"when" => [%{"type" => "method", "value" => "DELETE"}], "steps" => [early]}
        ],
        "otherwise" => []
      }

      p = sections([choice, opener("throttle", "turn", settings)], [close("turn")])

      assert %Result{status: :cont} = request_side(p)
      # The turn is out, and a request the step before it answers takes none.
      assert %Result{status: :respond} = request_side(p, %{@request | method: "DELETE"})
    end

    test "a breaker step's Close counts the status there, once" do
      settings = %{"name" => unique("erp"), "failures" => 2, "open_ms" => 10_000}
      p = sections([opener("circuit_breaker", "erp", settings)], [close("erp")])

      first = request_side(p)
      back = response_back(p, first, 502)
      # Later reports of the same hold, as a door's last cleanup makes, count nothing.
      Runner.abandon_response_fills(back.exchange)
      Runner.abandon_response_fills(Runner.exchange(first.message))
      assert %Result{status: :cont} = second = request_side(p)

      response_back(p, second, 500)

      assert %Result{status: :error, error: %Error{type: "circuit_open"}} = request_side(p)
    end

    test "a breaker step's Close counts the status the Implementation answered" do
      settings = %{"name" => unique("erp"), "failures" => 1, "open_ms" => 10_000}

      hide = %{
        "id" => "hide",
        "plugin" => "set",
        "settings" => %{
          "direction" => "response",
          "values" => [%{"to" => %{"in" => "response_status"}, "value" => 200}]
        }
      }

      p = sections([opener("circuit_breaker", "erp", settings)], [hide, close("erp")])

      first = request_side(p)
      back = response_back(p, first, 500)
      assert back.message.status == 200
      assert %{summary: %{released: "erp", status: 500}} = close_outcome(back, "erp")

      assert %Result{status: :error, error: %Error{type: "circuit_open"}} = request_side(p)
    end

    test "an upstream that failed is the breaker step's failure" do
      settings = %{"name" => unique("erp"), "failures" => 1, "open_ms" => 10_000}
      p = sections([opener("circuit_breaker", "erp", settings)], [close("erp")])

      first = request_side(p)

      Runner.upstream_failure(
        [Runner.applied(p, first)],
        "connection",
        "refused",
        502,
        Runner.exchange(first.message)
      )

      assert %Result{status: :error, error: %Error{type: "circuit_open"}} = request_side(p)
    end

    test "a Close whose step did not run closes nothing" do
      settings = %{"name" => unique("partner"), "max_concurrent" => 1}

      choice = %{
        "type" => "choice",
        "id" => "which",
        "branches" => [
          %{
            "when" => [%{"type" => "method", "value" => "GET"}],
            "steps" => [opener("throttle", "turn", settings)]
          }
        ],
        "otherwise" => []
      }

      p = sections([choice], [close("turn")])
      post = request_side(p, %{@request | method: "POST"})
      back = response_back(p, post, 200)

      assert %{outcome: :skipped, summary: %{reason: "turn holds nothing"}} =
               close_outcome(back, "turn")
    end

    test "a preview takes no turn, and its Close closes the hold all the same" do
      settings = %{"name" => unique("partner"), "max_concurrent" => 1, "max_wait_ms" => 50}
      p = dry_sections([opener("throttle", "turn", settings)], [close("turn")])

      # A full throttle does not refuse a dry run: it takes no turn.
      {:ok, holding} = Guards.enter([guard_of(p, "turn")], 100)

      assert %Result{status: :cont} = first = Runner.run_request(p, @request)
      assert [%{id: "turn", outcome: :applied, summary: %{entered: false}}] = first.outcomes

      back = response_back(p, first, 200)
      assert %{outcome: :applied, summary: %{released: "turn"}} = close_outcome(back, "turn")
      Guards.leave(holding, {:response, 200, []})
    end

    test "a preview of an exchange the step refused refuses it again" do
      p = dry_sections([opener("throttle", "turn", %{"max_concurrent" => 1})], [close("turn")])
      refused = %{"refused" => %{"type" => "throttled", "message" => "no turn within the wait"}}
      request = Map.put(@request, :pipeline_recorded_outputs, %{"p" => %{"turn" => refused}})

      assert %Result{status: :error, error: %Error{type: "throttled", status: 429} = error} =
               Runner.run_request(p, request)

      assert error.message =~ "no turn within the wait"
    end

    defp mark(id, header) do
      %{
        "id" => id,
        "plugin" => "set",
        "settings" => %{
          "direction" => "response",
          "values" => [
            %{"to" => %{"in" => "response_headers", "name" => header}, "value" => "yes"}
          ]
        }
      }
    end

    test "a refused step set to skip to After answers 429 and runs After below its Close" do
      settings = %{
        "name" => unique("partner"),
        "max_concurrent" => 1,
        "max_wait_ms" => 50,
        "on_refusal" => "skip_to_after"
      }

      p =
        sections([opener("throttle", "turn", settings)], [
          mark("inside", "X-Inside"),
          close("turn"),
          mark("below", "X-Below")
        ])

      first = request_side(p)
      assert %Result{status: :respond, answer: answer} = refused = request_side(p)
      assert answer.status == 429
      assert {"Retry-After", "1"} in answer.headers

      assert [
               %{
                 id: "turn",
                 outcome: :responded,
                 summary: %{refused: "throttled", skipped_to: "after/1"}
               }
             ] =
               refused.outcomes

      # As the door goes on: the cascade's answer, then the response side.
      {request, applied} = Runner.finish_cascade(refused.message, [Runner.applied(p, refused)])
      exchange = Runner.exchange(request)
      # Not a cache: a pivot here would say Before answered.
      assert %{answered_own: true, answered_below: "after/1", answered_by: nil} = exchange

      back =
        Runner.run_response(
          applied,
          %{status: answer.status, headers: Map.new(answer.headers)},
          exchange
        )

      ran = back.outcomes |> List.flatten() |> Enum.map(& &1.id)
      assert "below" in ran
      refute "inside" in ran
      refute "turn-close" in ran
      assert back.message.headers["X-Below"] == "yes"

      Runner.abandon_response_fills(Runner.exchange(first.message))
    end

    test "a step takes no on_error but fail: going on would call the partner anyway" do
      go_on = Map.put(opener("throttle", "t", %{"max_concurrent" => 1}), "on_error", "continue")

      assert {:error, errors} =
               FlowCheck.check(%{"before" => [go_on], "after" => [close("t")]}, %{})

      assert inspect(errors) =~ "it takes no other on_error"
    end

    test "on_refusal is fail or skip_to_after" do
      assert {:error, errors} =
               FlowCheck.check(
                 %{
                   "before" => [
                     opener("throttle", "t", %{"max_concurrent" => 1, "on_refusal" => "later"})
                   ],
                   "after" => [close("t")]
                 },
                 %{}
               )

      assert inspect(errors) =~ "on_refusal is"
    end

    test "an Implementation of own steps runs inside the turn" do
      settings = %{"name" => unique("partner"), "max_concurrent" => 1}

      answer = %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{"status" => 201, "body" => "made here"}
      }

      p = sections([opener("throttle", "turn", settings)], [close("turn")], [answer])

      assert %Result{status: :respond, answer: %{status: 201}} = result = request_side(p)
      assert Enum.any?(result.outcomes, &(&1.id == "answer" and &1.outcome == :responded))
      Runner.abandon_response_fills(Runner.exchange(result.message))
    end
  end

  describe "the save checks of Throttle and Circuit breaker steps" do
    defp step(plugin, id),
      do: %{"id" => id, "plugin" => plugin, "settings" => %{"max_concurrent" => 2}}

    defp breaker_step(id), do: %{"id" => id, "plugin" => "circuit_breaker", "settings" => %{}}

    defp closing(of),
      do: %{"id" => "#{of}-close", "plugin" => "close", "settings" => %{"of" => of}}

    defp check_sections(sections), do: FlowCheck.check(sections, %{})

    test "a step stands in Before with its Close at After's top level" do
      assert {:ok, _sections} =
               check_sections(%{"before" => [step("throttle", "t")], "after" => [closing("t")]})

      assert {:error, errors} =
               check_sections(%{"after" => [step("throttle", "t"), closing("t")]})

      assert inspect(errors) =~ "a Throttle step stands"

      assert {:error, errors} = check_sections(%{"implementation" => [step("throttle", "t")]})
      assert inspect(errors) =~ "stands in Before only"

      nested = %{"type" => "try", "id" => "try", "steps" => [closing("t")], "catches" => []}

      assert {:error, errors} =
               check_sections(%{"before" => [step("throttle", "t")], "after" => [nested]})

      assert inspect(errors) =~ "a Close stands at the top level of After"

      cache = %{
        "type" => "around",
        "plugin" => "response_cache",
        "settings" => %{},
        "id" => "c",
        "steps" => [step("throttle", "t")]
      }

      assert {:error, errors} = check_sections(%{"before" => [cache], "after" => [closing("t")]})
      assert inspect(errors) =~ "cannot stand in a cache container"
    end

    test "each step has one Close, each Close one step" do
      assert {:error, errors} = check_sections(%{"before" => [step("throttle", "t")]})
      assert inspect(errors) =~ "Throttle t: its Close is missing from After"

      assert {:error, errors} = check_sections(%{"after" => [closing("t")]})

      assert inspect(errors) =~
               "Close t: no Throttle, Circuit breaker or Response cache step t in Before"

      assert {:error, errors} =
               check_sections(%{
                 "before" => [step("throttle", "t")],
                 "after" => [closing("t"), Map.put(closing("t"), "id", "again")]
               })

      assert inspect(errors) =~ "t is closed 2 times"
    end

    test "a change to Before alone is paired with the After it leaves as it was" do
      assert {:ok, _sections} =
               FlowCheck.check(%{"before" => [step("throttle", "t")]}, %{},
                 unchanged: %{"after" => [closing("t")]}
               )
    end

    test "the Closes stand in the reverse order of their steps" do
      before = [breaker_step("b"), step("throttle", "t")]
      log = %{"id" => "log", "plugin" => "respond", "settings" => %{"status" => 200}}

      assert {:ok, _sections} =
               check_sections(%{"before" => before, "after" => [closing("t"), log, closing("b")]})

      assert {:error, errors} =
               check_sections(%{"before" => before, "after" => [closing("b"), closing("t")]})

      assert inspect(errors) =~
               "the Closes stand in the reverse order of their steps in Before (t, b)"
    end

    test "a breaker after a throttle is warned about" do
      sections = %{
        "before" => [step("throttle", "t"), breaker_step("b")],
        "after" => [closing("b"), closing("t")]
      }

      assert {:ok, _sections, warnings} = FlowCheck.check_with_warnings(sections, %{})

      assert Enum.any?(
               warnings,
               &(&1 =~ "before b: this Circuit breaker step stands after the Throttle step t")
             )
    end
  end

  # ── A hold of any plugin (`Plugin.Provisional.Hold`) ──────────────────

  describe "a step of any plugin that holds for the rest of the exchange" do
    # A prepared Throttle step with the test plugin in its place: what the
    # runner does with a hold is the same for every plugin.
    defp holder(id, after_nodes) do
      p = sections([opener("throttle", id, %{"max_concurrent" => 1})], after_nodes)

      steps =
        Enum.map(p.flow.request, &if(&1.id == id, do: %{&1 | module: HoldTestPlugin}, else: &1))

      put_in(p.flow.request, steps)
    end

    test "the Close gives the hold back to its plugin with the response, and the plugin's summary" do
      p = holder("summed", [close("summed")])

      assert %Result{status: :cont} = first = request_side(p)
      assert [%{id: "summed", outcome: :applied, summary: %{held: "one"}}] = first.outcomes

      back = response_back(p, first, 503)
      owner = self()

      assert_received {:released, "summed", {:response, 503, %{}},
                       %{owner: ^owner, step: "summed"}}

      assert %{
               outcome: :applied,
               summary: %{released: "summed", status: 503, release: "done"}
             } = close_outcome(back, "summed")

      # The hold went with the release: the door's last cleanup finds nothing.
      Runner.abandon_response_fills(back.exchange)
      refute_received {:released, _step, _outcome, _context}
    end

    test "a hold with no summary of its own is recorded as held" do
      p = holder("plain", [close("plain")])

      assert %Result{status: :cont} = first = request_side(p)
      assert [%{id: "plain", outcome: :applied, summary: %{held: true}}] = first.outcomes

      back = response_back(p, first, 200)
      assert_received {:released, "plain", {:response, 200, _headers}, _context}
      assert %{summary: %{released: "plain", status: 200}} = close_outcome(back, "plain")
    end

    test "an upstream that failed releases with its error, and the exchange's end with not_sent" do
      p = holder("plain", [close("plain")])

      first = request_side(p)

      Runner.upstream_failure(
        [Runner.applied(p, first)],
        "connection",
        "refused",
        502,
        Runner.exchange(first.message)
      )

      assert_received {:released, "plain", {:error, "connection"}, _context}

      second = request_side(p)
      Runner.abandon_response_fills(Runner.exchange(second.message))
      assert_received {:released, "plain", :not_sent, _context}
    end

    test "a release that raises is logged, and the Close is applied all the same" do
      p = holder("raising", [close("raising")])
      first = request_side(p)
      Logger.put_module_level(Runner, :error)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          back = response_back(p, first, 200)

          assert %{outcome: :applied, summary: %{released: "raising"}} =
                   close_outcome(back, "raising")
        end)

      Logger.delete_module_level(Runner)
      assert log =~ "step raising (AlterneraProxy.HoldTestPlugin) failed to release its hold"
      assert log =~ "the release broke"
    end
  end
end
