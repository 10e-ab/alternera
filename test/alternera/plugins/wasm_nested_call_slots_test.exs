defmodule Alternera.Plugins.WasmNestedCallSlotsTest do
  @moduledoc """
  A language step of a called pipeline takes its first slot as a
  resuming guest (`Slots.acquire_first/5`, `nested?` from the step's
  `call_depth`), not as a new one: the request that called it is half way
  through and waits on it, and under a burst a new guest queues behind
  every request that came after.

  The runner runs the caller's step, which may call a pipeline, in a task
  and serves its `pipeline.call` in its own process, where the callee's step,
  which may not, runs: the test traces new processes and itself, and keeps
  the slot calls of its own tenant.
  """
  # async: false — it traces every new process, and a process has one tracer.
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.Runner
  alias Alternera.PluginWasmFramework.Slots

  @request %{method: "POST", path: "/", headers: %{"content-type" => "application/json"}}

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
    %{tenant: tenant}
  end

  defp javascript(id, source),
    do: %{
      "id" => id,
      "plugin" => "javascript",
      "settings" => %{
        "source" => source,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
      }
    }

  test "the callee's guest takes its first slot as a resuming guest", %{tenant: tenant} do
    callee = %{
      id: "callee-id",
      name: "callee",
      tenant_id: tenant,
      before: [],
      implementation: [javascript("inner", ~s|return "from the callee"|)],
      after: [],
      on_error: []
    }

    :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [callee]})

    caller =
      %{id: "caller", name: "caller", tenant_id: tenant}
      |> Map.merge(
        Runner.prepare(
          %{before: [javascript("outer", ~s|return pipeline.call("callee", {})|)]},
          %{
            tenant_id: tenant,
            pipeline_id: "caller"
          }
        )
      )

    # A language step reads the body, so it runs in the body phase.
    exchange = Runner.exchange(@request)

    :erlang.trace_pattern({Slots, :acquire, 4}, true, [:local])
    :erlang.trace_pattern({Slots, :resume, 4}, true, [:local])
    # A process does not trace itself: what this one calls goes through another.
    test = self()
    tracer = spawn_link(fn -> forward(test) end)
    :erlang.trace(:new_processes, true, [:call, {:tracer, tracer}])
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    result =
      try do
        Runner.run_body([caller], :request_body, "{}", "application/json", exchange)
      after
        :erlang.trace(:new_processes, false, [:call])
        :erlang.trace(self(), false, [:call])
        delivered = :erlang.trace_delivered(:all)
        assert_receive {:trace_delivered, :all, ^delivered}
        send(tracer, :stop)
        assert_receive :forwarded
        :erlang.trace_pattern({Slots, :_, :_}, false, [:local])
      end

    assert result.exchange.vars["out"] == "from the callee",
           "the steps did not run: #{inspect(Map.take(result, [:outcomes, :error]))}"

    calls = drain(tenant, [])

    # Only the caller's guest starts as a new one; the callee's starts as a
    # resuming one, and so does the caller's after its host call.
    assert Enum.count(calls, &(&1 == :acquire)) == 1, inspect(calls)
    assert Enum.count(calls, &(&1 == :resume)) >= 2, inspect(calls)
  end

  defp forward(test) do
    receive do
      :stop ->
        send(test, :forwarded)

      message ->
        send(test, message)
        forward(test)
    end
  end

  defp drain(tenant, calls) do
    receive do
      {:trace, _pid, :call, {Slots, function, [_owner, ^tenant | _rest]}} ->
        drain(tenant, [function | calls])

      {:trace, _pid, :call, _other} ->
        drain(tenant, calls)
    after
      0 -> Enum.reverse(calls)
    end
  end
end
