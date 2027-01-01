defmodule Alternera.Pipelines.RunnerInlineLanguageStepTest do
  @moduledoc """
  A JavaScript or Lua 5.4 step declares both `run_in_task: true` and
  `inline: true`: it runs in the process that runs the phase, without a task,
  when its script names no pipeline, and in a task of its own when it does
  (`Runner`'s `invoke/4`, `PluginWasmFramework.Language.inline?/1`).
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.BodyClaim
  alias Alternera.Pipelines.PhasePlace
  alias Alternera.Pipelines.Runner
  alias Alternera.Plugins.Lua54
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.StepWait

  defmodule Waits do
    @moduledoc false
    # Stands in for a language step that waits for a slow store.
    def __call__, do: Lua54.__call__()

    def call(_inputs, _opts, context) do
      send(self(), {:claim_wait, BodyClaim.wait_left(), context.time_left_ms})
      StepWait.run(fn -> Process.sleep(2_000) end)
      {:ok, :unchanged}
    end
  end

  @request %{method: "POST", path: "/", headers: %{"content-type" => "application/json"}}

  # The promise is the port runtime's alone.
  if Runtime.impl() != Runtime.Port do
    @moduletag skip: "the WebAssembly host program is not built (mix alternera.wasm_host)"
  end

  @scripts %{
    "javascript" =>
      {~s|return "" + req.body.length|, ~s|return "" + req.body.length // pipeline|},
    "lua54" => {~s|return "" .. #req.body|, ~s|return "" .. #req.body -- pipeline|}
  }

  defp pipeline(plugin, source) do
    step = %{
      "id" => "s",
      "plugin" => plugin,
      "settings" => %{
        "source" => source,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
      }
    }

    sections = %{
      before: [step],
      implementation: [%{"id" => "up", "type" => "upstream"}],
      after: []
    }

    %{id: "p", name: "p", tenant_id: nil}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: nil, pipeline_id: "p"}))
  end

  # How many tasks running the step asked the task supervisor for.
  defp tasks_used(pipeline, body \\ "{}") do
    exchange = Runner.exchange(@request)
    collector = spawn_link(fn -> collect([]) end)
    :erlang.trace(self(), true, [:send, {:tracer, collector}])
    result = Runner.run_body([pipeline], :request_body, body, "application/json", exchange)
    :erlang.trace(self(), false, [:send])

    assert result.exchange.vars["out"] == "#{byte_size(body)}",
           inspect(result.outcomes, limit: 20)

    delivered = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _pid, ^delivered}
    send(collector, {:count, Process.whereis(Alternera.TaskSupervisor), self()})
    assert_receive {:sent, count}
    count
  end

  defp collect(to) do
    receive do
      {:trace, _pid, :send, {:"$gen_call", _from, _request}, to_pid} -> collect([to_pid | to])
      {:trace, _pid, _event, _message, _to_pid} -> collect(to)
      {:count, pid, from} -> send(from, {:sent, Enum.count(to, &(&1 == pid))})
    end
  end

  for {plugin, {plain, naming}} <- @scripts do
    test "#{plugin}: a task only for a script that may call a pipeline" do
      plain = pipeline(unquote(plugin), unquote(plain))
      naming = pipeline(unquote(plugin), unquote(naming))

      assert tasks_used(plain) == 0
      assert tasks_used(naming) == 1

      # A large body needs no task either: its phase never runs in the
      # connection's process.
      large = String.duplicate("x", 200_000)
      assert tasks_used(plain, large) == 0
      assert PhasePlace.phase_inline?([plain], :request_body, {"{}", nil}, nil)
      refute PhasePlace.phase_inline?([plain], :request_body, {large, nil}, nil)

      refute PhasePlace.needs_process?(plain, :request)
      refute PhasePlace.needs_process?(naming, :request)
    end
  end

  test "without its task it keeps the task's limits, in any process" do
    pipeline = pipeline("lua54", elem(@scripts["lua54"], 0))
    refute PhasePlace.inline?()

    run = fn timeout_ms ->
      exchange = Runner.exchange(@request)
      steps = [waiting(pipeline, timeout_ms)]
      Runner.run_body(steps, :request_body, "{}", "application/json", exchange)
    end

    # Its waits end with its time.
    {us, result} = :timer.tc(fn -> run.(600) end)
    assert inspect(result.outcomes, limit: :infinity) =~ "timeout"
    assert us < 1_500_000
    assert_received {:claim_wait, _wait, _time_left}

    # A claim waits half its time, not the second of a step inline by nature.
    run.(6_000)
    assert_received {:claim_wait, wait, time_left}
    assert time_left > 5_000
    assert_in_delta wait, min(BodyClaim.wait_ms(), div(time_left, 2)), 50
  end

  # The pipeline with its step's plugin module swapped and a timeout set.
  defp waiting(%{module: _} = step, ms), do: %{step | module: Waits, timeout_ms: ms}
  defp waiting(%{__struct__: _} = struct, _ms), do: struct
  defp waiting(%{} = map, ms), do: Map.new(map, fn {key, value} -> {key, waiting(value, ms)} end)
  defp waiting(list, ms) when is_list(list), do: Enum.map(list, &waiting(&1, ms))
  defp waiting(other, _ms), do: other
end
