defmodule ReactiveProxy.Pipelines.RunnerFailureTest do
  @moduledoc """
  A step that fails in any way — a raise, a throw, an exit, an invalid
  result, or an `init/1` that raises when the steps are prepared — is
  logged with its pipeline, its step and the exchange, emitted as
  `[:reactive_proxy, :pipelines, :step, :error]`, recorded as failed or
  unavailable, and never keeps the pipeline's other steps from running.
  """
  # async: false — the log lines are part of the contract, and the Runner's
  # module log level is global: an async test resetting it on exit would
  # race these captures.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ReactiveProxy.Pipelines.Runner

  defmodule Thrower do
    use ReactiveProxy.Plugin,
      id: "thrower",
      name: "Thrower",
      description: "Throws in every phase.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def requirements(_opts), do: [:request, :response, :request_body]
    def request(_request, _opts, _context), do: throw(:thrown)
    def response(_response, _opts, _context), do: throw(:thrown)
    def request_body(_body, _opts, _context), do: throw(:thrown)
    def editor, do: __MODULE__
    def describe(_settings), do: "thrower"
  end

  defmodule Exiter do
    use ReactiveProxy.Plugin,
      id: "exiter",
      name: "Exiter",
      description: "Exits in every phase.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def requirements(_opts), do: [:request, :response, :request_body]
    def request(_request, _opts, _context), do: exit(:gone)
    def response(_response, _opts, _context), do: exit(:gone)
    def request_body(_body, _opts, _context), do: exit(:gone)
    def editor, do: __MODULE__
    def describe(_settings), do: "exiter"
  end

  defmodule Raiser do
    use ReactiveProxy.Plugin,
      id: "body_raiser",
      name: "Body raiser",
      description: "Raises in the body phase.",
      feature: nil

    def init(_settings), do: {:ok, %{}}
    def requirements(_opts), do: [:request_body]
    def request_body(_body, _opts, _context), do: raise("body boom")
    def editor, do: __MODULE__
    def describe(_settings), do: "body raiser"
  end

  @request %{
    method: "GET",
    host: "api.example.com",
    url: "http://api.example.com/",
    headers: %{},
    id: "0192f0aa-0000-7000-8000-00000000e1d1"
  }

  @append %{
    "plugin" => "transform",
    "settings" => %{
      "direction" => "request",
      "actions" => [%{"action" => "append", "value" => "!"}]
    }
  }

  @header %{
    "plugin" => "rewrite",
    "settings" => %{
      "direction" => "request",
      "rewrites" => [%{"type" => "headers", "set" => %{"X-After" => "yes"}}]
    }
  }

  defp pipeline(steps, extra \\ %{}) do
    Map.merge(
      %{
        id: "00000000-0000-0000-0000-0000000000aa",
        name: "Failing",
        tenant_id: "00000000-0000-0000-0000-000000000000",
        steps: steps
      },
      extra
    )
  end

  defp raw(module) do
    %{
      plugin: module.__plugin__().id,
      module: module,
      feature: nil,
      opts: %{},
      error: nil,
      needs: module.requirements(%{})
    }
  end

  defp attach_step_errors do
    test_pid = self()
    handler = {:runner_failure_test, System.unique_integer()}

    :telemetry.attach(
      handler,
      [:reactive_proxy, :pipelines, :step, :error],
      fn _event, _measurements, metadata, _ -> send(test_pid, {:step_error, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  setup do
    # config/test.exs silences the logger; the failure logs are part of the contract.
    Logger.put_module_level(Runner, :warning)
    on_exit(fn -> Logger.delete_module_level(Runner) end)
    attach_step_errors()
    :ok
  end

  describe "a throw or an exit is a failed step, like a raise" do
    for module <- [Thrower, Exiter] do
      test "#{inspect(module)} in the request phase" do
        steps = [raw(unquote(module)) | Runner.prepare([@header])]

        log =
          capture_log(fn ->
            {request, _directives, outcomes} = Runner.run_request(pipeline(steps), @request)
            assert request.headers["X-After"] == "yes"
            assert [%{outcome: :failed, error: error}, %{outcome: :applied}] = outcomes
            assert is_binary(error)
          end)

        assert log =~ "failed in request"
        assert_received {:step_error, %{step: 0, phase: :request}}
      end

      test "#{inspect(module)} in the response phase" do
        response = %{status: 200, headers: %{"A" => "b"}}

        capture_log(fn ->
          assert {^response, [[%{outcome: :failed}]]} =
                   Runner.run_response([pipeline([raw(unquote(module))])], response)
        end)

        assert_received {:step_error, %{phase: :response}}
      end

      test "#{inspect(module)} in a body phase" do
        steps = [raw(unquote(module)) | Runner.prepare([@append])]

        capture_log(fn ->
          assert {"x!", [[%{outcome: :failed}, %{outcome: :applied}]], nil} =
                   Runner.run_body([pipeline(steps)], :request_body, "x")
        end)

        assert_received {:step_error, %{phase: :request_body}}
      end
    end

    test "a raise in a body phase is a failed step and later steps still run" do
      steps = [raw(Raiser) | Runner.prepare([@append])]

      capture_log(fn ->
        assert {"x!", [[%{outcome: :failed, error: "body boom"}, %{outcome: :applied}]], nil} =
                 Runner.run_body([pipeline(steps)], :request_body, "x")
      end)
    end
  end

  describe "the failure log names the exchange" do
    test "in the request phase, from the request's id" do
      log =
        capture_log(fn -> Runner.run_request(pipeline([raw(Thrower)]), @request) end)

      assert log =~ @request.id
    end

    test "in later phases, from the execution data the engine attached" do
      exchange_id = "0192f0aa-0000-7000-8000-00000000e1d2"

      applied =
        pipeline([raw(Thrower)], %{execution_data: %{exchange_id: exchange_id, summary: %{}}})

      log = capture_log(fn -> Runner.run_response([applied], %{status: 200, headers: %{}}) end)
      assert log =~ exchange_id

      log = capture_log(fn -> Runner.run_body([applied], :request_body, "x") end)
      assert log =~ exchange_id
    end
  end

  describe "an init/1 that does not return" do
    defmodule BadInit do
      use ReactiveProxy.Plugin,
        id: "bad_init",
        name: "Bad init",
        description: "Raises in init/1.",
        feature: nil

      def init(_settings), do: raise(ArgumentError, "cannot prepare")
      def request(request, _opts, _context), do: {:cont, request}
      def editor, do: __MODULE__
      def describe(_settings), do: "bad init"
    end

    test "is logged, the step is unavailable and never runs; the rest runs" do
      # `Runner.prepare/2` resolves plugins through the registry; a step built
      # with the module directly goes through the same init guard.
      log =
        capture_log(fn ->
          bad = Runner.prepare_with(BadInit, %{}, 0, %{pipeline_name: "Failing"})
          assert bad.module == BadInit
          assert [message] = bad.error
          assert message =~ "cannot prepare"

          steps = [bad | Runner.prepare([@header])]
          {request, _directives, outcomes} = Runner.run_request(pipeline(steps), @request)
          assert request.headers["X-After"] == "yes"
          assert [%{outcome: :unavailable}, %{outcome: :applied}] = outcomes
        end)

      assert log =~ "bad_init"
      assert log =~ "cannot prepare"
    end
  end
end
