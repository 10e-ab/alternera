defmodule AlterneraProxy.Pipelines.Constructs.AsyncTest do
  @moduledoc """
  An `async` step starts another pipeline in an exchange of its own and
  goes on at once: the run is a forward call carrying a harness around the
  callee (`Pipelines.AsyncRun`), made in a task `Pipelines.AsyncRuns`
  counts against the tenant's and the step's slots.

  The forward call is a stub that reports the call to the test (the run's
  task has the exchange's process, this test's, as its first `$callers`)
  and answers at once, or once released when a test holds it.

  async: false: points the VM-wide `:forward_call` and `:max_async_runs`
  at test values.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.AsyncRun
  alias AlterneraProxy.Pipelines.AsyncRuns
  alias AlterneraProxy.Pipelines.Constructs.Async
  alias AlterneraProxy.Pipelines.Evaluator
  alias AlterneraProxy.Pipelines.Runner

  defmodule StubCall do
    @moduledoc false
    # Reports the call to the test, then answers; held until released when
    # `:async_stub_hold` is set.
    def request(call, opts) do
      [test | _] = Process.get(:"$callers")
      send(test, {:async_call, call, opts, self()})

      if Application.get_env(:alternera_proxy, :async_stub_hold, false) do
        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end
      end

      {:ok,
       %{status: 200, headers: [], body: "", exchange_id: Keyword.fetch!(opts, :exchange_id)}}
    end
  end

  defmodule FailingCall do
    @moduledoc false
    def request(_call, _opts), do: {:error, "timeout", "the run ran out of time"}
  end

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}, id: "parent"}

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    on_exit(fn ->
      :ets.delete(:pipelines_cache, {tenant, :pipelines})
      Application.delete_env(:alternera_proxy, :async_stub_hold)
      Application.delete_env(:alternera_proxy, :max_async_runs)

      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    # The started pipeline: returns its input.
    cache(tenant, [
      stored(tenant, "audit", %{
        implementation: [
          %{"id" => "ret", "plugin" => "return", "settings" => %{"value" => "${input.order}"}}
        ]
      })
    ])

    %{tenant: tenant}
  end

  defp cache(tenant, pipelines),
    do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

  defp stored(tenant, id, sections) do
    Map.merge(
      %{
        id: id,
        name: id,
        tenant_id: tenant,
        enabled: true,
        before: [],
        implementation: [],
        after: [],
        on_error: []
      },
      sections
    )
  end

  defp caller(tenant, steps) do
    %{id: "caller", name: "caller", tenant_id: tenant, revision: 5}
    |> Map.merge(
      Runner.prepare(%{on_receive: steps}, %{tenant_id: tenant, pipeline_id: "caller"})
    )
  end

  defp async(settings \\ %{}) do
    %{
      "id" => "audit-step",
      "type" => "async",
      "settings" =>
        Map.merge(
          %{
            "pipeline_id" => "audit",
            "proxy_user_id" => "named-user",
            "inputs" => [%{"name" => "order", "value" => "42"}]
          },
          settings
        )
    }
  end

  # A step after the Async step: the exchange goes on past it.
  defp after_step,
    do: %{
      "id" => "after",
      "plugin" => "rewrite",
      "settings" => %{
        "rewrites" => [
          %{"type" => "headers", "set" => %{"x-run" => "${steps.audit-step.exchange_id}"}}
        ]
      }
    }

  defp run(tenant, steps, request \\ @request),
    do: Runner.run_request(caller(tenant, steps), request)

  defp entry(result, id), do: Enum.find(List.flatten(result.outcomes), &(&1.id == id))

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("the condition never held")
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  describe "settings" do
    test "default the rest and refuse what they do not know" do
      assert {:ok,
              %{
                pipeline_id: "p",
                proxy_user_id: nil,
                inputs: [],
                run_timeout_ms: 10_000,
                when_full: :fail,
                max_parallel: nil,
                record_runs?: true
              }} = Async.init(%{"pipeline_id" => " p "})

      assert {:error, ["an async step names the pipeline it starts (pipeline_id)"]} =
               Async.init(%{"pipeline_id" => "  "})

      assert {:error, ["unknown Async setting(s): targets"]} =
               Async.init(%{"pipeline_id" => "p", "targets" => []})

      assert {:error, ["Async: when_full is fail or skip" <> _]} =
               Async.init(%{"pipeline_id" => "p", "when_full" => "queue"})

      assert {:error, ["Async: run_timeout_ms is a whole number from 1 to 600000"]} =
               Async.init(%{"pipeline_id" => "p", "run_timeout_ms" => 600_001})

      assert {:error, ["Async: max_parallel is a whole number from 1 to 1000"]} =
               Async.init(%{"pipeline_id" => "p", "max_parallel" => 0})

      assert {:error, ["Async: record_runs is true or false"]} =
               Async.init(%{"pipeline_id" => "p", "record_runs" => "no"})

      assert {:error, ["Async: proxy_user_id is a proxy user's id"]} =
               Async.init(%{"pipeline_id" => "p", "proxy_user_id" => 7})

      assert {:error, ["Async: input 2: a is passed twice"]} =
               Async.init(%{
                 "pipeline_id" => "p",
                 "inputs" => [%{"name" => "a", "value" => "x"}, %{"name" => "a", "value" => "y"}]
               })
    end

    test "run in the head phase unless an input reads the side's body" do
      {:ok, head} = Async.init(%{"pipeline_id" => "p"})

      {:ok, held} =
        Async.init(%{
          "pipeline_id" => "p",
          "inputs" => [%{"name" => "b", "from" => %{"in" => "request_body"}}]
        })

      assert Async.requirements(head) == [:request]
      assert Async.neutral?(head)
      assert Async.requirements(held) == [:request_body]
      refute Async.neutral?(held)
    end
  end

  describe "a run" do
    test "is started with the step's inputs and the exchange goes on at once", %{tenant: t} do
      result = run(t, [async(), after_step()])

      assert result.status == :cont
      step = entry(result, "audit-step")
      assert step.outcome == :started
      run_id = step.summary.exchange_id
      assert step.summary.pipeline_id == "audit"
      assert step.outputs == %{"exchange_id" => run_id}
      assert entry(result, "after").outcome == :applied
      assert result.message.headers["x-run"] == run_id

      assert_receive {:async_call, call, opts, _task}
      assert opts[:exchange_id] == run_id

      assert %{
               method: "GET",
               url: "http://async.alternera/caller/audit-step",
               tenant_id: ^t,
               proxy_user_id: "named-user",
               timeout_ms: 10_000,
               parent_exchange_id: "parent",
               depth: 1,
               candidates: [harness]
             } = call

      refute Map.has_key?(call, :as_own_user)
      refute Map.has_key?(call, :record_exchange)
      # A called pipeline's run is that pipeline's own, not a marked row.
      refute Map.has_key?(harness, :async_by)

      # The harness runs the pipeline with the values and answers with
      # what it returned, as the run's exchange runs it.
      {answered, _applied} =
        Evaluator.run_cascade(Map.merge(@request, %{url: call.url, tenant_id: t}), t, [harness])

      assert answered.pipeline_vars["trigger_result"] == "42"
    end

    test "made without a named user is the exchange's own, which needs no grant",
         %{tenant: t} do
      request = Map.put(@request, :auth_info, %{proxy_user_id: "signed-in"})
      settings = Map.delete(async()["settings"], "proxy_user_id")

      result = run(t, [%{async() | "settings" => settings}], request)

      assert entry(result, "audit-step").outcome == :started
      assert_receive {:async_call, %{proxy_user_id: "signed-in", as_own_user: true}, _, _}
    end

    test "without a named user or a signed-in one fails no_proxy_user and starts nothing",
         %{tenant: t} do
      settings = Map.delete(async()["settings"], "proxy_user_id")

      {result, _log} = with_log(fn -> run(t, [%{async() | "settings" => settings}]) end)

      assert result.status == :error
      assert result.error.type == "no_proxy_user"
      refute_receive {:async_call, _, _, _}, 100
    end

    test "of a pipeline that does not exist fails not_found", %{tenant: t} do
      {result, _log} =
        with_log(fn -> run(t, [async(%{"pipeline_id" => "gone"})]) end)

      assert result.error.type == "not_found"
      refute_receive {:async_call, _, _, _}, 100
    end

    test "with record_runs false is not recorded", %{tenant: t} do
      result = run(t, [async(%{"record_runs" => false})])
      assert_receive {:async_call, %{record_exchange: false}, _, _}
      assert %{summary: %{recorded: false}} = entry(result, "audit-step")
    end

    test "is given the step's time limit", %{tenant: t} do
      run(t, [async(%{"run_timeout_ms" => 1_500})])
      assert_receive {:async_call, %{timeout_ms: 1_500}, _, _}
    end

    test "a failed run never reaches the exchange, and frees its slot", %{tenant: t} do
      Application.put_env(:alternera_proxy, :forward_call, FailingCall)

      result = run(t, [async(), after_step()])
      assert result.status == :cont
      assert entry(result, "audit-step").outcome == :started
      eventually(fn -> AsyncRuns.in_flight(t) == 0 end)
    end
  end

  describe "in a dry run" do
    @dry Map.put(@request, :pipeline_dry_run, true)

    test "the pipeline runs in place, its steps the step's calls, and nothing starts",
         %{tenant: t} do
      result = run(t, [async(), after_step()], @dry)

      assert result.status == :cont
      step = entry(result, "audit-step")
      assert step.outcome == :started
      assert %{dry_run: true, pipeline_id: "audit", exchange_id: run_id} = step.summary
      refute Map.has_key?(step.summary, :run_error)
      assert step.inputs == %{"order" => "42"}
      assert [%{id: "ret", outcome: :applied}] = step.calls
      assert result.message.headers["x-run"] == run_id
      refute_receive {:async_call, _, _, _}, 100
    end

    test "own steps see the run's request, and what they do to the message is dropped",
         %{tenant: t} do
      steps = [
        %{
          "id" => "mark",
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [
              %{"type" => "headers", "set" => %{"x-in-run" => "${input.order} ${host}"}}
            ]
          }
        },
        %{"id" => "ret", "plugin" => "return", "settings" => %{"value" => "${header.x-in-run}"}}
      ]

      result = run(t, [Map.put(inline(), "steps", steps)], @dry)

      step = entry(result, "audit-step")
      assert %{dry_run: true, inline: true} = step.summary
      assert [%{id: "mark", outcome: :applied}, %{id: "ret"}] = step.calls
      refute Map.has_key?(result.message.headers, "x-in-run")
      assert result.message.url == @request.url
    end

    test "own steps see the run's client and sign-in, not the starting request's",
         %{tenant: t} do
      branch = fn id, condition ->
        %{
          "id" => id,
          "when" => [condition],
          "steps" => [
            %{"id" => "#{id}-hit", "plugin" => "return", "settings" => %{"value" => id}}
          ]
        }
      end

      choice = %{
        "id" => "who",
        "type" => "choice",
        "branches" => [
          branch.("parent-client", %{
            "type" => "client_ip",
            "operator" => "equals",
            "value" => "10.0.0.9"
          }),
          branch.("parent-user", %{
            "type" => "proxy_user",
            "operator" => "equals",
            "value" => "parent-user"
          }),
          branch.("run-user", %{
            "type" => "proxy_user",
            "operator" => "equals",
            "value" => "named-user"
          })
        ]
      }

      request =
        Map.merge(@dry, %{
          client_ip: "10.0.0.9",
          auth_info: %{proxy_user_id: "parent-user", method: "basic"}
        })

      result = run(t, [Map.put(inline(), "steps", [choice])], request)

      ran = entry(result, "audit-step").calls |> Enum.map(& &1.id)
      assert "run-user-hit" in ran
      refute "parent-client-hit" in ran
      refute "parent-user-hit" in ran
    end

    test "a failure is recorded under the step and does not fail it", %{tenant: t} do
      failing = %{
        "id" => "boom",
        "plugin" => "fail",
        "settings" => %{"type" => "audit_down", "message" => "no audit"}
      }

      result = run(t, [Map.put(inline(), "steps", [failing]), after_step()], @dry)

      assert result.status == :cont
      step = entry(result, "audit-step")
      assert step.outcome == :started
      assert step.summary.run_error == %{type: "audit_down", message: "no audit"}
      assert [%{id: "boom", outcome: :failed}] = step.calls
      assert entry(result, "after").outcome == :applied
    end

    test "needs no proxy user and takes no slot", %{tenant: t} do
      Application.put_env(:alternera_proxy, :max_async_runs, 0)
      step = async() |> update_in(["settings"], &Map.delete(&1, "proxy_user_id"))

      result = run(t, [step], @dry)

      assert entry(result, "audit-step").outcome == :started
    end

    test "a pipeline that does not exist still fails the step not_found", %{tenant: t} do
      result = run(t, [async(%{"pipeline_id" => "gone"})], @dry)
      assert %{outcome: :failed} = entry(result, "audit-step")
    end
  end

  describe "slots" do
    setup do
      Application.put_env(:alternera_proxy, :async_stub_hold, true)
      :ok
    end

    test "a full tenant fails the step async_full by default", %{tenant: t} do
      Application.put_env(:alternera_proxy, :max_async_runs, 1)

      assert entry(run(t, [async()]), "audit-step").outcome == :started
      assert_receive {:async_call, _, _, task}
      assert AsyncRuns.in_flight(t) == 1

      {result, _log} = with_log(fn -> run(t, [async()]) end)
      assert result.status == :error
      assert result.error.type == "async_full"
      assert result.error.message =~ "already has its 1 run in flight on this node"

      send(task, :release)
      eventually(fn -> AsyncRuns.in_flight(t) == 0 end)
      assert entry(run(t, [async()]), "audit-step").outcome == :started
      assert_receive {:async_call, _, _, task}
      send(task, :release)
    end

    test "a tenant whose Async runs is 0 says so rather than full", %{tenant: t} do
      Application.put_env(:alternera_proxy, :max_async_runs, 0)

      {result, _log} = with_log(fn -> run(t, [async()]) end)
      assert result.error.type == "async_full"
      assert result.error.message =~ "Async runs setting is 0, so no run starts"
      refute_receive {:async_call, _, _, _}
    end

    test "with when_full skip the step is skipped and the exchange goes on", %{tenant: t} do
      Application.put_env(:alternera_proxy, :max_async_runs, 1)

      run(t, [async()])
      assert_receive {:async_call, _, _, task}

      result = run(t, [async(%{"when_full" => "skip"}), after_step()])

      assert result.status == :cont
      assert %{outcome: :skipped, summary: %{reason: "async_full"}} = entry(result, "audit-step")
      assert entry(result, "after").outcome == :applied

      send(task, :release)
    end

    test "max_parallel bounds one step's runs within the tenant's", %{tenant: t} do
      step = async(%{"max_parallel" => 1})

      run(t, [step])
      assert_receive {:async_call, _, _, task}

      {result, _log} = with_log(fn -> run(t, [step]) end)
      assert result.error.type == "async_full"
      assert result.error.message =~ "max_parallel"
      assert AsyncRuns.step_in_flight({"caller", "audit-step"}) == 1

      # Another step of the tenant still has room.
      other = %{async() | "id" => "other-step"}
      assert entry(run(t, [other]), "other-step").outcome == :started
      assert_receive {:async_call, _, _, other_task}

      send(task, :release)
      send(other_task, :release)
      eventually(fn -> AsyncRuns.in_flight(t) == 0 end)
    end

    test "a run killed outright gives its slot back", %{tenant: t} do
      run(t, [async()])
      assert_receive {:async_call, _, _, task}
      assert AsyncRuns.in_flight(t) == 1

      Process.exit(task, :kill)
      eventually(fn -> AsyncRuns.in_flight(t) == 0 end)
    end
  end

  # The run's task logs its failure (`AsyncRun.run/1`), here in the test's
  # own process, whose log the capture sees.
  describe "inline steps" do
    # An Async that holds its steps: no pipeline_id, the steps beside the
    # settings, reading only its inputs.
    defp inline(settings \\ %{}) do
      %{
        "id" => "audit-step",
        "type" => "async",
        "settings" =>
          Map.merge(
            %{
              "proxy_user_id" => "named-user",
              "inputs" => [%{"name" => "order", "value" => "42"}]
            },
            settings
          ),
        "steps" => [
          %{"id" => "ret", "plugin" => "return", "settings" => %{"value" => "${input.order}"}}
        ]
      }
    end

    defp prepared_step(prepared, id) do
      prepared
      |> Map.values()
      |> List.flatten()
      |> Enum.flat_map(fn
        %{} = section -> section |> Map.values() |> List.flatten()
        other -> [other]
      end)
      |> Enum.find(&match?(%{id: ^id}, &1))
    end

    test "settings without a pipeline are an inline scope's and call nothing" do
      assert {:ok, %{pipeline_id: nil} = opts} = Async.init(%{})
      assert Async.calls(opts) == []
      assert Async.describe(%{}) == "Starts its own steps"
      assert "not_found" not in Async.raises(%{})
    end

    test "are started as a run of their own, marked inline, not as a pipeline", %{tenant: t} do
      result = run(t, [inline(), after_step()])

      assert result.status == :cont
      step = entry(result, "audit-step")
      assert step.outcome == :started
      run_id = step.summary.exchange_id
      assert step.summary == %{inline: true, exchange_id: run_id}
      assert result.message.headers["x-run"] == run_id

      assert_receive {:async_call, call, _opts, _task}
      assert %{url: "http://async.alternera/caller/audit-step", candidates: [harness]} = call

      # The harness says which step's run it is, so the run is written as
      # one row of the holding pipeline marked as the scope's run.
      assert %{pipeline_id: "caller", step_id: "audit-step", exchange_id: "parent", path: path} =
               harness.async_by

      assert is_binary(path)
      # Recorded at the holding pipeline's revision, the run's and a failed
      # run's row alike.
      assert harness.revision == 5

      {answered, _applied} =
        Evaluator.run_cascade(Map.merge(@request, %{url: call.url, tenant_id: t}), t, [harness])

      assert answered.pipeline_vars["trigger_result"] == "42"
    end

    test "are prepared as request steps of the run even when the step stands in After",
         %{tenant: t} do
      prepared =
        Runner.prepare(%{on_send: [inline()]}, %{tenant_id: t, pipeline_id: "caller"})

      step = prepared_step(prepared, "audit-step")
      callee = step.opts.callee

      assert callee.inline? and callee.id == "caller"
      assert [%{id: "ret", path: "on_send/0/async/0"}] = callee.flow.request
      assert [%{id: "ret"}] = callee.flow.call.request
      assert Map.keys(callee.flow.call) == [:request]
      assert callee.flow.response == []
    end
  end

  test "a failed run is logged with the step, the pipeline and the error" do
    Application.put_env(:alternera_proxy, :forward_call, FailingCall)

    spec = %{
      callee: %{id: "audit", name: "audit", tenant_id: "t"},
      values: %{},
      fields: %{tenant_id: "t", depth: 1},
      proxy_user_id: "u",
      own_user?: false,
      timeout_ms: 1_000,
      record?: true,
      exchange_id: "run-1",
      started_by: %{pipeline: "caller", step: "audit-step"}
    }

    # The test env logs at `:none`; a module level lets the warning through.
    Logger.put_module_level(AsyncRun, :warning)
    on_exit(fn -> Logger.delete_module_level(AsyncRun) end)

    log = capture_log(fn -> assert :ok = AsyncRun.run(spec) end)

    assert log =~ ~s([AsyncRun] the run run-1 of step "audit-step" of pipeline "caller")
    assert log =~ "failed: timeout: the run ran out of time"
  end

  test "a run's URL names the pipeline and step that started it, encoded" do
    assert AsyncRun.url("Orders API", "audit") == "http://async.alternera/Orders%20API/audit"
    assert AsyncRun.url(nil, "audit") == "http://async.alternera/-/audit"
    assert String.starts_with?(AsyncRun.url("p", "s"), AsyncRun.url_prefix())
  end
end
