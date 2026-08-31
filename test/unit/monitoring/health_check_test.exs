defmodule ReactiveProxy.Monitoring.HealthCheckTest do
  @moduledoc """
  Contract for the shared health-check logic
  (`specs/034-critical-system-event/contracts/health_self_check.md` §1).

  This is deliberately shallow. The per-dependency behavior — thresholds,
  timeouts, every branch of every probe — stays pinned by
  `ReactiveProxyWeb.HealthControllerTest`, which exercises the same code
  through the endpoint and is the extraction's behavior guarantee. What
  matters here is the shape the *worker* consumes: a stable, ordered set of
  keyed dependencies and a worst-of aggregate.
  """
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Monitoring.HealthCheck

  @expected_keys [:database, :os, :beam, :oban, :proxy_listener, :recording_buffers]
  @statuses ["UP", "DEGRADED", "DOWN"]

  test "returns every dependency, keyed and in a stable order" do
    result = HealthCheck.check()

    assert Enum.map(result.dependencies, fn {key, _dep} -> key end) == @expected_keys
  end

  test "each dependency carries a name and a valid status" do
    result = HealthCheck.check()

    for {key, dep} <- result.dependencies do
      assert is_binary(dep.name), "#{key} is missing a name"
      assert dep.status in @statuses, "#{key} has status #{inspect(dep.status)}"
    end
  end

  test "the overall status is the worst of the dependencies" do
    result = HealthCheck.check()
    statuses = Enum.map(result.dependencies, fn {_key, dep} -> dep.status end)

    expected =
      cond do
        "DOWN" in statuses -> "DOWN"
        "DEGRADED" in statuses -> "DEGRADED"
        true -> "OK"
      end

    assert result.status == expected
  end

  # The controller maps UP -> OK for the top-level field only; a dependency
  # never reads "OK". Worth pinning: the worker keys its severity off these.
  test "the aggregate uses OK while dependencies use UP" do
    result = HealthCheck.check()

    assert result.status in ["OK", "DEGRADED", "DOWN"]
    refute Enum.any?(result.dependencies, fn {_key, dep} -> dep.status == "OK" end)
  end
end
