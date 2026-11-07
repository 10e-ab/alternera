defmodule AlterneraProxy.Plugins.Guards.GateTest do
  @moduledoc """
  The Throttle and Circuit breaker gates on their own (`Plugins.Guards.Gate`,
  Alternera Store findings F15 and F33), with no proxy around
  (`cd packages/alternera_plugin_guards && mix test`). The proxy's suite
  holds the containers, the save checks and the steps through the runner
  (`test/alternera_proxy/pipelines/guards_test.exs`).

  Every test names its guards apart (`unique/1`), so the processes of one
  test never serve another's calls.
  """
  # async: false: the timing assertions want the machine to themselves.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Plugins.Guards.Gate
  alias AlterneraProxy.Plugins.Guards.Gate.CircuitBreaker
  alias AlterneraProxy.Plugins.Guards.Gate.Throttle

  @tenant "tenant-guards"

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp throttle(settings) do
    defaults = %{
      calls: nil,
      per_ms: nil,
      max_concurrent: nil,
      max_wait_ms: 10_000
    }

    %{
      kind: :throttle,
      tenant_id: @tenant,
      name: unique("t"),
      settings: Map.merge(defaults, settings)
    }
  end

  defp breaker(settings) do
    defaults = %{failures: 3, open_ms: 200, trial_calls: 1, on: Gate.default_failures()}

    %{
      kind: :circuit_breaker,
      tenant_id: @tenant,
      name: unique("b"),
      settings: Map.merge(defaults, settings)
    }
  end

  defp now, do: System.monotonic_time(:millisecond)

  # ── the throttle on its own ───────────────────────────────────────────

  describe "Throttle" do
    test "no window of per_ms sees more than calls start" do
      guard = throttle(%{calls: 2, per_ms: 300})
      started = now()

      at =
        for _ <- 1..4 do
          {:ok, pass} = Throttle.acquire(guard, 5_000)
          Throttle.release(pass, {:response, 200, []})
          now() - started
        end

      assert [first, second, third, fourth] = at
      assert first < 100 and second < 100
      assert third >= 290 and fourth >= 290
    end

    test "max_concurrent holds the next call until one is given back" do
      guard = throttle(%{max_concurrent: 1})
      {:ok, pass} = Throttle.acquire(guard, 1_000)
      test = self()

      waiter =
        Task.async(fn ->
          {:ok, second} = Throttle.acquire(guard, 2_000)
          send(test, :second_got_a_turn)
          Throttle.release(second, {:response, 200, []})
        end)

      refute_receive :second_got_a_turn, 150
      Throttle.release(pass, {:response, 200, []})
      assert_receive :second_got_a_turn, 500
      Task.await(waiter)
    end

    test "a call that gets no turn within the wait is refused" do
      guard = throttle(%{max_concurrent: 1, max_wait_ms: 100})
      {:ok, pass} = Throttle.acquire(guard, 1_000)

      assert {:error, reason, retry_in_ms} = Throttle.acquire(guard, 5_000)
      assert reason =~ "1 calls already out"
      # A cap frees no turn at a known time: a second is the guess.
      assert retry_in_ms == 1_000
      Throttle.release(pass, {:response, 200, []})
    end

    test "a full rate window says when its oldest call leaves it" do
      guard = throttle(%{calls: 1, per_ms: 60_000, max_wait_ms: 50})
      {:ok, pass} = Throttle.acquire(guard, 1_000)
      Throttle.release(pass, {:response, 200, []})

      assert {:error, _reason, retry_in_ms} = Throttle.acquire(guard, 1_000)
      assert retry_in_ms in 59_000..60_000
    end

    test "a call that may not wait gets a free turn, and only a free one" do
      guard = throttle(%{calls: 1, per_ms: 60_000, max_wait_ms: 0})

      assert {:ok, pass} = Throttle.acquire(guard, 1_000)
      Throttle.release(pass, {:response, 200, []})
      assert {:error, _reason, _retry_in_ms} = Throttle.acquire(guard, 1_000)
    end

    test "the step's time left bounds the wait too" do
      guard = throttle(%{max_concurrent: 1})
      {:ok, pass} = Throttle.acquire(guard, 1_000)
      started = now()

      assert {:error, _reason, _retry_in_ms} = Throttle.acquire(guard, 80)
      assert now() - started < 500
      Throttle.release(pass, {:response, 200, []})
    end

    test "a 429 with Retry-After does not hold the other calls back" do
      guard = throttle(%{max_concurrent: 5})
      {:ok, pass} = Throttle.acquire(guard, 1_000)
      Throttle.release(pass, {:response, 429, [{"Retry-After", "60"}]})
      assert {:ok, pass} = Throttle.acquire(guard, 100)
      Throttle.release(pass, {:response, 200, []})
    end

    test "a caller that dies gives its turn back" do
      guard = throttle(%{max_concurrent: 1, max_wait_ms: 1_000})

      holder =
        spawn(fn ->
          {:ok, _pass} = Throttle.acquire(guard, 1_000)
          Process.sleep(:infinity)
        end)

      Process.sleep(50)
      Process.exit(holder, :kill)

      assert {:ok, pass} = Throttle.acquire(guard, 1_000)
      Throttle.release(pass, {:response, 200, []})
    end

    test "the same name shares one state; Gate.list shows it" do
      guard = throttle(%{max_concurrent: 2})
      {:ok, pass} = Throttle.acquire(guard, 1_000)

      assert %{kind: :throttle, state: %{out: 1}} =
               Enum.find(Gate.list(@tenant), &(&1.name == guard.name))

      Throttle.release(pass, {:response, 200, []})
    end
  end

  # ── the breaker on its own ────────────────────────────────────────────

  describe "CircuitBreaker" do
    defp attempt(guard, outcome) do
      case CircuitBreaker.permit(guard) do
        {:ok, pass} ->
          CircuitBreaker.report(pass, outcome)
          :sent

        {:error, _retry_in} ->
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
      assert {:ok, trial} = CircuitBreaker.permit(guard)
      # One trial at a time.
      assert {:error, 0} = CircuitBreaker.permit(guard)
      CircuitBreaker.report(trial, {:response, 200, []})
      assert state(guard).state == :closed
      assert attempt(guard, {:response, 200, []}) == :sent
    end

    test "a failed trial opens it again" do
      guard = breaker(%{failures: 1, open_ms: 100})
      attempt(guard, {:error, "connection"})
      Process.sleep(120)

      {:ok, trial} = CircuitBreaker.permit(guard)
      CircuitBreaker.report(trial, {:error, "timeout"})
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

    test "on decides what counts" do
      guard = breaker(%{failures: 2, on: ["4xx"]})
      attempt(guard, {:response, 429, []})
      attempt(guard, {:response, 429, []})
      assert state(guard).state == :open
    end
  end

  describe "Gate" do
    test "enter asks the breakers first: an open circuit takes no throttle turn" do
      open = breaker(%{failures: 1, open_ms: 10_000})
      attempt(open, {:response, 500, []})
      gate = throttle(%{max_concurrent: 1})

      assert {:error, "circuit_open", message, retry_in_ms} = Gate.enter([gate, open], 1_000)
      assert retry_in_ms in 1..10_000
      assert message =~ open.name
      assert {:ok, passes} = Gate.enter([gate], 100)
      Gate.leave(passes, {:response, 200, []})
    end

    test "leave/2 skips and logs a pass it does not know, and releases the rest" do
      gate = throttle(%{max_concurrent: 1})
      {:ok, passes} = Gate.enter([gate], 100)
      Logger.put_module_level(Gate, :error)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Gate.leave([:not_a_pass | passes], {:response, 200, []})
        end)

      Logger.delete_module_level(Gate)
      assert log =~ "skipped a pass it does not know: :not_a_pass"
      assert {:ok, again} = Gate.enter([gate], 100)
      Gate.leave(again, {:response, 200, []})
    end

    test "a refused throttle gives back what was taken before it" do
      first = throttle(%{max_concurrent: 1})
      full = throttle(%{max_concurrent: 1, max_wait_ms: 50})
      {:ok, holding} = Gate.enter([full], 100)

      assert {:error, "throttled", _message, _retry_in_ms} = Gate.enter([first, full], 1_000)
      assert {:ok, passes} = Gate.enter([first], 100)
      Gate.leave(passes ++ holding, {:response, 200, []})
    end
  end
end
