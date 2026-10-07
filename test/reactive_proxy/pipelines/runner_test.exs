defmodule ReactiveProxy.Pipelines.RunnerTest do
  @moduledoc """
  `Pipelines.Runner` is the only caller of plugin phases. It runs a
  pipeline's steps in list order, merges the steps' directives earliest
  first, and keeps one faulty, unknown or unlicensed step from affecting the
  others or the exchange.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Pipelines.Runner

  defmodule Boom do
    use ReactiveProxy.Plugin,
      id: "boom",
      name: "Boom",
      description: "Raises in every phase.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def requirements(_opts), do: [:request, :response]
    def request(_request, _opts, _context), do: raise("boom")
    def response(_response, _opts, _context), do: raise("boom")
    def editor, do: __MODULE__
    def describe(_settings), do: "boom"
  end

  defmodule Halter do
    use ReactiveProxy.Plugin,
      id: "halter",
      name: "Halter",
      description: "Returns the reserved halt result.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def request(_request, _opts, _context), do: {:halt, %{status: 429}, %{}}
    def editor, do: __MODULE__
    def describe(_settings), do: "halter"
  end

  @request %{method: "GET", host: "api.example.com", url: "http://api.example.com/", headers: %{}}

  defp pipeline(steps, name \\ "p1") do
    %{
      id: "00000000-0000-0000-0000-00000000000#{String.length(name)}",
      name: name,
      tenant_id: "00000000-0000-0000-0000-000000000000",
      steps: steps
    }
  end

  defp header_step(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"direction" => "request", "rewrites" => [header(name, value)]}
    }

  defp header(name, value), do: %{"type" => "headers", "set" => %{name => value}}

  defp config_step(settings), do: %{"plugin" => "configuration", "settings" => settings}

  defp raw(module), do: %{plugin: module.__plugin__().id, module: module, opts: %{}, error: nil}

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    # config/test.exs silences the logger; the failure logs are part of the contract.
    Logger.put_module_level(Runner, :warning)

    on_exit(fn ->
      Licensing.delete_test_override(:features)
      Logger.delete_module_level(Runner)
    end)

    :ok
  end

  describe "prepare/2" do
    test "fetches each plugin and prepares its settings once" do
      [step] = Runner.prepare([header_step("X-A", "1")])
      assert step.plugin == "rewrite"
      assert step.module == ReactiveProxy.Plugins.Rewrite
      assert step.opts.rewrites == [header("X-A", "1")]
      assert step.error == nil
    end

    test "an unknown plugin is kept, marked, and never called" do
      log =
        capture_log(fn ->
          [step] = Runner.prepare([%{"plugin" => "nope", "settings" => %{}}])
          assert step.module == nil
          assert step.error == ["plugin \"nope\" is not installed"]
        end)

      assert log =~ "nope"
    end

    test "each step carries its context per phase it runs in, and what it needs" do
      identity = %{tenant_id: "t", pipeline_id: "p", pipeline_name: "Orders"}

      [_config, transform] =
        Runner.prepare(
          [
            config_step(%{"timeout_ms" => 30_000}),
            %{
              "plugin" => "rewrite",
              "settings" => %{
                "direction" => "response",
                "rewrites" => [header("X-R", "1")]
              }
            }
          ],
          identity
        )

      assert transform.contexts.response ==
               %{
                 tenant_id: "t",
                 pipeline_id: "p",
                 pipeline_name: "Orders",
                 step: 1,
                 phase: :response
               }

      # Only the phases the step runs in get a context: Rewrite exports
      # request/3 too, but a response step does not run there.
      assert Map.keys(transform.contexts) == [:response]
      assert transform.needs == [:response]
    end

    test "a step runs in the request phase only when its requirements name it" do
      response_step = %{
        "plugin" => "rewrite",
        "settings" => %{"direction" => "response", "rewrites" => [header("X-R", "1")]}
      }

      body_step = %{
        "plugin" => "transform",
        "settings" => %{
          "direction" => "request",
          "actions" => [%{"action" => "append", "value" => "!"}]
        }
      }

      steps = Runner.prepare([header_step("X-A", "1"), response_step, body_step])

      {request, _directives, outcomes} = Runner.run_request(pipeline(steps), @request)

      assert request.headers == %{"X-A" => "1"}
      assert Enum.map(outcomes, & &1.outcome) == [:applied, :skipped, :skipped]
      assert Runner.needs_phase?([pipeline(steps)], :request_body)
      assert Runner.needs_phase?([pipeline(steps)], :response)
      refute Runner.needs_phase?([pipeline(steps)], :response_body)
    end

    test "settings the plugin refuses are kept with the plugin's message" do
      capture_log(fn ->
        [step] = Runner.prepare([config_step(%{"timeout_ms" => 50})])
        assert [message] = step.error
        assert message =~ "timeout_ms=50"
      end)
    end
  end

  describe "run_request/2" do
    test "runs the steps in list order" do
      steps = Runner.prepare([header_step("X-Order", "first"), header_step("X-Order", "second")])
      {request, _directives, outcomes} = Runner.run_request(pipeline(steps), @request)

      assert request.headers["X-Order"] == "second"
      assert Enum.map(outcomes, & &1.outcome) == [:applied, :applied]
    end

    test "the same plugin may appear twice" do
      steps = Runner.prepare([header_step("X-A", "1"), header_step("X-B", "2")])
      {request, _directives, _outcomes} = Runner.run_request(pipeline(steps), @request)
      assert request.headers["X-A"] == "1"
      assert request.headers["X-B"] == "2"
    end

    test "directives merge earliest first within a pipeline" do
      steps =
        Runner.prepare([
          config_step(%{"timeout_ms" => 2000}),
          config_step(%{"timeout_ms" => 9000, "retry_policy" => "safe"})
        ])

      {_request, directives, _outcomes} = Runner.run_request(pipeline(steps), @request)
      assert directives == %{timeout_ms: 2000, retry_policy: :safe}
    end

    test "merge_directives/1 is earliest-wins across pipelines" do
      assert Runner.merge_directives([
               %{timeout_ms: 1000},
               %{timeout_ms: 5000, retry_policy: :safe}
             ]) ==
               %{timeout_ms: 1000, retry_policy: :safe}
    end

    test "a step that raises is logged, recorded and skipped; later steps still run" do
      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        "runner-test-#{inspect(ref)}",
        [:reactive_proxy, :pipelines, :step, :error],
        fn _event, _measurements, metadata, _ -> send(test_pid, {ref, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("runner-test-#{inspect(ref)}") end)

      steps = [raw(Boom) | Runner.prepare([header_step("X-After", "yes")])]

      log =
        capture_log(fn ->
          {request, _directives, outcomes} = Runner.run_request(pipeline(steps), @request)
          assert request.headers["X-After"] == "yes"
          assert [%{outcome: :failed, error: error}, %{outcome: :applied}] = outcomes
          assert error =~ "boom"
        end)

      assert log =~ "boom"
      assert_received {^ref, %{plugin: "boom", step: 0, phase: :request}}
    end

    test "an invalid result, including the reserved halt, is a failed step" do
      capture_log(fn ->
        {request, _d, [outcome]} = Runner.run_request(pipeline([raw(Halter)]), @request)
        assert request == @request
        assert outcome.outcome == :failed
      end)
    end

    test "an unknown plugin is unavailable and the rest runs" do
      capture_log(fn ->
        steps = Runner.prepare([%{"plugin" => "nope"}, header_step("X-A", "1")])
        {request, _d, outcomes} = Runner.run_request(pipeline(steps), @request)
        assert request.headers["X-A"] == "1"
        assert Enum.map(outcomes, & &1.outcome) == [:unavailable, :applied]
      end)
    end

    test "an unlicensed plugin is not called and gives no directives" do
      Licensing.put_test_override(:features, %{configuration_plugin: false})
      steps = Runner.prepare([config_step(%{"timeout_ms" => 2000}), header_step("X-A", "1")])

      {request, directives, outcomes} = Runner.run_request(pipeline(steps), @request)

      assert directives == %{}
      assert request.headers["X-A"] == "1"
      assert Enum.map(outcomes, & &1.outcome) == [:unlicensed, :applied]
    end

    test "each outcome carries the plugin id and its summary" do
      steps = Runner.prepare([config_step(%{"timeout_ms" => 2000})])
      {_r, _d, [outcome]} = Runner.run_request(pipeline(steps), @request)
      assert outcome.plugin == "configuration"
      assert outcome.summary == %{overrides: %{timeout_ms: 2000}}
    end
  end

  describe "run_response/2" do
    test "runs the response phase of every applied pipeline, in order" do
      first = %{
        "plugin" => "rewrite",
        "settings" => %{
          "direction" => "response",
          "rewrites" => [%{"type" => "headers", "set" => %{"X-R" => "1"}}]
        }
      }

      second = %{
        "plugin" => "rewrite",
        "settings" => %{
          "direction" => "response",
          "rewrites" => [%{"type" => "headers", "set" => %{"X-R" => "2"}}]
        }
      }

      pipelines = [
        pipeline(Runner.prepare([first]), "a"),
        pipeline(Runner.prepare([second]), "bb")
      ]

      {response, _outcomes} = Runner.run_response(pipelines, %{status: 200, headers: %{}})
      assert response.headers["X-R"] == "2"
    end

    test "a step that raises in the response phase leaves the response as it was" do
      capture_log(fn ->
        response = %{status: 200, headers: %{"A" => "b"}}

        assert {^response, [[%{outcome: :failed}]]} =
                 Runner.run_response([pipeline([raw(Boom)])], response)
      end)
    end

    test "outcomes carry their step's position, counting the steps that did not ask" do
      capture_log(fn ->
        steps = Runner.prepare([header_step("X-A", "1")]) ++ [raw(Boom)]

        assert {_response, [[%{step: 1, plugin: "boom", outcome: :failed}]]} =
                 Runner.run_response([pipeline(steps)], %{status: 200, headers: %{}})
      end)
    end

    test "a failure on the compiled payload's keys still names its pipeline" do
      test_pid = self()
      handler = {:runner_test, System.unique_integer()}

      :telemetry.attach(
        handler,
        [:reactive_proxy, :pipelines, :step, :error],
        fn _event, _measurements, metadata, _ -> send(test_pid, {:step_error, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      compiled = %{
        pipeline_id: "compiled-id",
        pipeline_name: "c",
        tenant_id: "t",
        steps: [raw(Boom)]
      }

      capture_log(fn -> Runner.run_response([compiled], %{status: 200, headers: %{}}) end)

      assert_receive {:step_error, %{pipeline_id: "compiled-id", step: 0, phase: :response}}
    end
  end

  describe "body phases" do
    @append %{"action" => "append", "value" => "!"}

    test "needs_phase?/2 is true only for a phase some step asks for" do
      pipelines = [
        pipeline(
          Runner.prepare([
            %{
              "plugin" => "transform",
              "settings" => %{"direction" => "request", "actions" => [@append]}
            }
          ])
        )
      ]

      assert Runner.needs_phase?(pipelines, :request_body)
      refute Runner.needs_phase?(pipelines, :response_body)
    end

    test "run_body/4 runs the asking steps in pipeline then step order" do
      steps =
        Runner.prepare([
          %{
            "plugin" => "transform",
            "settings" => %{"direction" => "request", "actions" => [@append]}
          },
          %{
            "plugin" => "transform",
            "settings" => %{"direction" => "request", "actions" => [@append]}
          }
        ])

      assert {"x!!", [[%{outcome: :applied}, %{outcome: :applied}]], nil} =
               Runner.run_body([pipeline(steps)], :request_body, "x")
    end
  end
end
