defmodule AlterneraProxy.Pipelines.RunnerTest do
  @moduledoc """
  `Pipelines.Runner` is the only caller of plugin phases. It walks a
  pipeline's sections in order, merges the steps' directives with the
  last step to set a key winning, and keeps one faulty, unknown or
  unlicensed step from affecting the others or the exchange, as its error
  policy says.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.OutsideWork
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Result
  alias AlterneraProxy.Plugin.Provisional.Reductions

  defmodule Boom do
    use AlterneraProxy.Plugin,
      id: "boom",
      name: "Boom",
      description: "Raises in every phase.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def call(_inputs, _opts, _context), do: raise("boom")
    def editor, do: __MODULE__
    def describe(_settings), do: "boom"
  end

  defmodule Gated do
    use AlterneraProxy.Plugin,
      id: "gated",
      name: "Gated",
      description: "Licensed by the Configuration feature; raises if called.",
      feature: :configuration_plugin

    def init(_settings), do: {:ok, %{}}
    def call(_inputs, _opts, _context), do: raise("an unlicensed plugin was called")
    def editor, do: __MODULE__
    def describe(_settings), do: "gated"
  end

  defmodule Halter do
    use AlterneraProxy.Plugin,
      id: "halter",
      name: "Halter",
      description: "Returns the old reserved halt result.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def call(_inputs, _opts, _context), do: {:halt, %{status: 429}, %{}}
    def editor, do: __MODULE__
    def describe(_settings), do: "halter"
  end

  defmodule Spinner do
    use AlterneraProxy.Plugin,
      id: "spinner",
      name: "Spinner",
      description: "Does 20,000 additions on the request.",
      feature: nil

    def init(_settings), do: {:ok, %{}}

    def call(_inputs, _opts, _context) do
      _sum = Enum.reduce(1..20_000, 0, &+/2)
      {:ok, []}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "spinner"
  end

  defmodule Outsider do
    use AlterneraProxy.Plugin,
      id: "outsider",
      name: "Outsider",
      description: "Says 1.5 ms of its work ran outside the BEAM.",
      feature: nil

    def init(_settings), do: {:ok, %{}}

    def call(_inputs, _opts, _context) do
      Reductions.add_outside("WebAssembly", 1_500)
      {:ok, []}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "outsider"
  end

  defmodule Sleeper do
    use AlterneraProxy.Plugin,
      id: "sleeper",
      name: "Sleeper",
      description: "Takes 5 ms on the request.",
      feature: nil

    def init(_settings), do: {:ok, %{}}

    def call(_inputs, _opts, _context) do
      Process.sleep(5)
      {:ok, []}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "sleeper"
  end

  @request %{method: "GET", host: "api.example.com", url: "http://api.example.com/", headers: %{}}

  defp pipeline(sections, name \\ "p1") do
    Map.merge(
      %{
        id: "00000000-0000-0000-0000-00000000000#{String.length(name)}",
        name: name,
        tenant_id: "00000000-0000-0000-0000-000000000000"
      },
      sections
    )
  end

  # A prepared pipeline from stored sections.
  defp prepared(sections, name \\ "p1"), do: pipeline(Runner.prepare(sections), name)

  defp header_step(name, value),
    do: %{"plugin" => "rewrite", "settings" => %{"rewrites" => [header(name, value)]}}

  defp header(name, value), do: %{"type" => "headers", "set" => %{name => value}}

  defp config_step(settings), do: %{"plugin" => "configuration", "settings" => settings}

  # Either side's head: the test plugins' signatures name no side.
  defp raw(module, extra \\ %{}),
    do:
      Map.merge(
        %{
          plugin: module.__plugin__().id,
          module: module,
          opts: %{},
          error: nil,
          needs: [:request, :response]
        },
        extra
      )

  defp outcomes(%Result{outcomes: outcomes}), do: Enum.map(outcomes, & &1.outcome)

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    # config/test.exs silences the logger; the failure logs are part of the contract
    # (preparing logs from `Runner.Prepare`, the walk from `Runner`).
    raise_module_level(Runner, :warning)
    raise_module_level(Runner.Prepare, :warning)
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    :ok
  end

  describe "prepare/2" do
    test "fetches each plugin, injects the section's direction and prepares the settings once" do
      %{flow: %{request: [step]}} = Runner.prepare(%{on_receive: [header_step("X-A", "1")]})
      assert step.plugin == "rewrite"
      assert step.module == AlterneraProxy.Plugins.Rewrite
      assert step.opts.rewrites == [header("X-A", "1")]
      assert step.opts.direction == :request
      assert step.error == nil
      assert step.path == "on_receive/0"
      assert step.policy == :fail
      assert step.timeout_ms == 10_000
    end

    test "an On send step is prepared for the response" do
      %{flow: %{response: [step]}} = Runner.prepare(%{"on_send" => [header_step("X-R", "1")]})
      assert step.opts.direction == :response
      assert step.needs == [:response]
    end

    test "On error is prepared for both directions" do
      %{on_error: %{request: [request], response: [response]}} =
        Runner.prepare(%{on_error: [header_step("X-E", "1")]})

      assert request.opts.direction == :request
      assert response.opts.direction == :response
      assert request.path == "on_error/0"
    end

    test "an unknown plugin is kept, marked, and never called" do
      log =
        capture_log(fn ->
          %{flow: %{request: [step]}} =
            Runner.prepare(%{on_receive: [%{"plugin" => "nope", "settings" => %{}}]})

          assert step.module == nil
          assert step.error == ["plugin \"nope\" is not installed"]
        end)

      assert log =~ "nope"
    end

    test "each step carries its context per phase it runs in, and what it needs" do
      identity = %{tenant_id: "t", pipeline_id: "p", pipeline_name: "Orders"}

      %{flow: %{response: [rewrite]}, cache_version: version} =
        Runner.prepare(
          %{
            on_receive: [config_step(%{"timeout_ms" => 30_000})],
            on_send: [Map.put(header_step("X-R", "1"), "id", "tag")]
          },
          identity
        )

      assert rewrite.contexts.response ==
               %{
                 tenant_id: "t",
                 pipeline_id: "p",
                 pipeline_name: "Orders",
                 step: "tag",
                 path: "on_send/0",
                 section: :on_send,
                 side: :response,
                 phase: :response,
                 cache_version: version
               }

      assert is_binary(version)
      assert Map.keys(rewrite.contexts) == [:response]
      assert rewrite.needs == [:response]
    end

    test "a flat list is the pre-sections form: split by direction, every step continue" do
      %{flow: %{request: [request_step], response: [response_step]}} =
        Runner.prepare([
          %{
            "plugin" => "rewrite",
            "settings" => %{"direction" => "response", "rewrites" => [header("X-R", "1")]}
          },
          %{
            "plugin" => "rewrite",
            "settings" => %{"direction" => "request", "rewrites" => [header("X-A", "1")]}
          }
        ])

      assert request_step.opts.direction == :request
      assert response_step.opts.direction == :response
      assert request_step.policy == :continue
      assert response_step.policy == :continue
    end

    test "a step's error policy and timeout come from the node" do
      %{flow: %{request: [step]}} =
        Runner.prepare(%{
          on_receive: [
            header_step("X-A", "1")
            |> Map.put("on_error", "continue")
            |> Map.put("timeout_ms", 250)
          ]
        })

      assert step.policy == :continue
      assert step.timeout_ms == 250
    end

    test "settings the plugin refuses are kept with the plugin's message" do
      capture_log(fn ->
        %{flow: %{request: [step]}} =
          Runner.prepare(%{on_receive: [config_step(%{"timeout_ms" => 50})]})

        assert [message] = step.error
        assert message =~ "timeout_ms=50"
      end)
    end
  end

  describe "run_request/2" do
    test "returns a Result with the request, the directives and outcomes keyed by id and path" do
      pipeline =
        prepared(%{
          on_receive: [
            Map.put(header_step("X-A", "1"), "id", "first"),
            config_step(%{"timeout_ms" => 2000})
          ]
        })

      assert %Result{
               status: :cont,
               message: request,
               directives: directives,
               outcomes: [first, second]
             } =
               Runner.run_request(pipeline, @request)

      assert request.headers == %{"X-A" => "1"}
      assert directives == %{timeout_ms: 2000}
      # An outcome names the flow as its section; the path keeps the stored position.
      assert %{id: "first", path: "on_receive/0", section: :flow, outcome: :applied} = first
      assert %{path: "on_receive/1", outcome: :applied, plugin: "configuration"} = second
    end

    test "a step that does not run in the head phase is recorded as skipped" do
      body_step = %{
        "plugin" => "transform",
        "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
      }

      pipeline =
        prepared(%{
          on_receive: [header_step("X-A", "1"), body_step],
          on_send: [header_step("X-R", "1")]
        })

      result = Runner.run_request(pipeline, @request)

      assert result.message.headers == %{"X-A" => "1"}
      assert outcomes(result) == [:applied, :skipped]
      assert Runner.needs_phase?([pipeline], :request_body)
      assert Runner.needs_phase?([pipeline], :response)
      refute Runner.needs_phase?([pipeline], :response_body)
    end

    test "runs the steps in list order" do
      pipeline =
        prepared(%{
          on_receive: [header_step("X-Order", "first"), header_step("X-Order", "second")]
        })

      result = Runner.run_request(pipeline, @request)

      assert result.message.headers["X-Order"] == "second"
      assert outcomes(result) == [:applied, :applied]
    end

    test "directives merge last-wins within a pipeline" do
      pipeline =
        prepared(%{
          on_receive: [
            config_step(%{"timeout_ms" => 2000}),
            config_step(%{"timeout_ms" => 9000, "retry_policy" => "safe"})
          ]
        })

      assert Runner.run_request(pipeline, @request).directives == %{
               timeout_ms: 9000,
               retry_policy: :safe
             }
    end

    test "merge_directives/1 is last-wins across pipelines, outer to inner" do
      assert Runner.merge_directives([
               %{timeout_ms: 1000, retry_policy: :disabled},
               %{timeout_ms: 5000},
               %{error_detail: :pipeline}
             ]) ==
               %{timeout_ms: 5000, retry_policy: :disabled, error_detail: :pipeline}
    end

    test "merge_directives/1 lets the last Authorize step's renewal directive win" do
      first = %{url: "https://a.test:443/", value_hash: "a"}
      last = %{url: "https://a.test:443/", value_hash: "b"}

      assert Runner.merge_directives([
               %{authorization_renewal: first, timeout_ms: 1000},
               %{authorization_renewal: last, timeout_ms: 5000}
             ]) == %{authorization_renewal: last, timeout_ms: 5000}
    end

    test "merge_directives/1 unions the redaction lists, earliest entries first; an inner pipeline cannot drop one" do
      assert Runner.merge_directives([
               %{record_exchange: false, redact_headers: ["a", "b"]},
               %{record_exchange: true, redact_headers: ["b", "c"], redact_query_params: ["q"]},
               %{redact_request_body: ["p"], redact_response_body: ["r"]}
             ]) ==
               %{
                 record_exchange: true,
                 redact_headers: ["a", "b", "c"],
                 redact_query_params: ["q"],
                 redact_request_body: ["p"],
                 redact_response_body: ["r"]
               }
    end

    test "a failing step under fail ends the walk with an error; later steps do not run" do
      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        "runner-test-#{inspect(ref)}",
        [:alternera_proxy, :pipelines, :step, :error],
        fn _event, _measurements, metadata, _ -> send(test_pid, {ref, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("runner-test-#{inspect(ref)}") end)

      %{flow: %{request: after_steps}} =
        Runner.prepare(%{on_receive: [header_step("X-After", "yes")]})

      pipeline =
        pipeline(%{on_receive: [raw(Boom, %{id: "boom-1", path: "on_receive/0"}) | after_steps]})

      log =
        capture_log(fn ->
          result = Runner.run_request(pipeline, @request)
          assert result.status == :error
          assert result.message.headers == %{}
          assert [%{outcome: :failed, error: error, error_type: "crashed"}] = result.outcomes
          assert error =~ "boom"

          assert %{
                   type: "crashed",
                   step_id: "boom-1",
                   pipeline_id: "00000000-0000-0000-0000-000000000002"
                 } = result.error
        end)

      assert log =~ "boom"

      assert_received {^ref,
                       %{
                         plugin: "boom",
                         path: "on_receive/0",
                         phase: :request,
                         error_type: "crashed"
                       }}
    end

    test "a failing step under continue is recorded and later steps still run" do
      %{flow: %{request: after_steps}} =
        Runner.prepare(%{on_receive: [header_step("X-After", "yes")]})

      pipeline = pipeline(%{on_receive: [raw(Boom, %{policy: :continue}) | after_steps]})

      capture_log(fn ->
        result = Runner.run_request(pipeline, @request)
        assert result.status == :cont
        assert result.message.headers["X-After"] == "yes"
        assert [%{outcome: :failed}, %{outcome: :applied}] = result.outcomes
      end)
    end

    test "an invalid result, including the reserved halt, is an invalid_result failure" do
      capture_log(fn ->
        result = Runner.run_request(pipeline(%{on_receive: [raw(Halter)]}), @request)
        assert result.status == :error
        assert result.error.type == "invalid_result"

        assert result.message ==
                 Map.put(@request, :pipeline_state, %{
                   decisions: %{},
                   budgets: result.message.pipeline_state.budgets,
                   secrets: [],
                   building: nil
                 })

        assert [%{outcome: :failed}] = result.outcomes
      end)
    end

    test "an unknown plugin is unavailable and the rest runs" do
      capture_log(fn ->
        pipeline = prepared(%{on_receive: [%{"plugin" => "nope"}, header_step("X-A", "1")]})
        result = Runner.run_request(pipeline, @request)
        assert result.message.headers["X-A"] == "1"
        assert outcomes(result) == [:unavailable, :applied]
      end)
    end

    test "an unlicensed plugin is not called and gives no directives" do
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      %{flow: %{request: after_steps}} = Runner.prepare(%{on_receive: [header_step("X-A", "1")]})
      pipeline = pipeline(%{on_receive: [raw(Gated) | after_steps]})

      result = Runner.run_request(pipeline, @request)

      assert result.directives == %{}
      assert result.message.headers["X-A"] == "1"
      assert outcomes(result) == [:unlicensed, :applied]
    end

    # The plugin is in every edition; its proxy keys are licensed apart.
    test "a Configuration step without its licence feature passes on only plugin settings" do
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      pipeline =
        prepared(%{
          on_receive: [
            config_step(%{"timeout_ms" => 2000, "plugins" => %{"fail" => %{"status" => 418}}}),
            header_step("X-A", "1")
          ]
        })

      result = Runner.run_request(pipeline, @request)

      assert result.directives == %{plugin_settings: %{"fail" => %{"status" => 418}}}
      assert result.message.headers["X-A"] == "1"
      assert outcomes(result) == [:applied, :applied]
    end

    # The time a step ran goes on its outcome, applied or failed, as it
    # comes off the pipeline's budget (`StepOutcomes.step_time/1` sums it).
    test "each outcome carries the time its step ran" do
      %{flow: %{request: [rewrite]}} = Runner.prepare(%{on_receive: [header_step("X-A", "1")]})

      pipeline =
        pipeline(%{
          on_receive: [rewrite, raw(Sleeper), raw(Boom, %{policy: :continue})]
        })

      capture_log(fn ->
        assert %Result{outcomes: [applied, slept, failed]} =
                 Runner.run_request(pipeline, @request)

        assert %{outcome: :applied, time_us: us} = applied
        assert is_integer(us) and us >= 0
        assert %{outcome: :applied, time_us: slept_us} = slept
        assert slept_us >= 5_000
        assert %{outcome: :failed, time_us: failed_us} = failed
        assert is_integer(failed_us) and failed_us >= 0
      end)
    end

    # The work a step did goes on its outcome beside its time
    # (`Plugin.Provisional.Reductions`), applied or failed.
    test "each outcome carries the reductions its step spent" do
      %{flow: %{request: [rewrite]}} = Runner.prepare(%{on_receive: [header_step("X-A", "1")]})

      pipeline =
        pipeline(%{on_receive: [rewrite, raw(Spinner), raw(Boom, %{policy: :continue})]})

      capture_log(fn ->
        assert %Result{outcomes: [applied, spun, failed]} =
                 Runner.run_request(pipeline, @request)

        assert %{outcome: :applied, reductions: rewrite_reductions} = applied
        assert is_integer(rewrite_reductions) and rewrite_reductions > 0
        assert %{outcome: :applied, reductions: spun_reductions} = spun
        # 20,000 additions over a range are some 10,000 reductions.
        assert spun_reductions >= 10_000
        assert spun_reductions > rewrite_reductions
        assert %{outcome: :failed, reductions: failed_reductions} = failed
        assert is_integer(failed_reductions) and failed_reductions >= 0
      end)
    end

    # Work a step says ran outside the BEAM goes on its own outcome only,
    # beside the reductions it is missing from, and on the node's total.
    test "an outcome carries the work its step ran outside the BEAM" do
      pipeline = pipeline(%{on_receive: [raw(Spinner), raw(Outsider), raw(Spinner)]})
      before = OutsideWork.totals()

      assert %Result{outcomes: [first, outsider, last]} = Runner.run_request(pipeline, @request)

      assert %{outside_us: 1_500, outside: ["WebAssembly"]} = outsider
      refute Map.has_key?(first, :outside_us)
      refute Map.has_key?(last, :outside_us)
      assert Reductions.take_outside() == nil

      after_run = OutsideWork.totals()
      assert after_run.steps >= before.steps + 1
      assert after_run.us >= before.us + 1_500
    end

    test "each outcome carries the plugin id and its summary" do
      pipeline = prepared(%{on_receive: [config_step(%{"timeout_ms" => 2000})]})
      [outcome] = Runner.run_request(pipeline, @request).outcomes
      assert outcome.plugin == "configuration"
      assert outcome.summary == %{overrides: %{timeout_ms: 2000}}
    end

    test "the runner's state rides on the request and into the exchange" do
      pipeline = prepared(%{on_receive: [header_step("X-A", "1")]})
      result = Runner.run_request(pipeline, @request)

      assert %{decisions: %{}, budgets: budgets} = result.message.pipeline_state
      assert map_size(budgets) == 1
      exchange = Runner.exchange(result.message)
      assert exchange.budgets == budgets
      refute Map.has_key?(exchange.request, :pipeline_state)
    end
  end

  describe "run_response/3" do
    # Response sides unwind inner to outer (FR-016): the last applied
    # pipeline runs first, so the outer one has the last word.
    test "runs the response side of every applied pipeline, inner to outer" do
      pipelines = [
        prepared(%{on_send: [header_step("X-R", "1")]}, "a"),
        prepared(%{on_send: [header_step("X-R", "2")]}, "bb")
      ]

      result = Runner.run_response(pipelines, %{status: 200, headers: %{}})
      assert %Result{status: :cont, message: response, outcomes: [[_], [_]]} = result
      assert response.headers["X-R"] == "1"
      assert result.exchange.response == response
    end

    test "a step that raises under continue leaves the response as it was" do
      capture_log(fn ->
        response = %{status: 200, headers: %{"A" => "b"}}

        assert %Result{status: :cont, message: ^response, outcomes: [[%{outcome: :failed}]]} =
                 Runner.run_response(
                   [pipeline(%{on_send: [raw(Boom, %{policy: :continue})]})],
                   response
                 )
      end)
    end

    test "a step that raises under fail stops the phase and leaves a stop in the exchange" do
      capture_log(fn ->
        response = %{status: 200, headers: %{"A" => "b"}}

        result =
          Runner.run_response(
            [
              pipeline(%{on_send: [raw(Boom, %{id: "b"})]}),
              prepared(%{on_send: [header_step("X", "1")]}, "later")
            ],
            response
          )

        assert result.status == :error
        assert result.error.type == "crashed"
        # Inner to outer (FR-016): "later" is the inner pipeline and runs
        # before the failing outer one.
        assert [[%{outcome: :failed}], [%{outcome: :applied}]] = result.outcomes

        assert %{status: :error, error: %{step_id: "b"}, handled_by: nil} =
                 Runner.stop(result.exchange)
      end)
    end

    test "outcomes carry their step's path" do
      capture_log(fn ->
        %{flow: %{response: [rewrite]}} = Runner.prepare(%{on_send: [header_step("X-A", "1")]})
        steps = [rewrite, raw(Boom, %{path: "on_send/1", policy: :continue})]

        assert %Result{
                 outcomes: [
                   [
                     %{path: "on_send/0"},
                     %{path: "on_send/1", plugin: "boom", outcome: :failed}
                   ]
                 ]
               } =
                 Runner.run_response([pipeline(%{on_send: steps})], %{
                   status: 200,
                   headers: %{}
                 })
      end)
    end

    test "a failure on the compiled payload's keys still names its pipeline" do
      test_pid = self()
      handler = {:runner_test, System.unique_integer()}

      :telemetry.attach(
        handler,
        [:alternera_proxy, :pipelines, :step, :error],
        fn _event, _measurements, metadata, _ -> send(test_pid, {:step_error, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      compiled = %{
        pipeline_id: "compiled-id",
        pipeline_name: "c",
        tenant_id: "t",
        on_send: [raw(Boom, %{path: "on_send/0"})]
      }

      capture_log(fn -> Runner.run_response([compiled], %{status: 200, headers: %{}}) end)

      assert_receive {:step_error,
                      %{pipeline_id: "compiled-id", path: "on_send/0", phase: :response}}
    end
  end

  describe "body phases" do
    @append %{"action" => "append", "value" => "!"}

    test "needs_phase?/2 is true only for a phase some step asks for" do
      pipelines = [
        prepared(%{
          on_receive: [%{"plugin" => "transform", "settings" => %{"actions" => [@append]}}]
        })
      ]

      assert Runner.needs_phase?(pipelines, :request_body)
      refute Runner.needs_phase?(pipelines, :response_body)
    end

    test "run_body/5 runs the asking steps in pipeline then step order" do
      pipeline =
        prepared(%{
          on_receive: [
            %{"plugin" => "transform", "settings" => %{"actions" => [@append]}},
            %{"plugin" => "transform", "settings" => %{"actions" => [@append]}}
          ]
        })

      assert %Result{
               status: :cont,
               body: "x!!",
               outcomes: [[%{outcome: :applied}, %{outcome: :applied}]],
               content_type: nil
             } =
               Runner.run_body([pipeline], :request_body, "x")
    end
  end
end
