defmodule Alternera.Plugins.CircuitBreaker.GateTest do
  @moduledoc """
  The Circuit breaker gate on its own (`Plugins.CircuitBreaker.Gate`,
  Alternera Store findings F15 and F33), with no proxy around
  (`cd packages/alternera_plugin_circuit_breaker && mix test`). The proxy's
  suite holds the containers, the order across throttles and breakers, the
  save checks and the steps through the runner
  (`test/alternera/pipelines/guards_test.exs`).

  Every test names its breakers apart (`unique/1`), so the processes of one
  test never serve another's calls.
  """
  # async: false: the timing assertions want the machine to themselves.
  use ExUnit.Case, async: false

  alias Alternera.Plugins.CircuitBreaker
  alias Alternera.Plugins.CircuitBreaker.Gate
  alias Alternera.Plugins.CircuitBreaker.Server

  @tenant "tenant-breaker"

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp breaker(settings) do
    defaults = %{failures: 3, open_ms: 200, trial_calls: 1, on: Gate.default_failures()}

    %{
      kind: :circuit_breaker,
      tenant_id: @tenant,
      name: unique("b"),
      settings: Map.merge(defaults, settings)
    }
  end

  # ── the breaker on its own ────────────────────────────────────────────

  describe "CircuitBreaker" do
    defp attempt(guard, outcome) do
      case Server.permit(guard) do
        {:ok, pass} ->
          Server.report(pass, outcome)
          :sent

        {:error, _state, _retry_in} ->
          :refused
      end
    end

    defp state(guard) do
      # A cast ahead of the call has been handled by the time it answers.
      Gate.list(@tenant) |> Enum.find(&(&1.name == guard.name)) |> Map.fetch!(:state)
    end

    test "opens after failures in a row, refuses while open, then lets a trial through" do
      guard = breaker(%{failures: 3, open_ms: 200})

      for _ <- 1..3, do: assert(attempt(guard, {:response, 502, []}) == :sent)
      assert state(guard).state == :open
      assert attempt(guard, {:response, 200, []}) == :refused

      Process.sleep(220)
      assert {:ok, trial} = Server.permit(guard)
      # One trial at a time; the refusal still says when to try again.
      assert {:error, :half_open, retry_in} = Server.permit(guard)
      assert is_integer(retry_in) and retry_in > 0

      assert {:error, "circuit_open", message, ^retry_in} = Gate.enter([guard], 1_000, [])
      assert message =~ "half open and its trial calls are out"
      refute message =~ "0 ms more"
      Server.report(trial, {:response, 200, []})
      assert state(guard).state == :closed
      assert attempt(guard, {:response, 200, []}) == :sent
    end

    test "each environment keeps a state of its own under the same name" do
      guard = breaker(%{failures: 1, open_ms: 5_000})
      qa = Map.put(guard, :environment_id, "qa")

      assert attempt(guard, {:response, 502, []}) == :sent
      assert attempt(guard, {:response, 200, []}) == :refused
      # QA's circuit is still closed.
      assert attempt(qa, {:response, 200, []}) == :sent

      assert [%{environment_id: nil, state: %{state: :open}}, %{environment_id: "qa"}] =
               Enum.filter(Gate.list(@tenant), &(&1.name == guard.name))
    end

    test "a failed trial opens it again" do
      guard = breaker(%{failures: 1, open_ms: 100})
      attempt(guard, {:error, "connection"})
      Process.sleep(120)

      {:ok, trial} = Server.permit(guard)
      Server.report(trial, {:error, "timeout"})
      assert state(guard).state == :open
      assert attempt(guard, {:response, 200, []}) == :refused
    end

    test "a success starts the count again; 4xx and an unsent call are no failures" do
      guard = breaker(%{failures: 2})
      attempt(guard, {:response, 500, []})
      attempt(guard, {:response, 200, []})
      attempt(guard, {:response, 500, []})
      attempt(guard, {:response, 404, []})
      attempt(guard, :not_sent)
      attempt(guard, {:response, 429, []})
      assert state(guard).state == :closed
    end

    test "a breaker too busy to answer lets the call through, and a trial it gives late goes back" do
      guard = breaker(%{failures: 1, open_ms: 100})
      attempt(guard, {:response, 500, []})
      Process.sleep(120)

      {:ok, pid} = Gate.whereis({@tenant, nil, guard.name})
      :sys.suspend(pid)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, [pass]} = Gate.enter([guard], 1_000, hold?: true, answer_ms: 20)
        assert Gate.leave([pass], {:response, 500, []}) == :ok
      end)

      :sys.resume(pid)
      # This process, the pass's owner, lives on, and the trial is free again.
      assert %{state: :half_open, trials: 0} = state(guard)
      assert {:ok, [_trial]} = Gate.enter([guard], 1_000, hold?: true)
      refute_receive _late, 50
    end

    test "a step whose breaker is too busy is let through within its time" do
      name = unique("slow")
      guard = %{breaker(%{}) | name: name}
      {:ok, pid} = Gate.whereis({@tenant, nil, name})
      :sys.suspend(pid)

      context = %{tenant_id: @tenant, owner: self(), time_left_ms: 200}
      opts = %{kind: :circuit_breaker, name: name, settings: guard.settings}

      ExUnit.CaptureLog.capture_log(fn ->
        {us, result} = :timer.tc(fn -> CircuitBreaker.call(nil, opts, context) end)
        assert {:hold, [{:circuit_breaker, nil, _ref}], %{held: 1}} = result
        assert us < 200_000
      end)

      :sys.resume(pid)
    end

    test "a breaker that cannot start in time lets the call through" do
      guard = breaker(%{})
      supervisor = Process.whereis(Alternera.Plugins.CircuitBreaker.Supervisor)
      :sys.suspend(supervisor)

      try do
        ExUnit.CaptureLog.capture_log(fn ->
          {us, result} = :timer.tc(fn -> Gate.enter([guard], 1_000, answer_ms: 30) end)
          assert {:ok, [{:circuit_breaker, nil, _ref}]} = result
          assert us < 1_000_000
        end)
      after
        :sys.resume(supervisor)
      end

      # The start goes on, and nothing of it reaches this process.
      refute_receive _late, 50
      assert attempt(guard, {:response, 200, []}) == :sent
      assert Process.info(self(), :monitors) == {:monitors, []}
    end

    test "on decides what counts" do
      guard = breaker(%{failures: 2, on: ["4xx"]})
      attempt(guard, {:response, 429, []})
      attempt(guard, {:response, 429, []})
      assert state(guard).state == :open
    end
  end

  describe "Gate" do
    test "enter refuses on an open circuit and gives back the passes taken before it" do
      open = breaker(%{failures: 1, open_ms: 10_000})
      attempt(open, {:response, 500, []})
      closed = breaker(%{failures: 1, trial_calls: 1})

      assert {:error, "circuit_open", message, retry_in_ms} = Gate.enter([closed, open], 1_000)
      assert retry_in_ms in 1..10_000
      assert message =~ open.name
      # The closed breaker's pass went back as not sent: it counts nothing.
      assert state(closed).state == :closed
    end

    test "leave/2 skips and logs a pass it does not know, and reports the rest" do
      guard = breaker(%{failures: 1})
      {:ok, passes} = Gate.enter([guard], 100)
      Logger.put_module_level(Gate, :error)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Gate.leave([:not_a_pass | passes], {:response, 500, []})
        end)

      Logger.delete_module_level(Gate)
      assert log =~ "skipped a pass it does not know: :not_a_pass"
      assert state(guard).state == :open
    end

    test "the vocabulary: keys, defaults, limits, checks and the refusal" do
      assert Gate.setting_keys() == ~w(name failures open_ms trial_calls on)
      assert Gate.default("failures") == 5
      assert Gate.default("max_wait_ms") == nil
      assert Gate.limit("open_ms") == 100..3_600_000
      assert Gate.limit("calls") == nil
      assert Gate.setting_errors(%{"on" => ["nope"]}) == [
               "on must hold outcomes of #{Enum.join(Gate.failure_kinds(), ", ")}, not \"nope\""
             ]

      assert Gate.settings(%{}) ==
               %{failures: 5, open_ms: 30_000, trial_calls: 1, on: Gate.default_failures()}

      assert Gate.refusal("circuit_open", 2_000) == %{status: 503, retry_after_ms: 2_000}
      assert Gate.failure?({:response, 502, []}, ["5xx"])
      assert Gate.failure?(:not_sent, ["5xx"]) == nil
    end
  end
end
