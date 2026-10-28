defmodule AlterneraProxy.Monitoring.HealthCheckTest do
  @moduledoc """
  Contract for the shared health-check logic
  (`specs/034-critical-system-event/contracts/health_self_check.md` §1).

  This is deliberately shallow. The per-dependency behavior — thresholds,
  timeouts, every branch of every probe — stays pinned by
  `AlterneraProxyWeb.HealthControllerTest`, which exercises the same code
  through the endpoint and is the extraction's behavior guarantee. What
  matters here is the shape the *worker* consumes: a stable, ordered set of
  keyed dependencies and a worst-of aggregate.

  One `check/0` call covers all of it on purpose. Each call fans out real
  queries across all four repos in parallel tasks, and multiplying that across
  a test per assertion put avoidable pressure on the shared sandbox pool for
  no extra coverage.
  """
  use AlterneraProxy.DataCase, async: false

  # `HealthCheck` pings all four repos; without this the search repo has no
  # sandbox owner and honestly reports DOWN.
  @moduletag :use_search_repo

  alias AlterneraProxy.Monitoring.HealthCheck

  @expected_keys [:database, :os, :beam, :oban, :proxy_listener, :recording_buffers]
  @statuses ["UP", "DEGRADED", "DOWN"]

  test "returns every dependency keyed, in order, with a worst-of aggregate" do
    result = HealthCheck.check()

    assert Enum.map(result.dependencies, fn {key, _dep} -> key end) == @expected_keys

    for {key, dep} <- result.dependencies do
      assert is_binary(dep.name), "#{key} is missing a name"
      assert dep.status in @statuses, "#{key} has status #{inspect(dep.status)}"
    end

    statuses = Enum.map(result.dependencies, fn {_key, dep} -> dep.status end)

    expected =
      cond do
        "DOWN" in statuses -> "DOWN"
        "DEGRADED" in statuses -> "DEGRADED"
        true -> "OK"
      end

    assert result.status == expected

    # The controller maps UP -> OK for the top-level field only; a dependency
    # never reads "OK". Worth pinning: the worker keys its severity off these.
    refute Enum.any?(result.dependencies, fn {_key, dep} -> dep.status == "OK" end)
  end
end
