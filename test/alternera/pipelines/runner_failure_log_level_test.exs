defmodule Alternera.Pipelines.RunnerFailureLogLevelTest do
  @moduledoc """
  A failure is the pipeline's outcome: its `failure_log_level` says how loud
  the log is about it (default debug, off for none). A crash is the proxy's
  fault and an error whatever the pipeline says.

  The rest of the failure contract is in `runner_failure_test.exs`, which
  runs async.
  """
  # async: false — these tests set the Runner's module log level to debug
  # and back to warning, and assert on what that level lets through; async
  # tests holding it at warning through `LogLevelHelpers` would see debug
  # lines they do not expect, and one holding it would keep debug out here.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Runner

  defmodule Thrower do
    use Alternera.Plugin,
      id: "level_thrower",
      name: "Thrower",
      description: "Throws in the request phase."

    def init(_settings), do: {:ok, %{}}
    def needs, do: [:request]
    def call(_inputs, _opts, _context), do: throw(:thrown)
    def editor, do: __MODULE__
    def describe(_settings), do: "thrower"
  end

  defmodule Failer do
    use Alternera.Plugin,
      id: "level_failer",
      name: "Failer",
      description: "Fails on purpose."

    def init(settings), do: {:ok, settings}
    def needs, do: [:request]
    def call(_inputs, _opts, _context), do: {:error, :quota, "over quota"}
    def editor, do: __MODULE__
    def describe(_settings), do: "failer"
  end

  @request %{
    method: "GET",
    host: "api.example.com",
    url: "http://api.example.com/",
    headers: %{},
    id: "0192f0aa-0000-7000-8000-00000000e1d1"
  }

  defp pipeline(extra) do
    Map.merge(
      %{
        id: "00000000-0000-0000-0000-0000000000aa",
        name: "Failing",
        tenant_id: "00000000-0000-0000-0000-000000000000"
      },
      extra
    )
  end

  defp raw(module) do
    %{
      plugin: module.__plugin__().id,
      id: module.__plugin__().id <> "-1",
      path: "on_receive/0",
      module: module,
      opts: %{},
      error: nil,
      needs: module.needs()
    }
  end

  setup do
    test_pid = self()
    handler = {:runner_failure_log_level_test, System.unique_integer()}

    :telemetry.attach(
      handler,
      [:alternera, :pipelines, :step, :error],
      fn _event, _measurements, metadata, _ -> send(test_pid, {:step_error, metadata}) end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      Logger.delete_module_level([Runner, Runner.Prepare])
    end)
  end

  defp failure_log(level, steps, module_level) do
    Logger.put_module_level([Runner, Runner.Prepare], module_level)

    capture_log([level: :debug], fn ->
      extra = if level, do: %{failure_log_level: level}, else: %{}
      Runner.run_request(pipeline(Map.put(extra, :on_receive, steps)), @request)
    end)
  end

  test "debug by default: out of a log at warning, in one at debug" do
    refute failure_log(nil, [raw(Failer)], :warning) =~ "failed in request"
    assert failure_log(nil, [raw(Failer)], :debug) =~ "[debug] Pipeline"
  end

  test "the pipeline's level" do
    for level <- ~w(info warning error) do
      assert failure_log(level, [raw(Failer)], :debug) =~ "[#{level}] Pipeline"
    end
  end

  test "off logs nothing, but the failure is still emitted" do
    refute failure_log("off", [raw(Failer)], :debug) =~ "failed in request"
    assert_received {:step_error, %{error_type: "quota"}}
  end

  test "a crash is an error whatever the pipeline says" do
    assert failure_log("off", [raw(Thrower)], :debug) =~ "[error] Pipeline"
  end
end
