defmodule Alternera.Plugins.Throttle.GateTest do
  @moduledoc """
  The Throttle gate on its own (`Plugins.Throttle.Gate`, Alternera Store
  findings F15 and F33), with no proxy around
  (`cd packages/alternera_plugin_throttle && mix test`). The proxy's suite
  holds the containers, the order across throttles and breakers, the save
  checks and the steps through the runner
  (`test/alternera/pipelines/guards_test.exs`).

  Every test names its throttles apart (`unique/1`), so the processes of one
  test never serve another's calls.
  """
  # async: false: the timing assertions want the machine to themselves.
  use ExUnit.Case, async: false

  alias Alternera.Plugins.Throttle.Gate
  alias Alternera.Plugins.Throttle.Server

  @tenant "tenant-throttle"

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

  defp now, do: System.monotonic_time(:millisecond)

  # ── the throttle on its own ───────────────────────────────────────────

  describe "Throttle" do
    test "no window of per_ms sees more than calls start" do
      guard = throttle(%{calls: 2, per_ms: 300})
      started = now()

      at =
        for _ <- 1..4 do
          {:ok, pass} = Server.acquire(guard, 5_000)
          Server.release(pass, {:response, 200, []})
          now() - started
        end

      assert [first, second, third, fourth] = at
      assert first < 100 and second < 100
      assert third >= 290 and fourth >= 290
    end

    test "max_concurrent holds the next call until one is given back" do
      guard = throttle(%{max_concurrent: 1})
      {:ok, pass} = Server.acquire(guard, 1_000)
      test = self()

      waiter =
        Task.async(fn ->
          {:ok, second} = Server.acquire(guard, 2_000)
          send(test, :second_got_a_turn)
          Server.release(second, {:response, 200, []})
        end)

      refute_receive :second_got_a_turn, 150
      Server.release(pass, {:response, 200, []})
      assert_receive :second_got_a_turn, 500
      Task.await(waiter)
    end

    test "a call that gets no turn within the wait is refused" do
      guard = throttle(%{max_concurrent: 1, max_wait_ms: 100})
      {:ok, pass} = Server.acquire(guard, 1_000)

      assert {:error, reason, retry_in_ms} = Server.acquire(guard, 5_000)
      assert reason =~ "1 calls already out"
      # A cap frees no turn at a known time: a second is the guess.
      assert retry_in_ms == 1_000
      Server.release(pass, {:response, 200, []})
    end

    test "a full rate window says when its oldest call leaves it" do
      guard = throttle(%{calls: 1, per_ms: 60_000, max_wait_ms: 50})
      {:ok, pass} = Server.acquire(guard, 1_000)
      Server.release(pass, {:response, 200, []})

      assert {:error, _reason, retry_in_ms} = Server.acquire(guard, 1_000)
      assert retry_in_ms in 59_000..60_000
    end

    test "a call that may not wait gets a free turn, and only a free one" do
      guard = throttle(%{calls: 1, per_ms: 60_000, max_wait_ms: 0})

      assert {:ok, pass} = Server.acquire(guard, 1_000)
      Server.release(pass, {:response, 200, []})
      assert {:error, _reason, _retry_in_ms} = Server.acquire(guard, 1_000)
    end

    test "the step's time left bounds the wait too" do
      guard = throttle(%{max_concurrent: 1})
      {:ok, pass} = Server.acquire(guard, 1_000)
      started = now()

      assert {:error, _reason, _retry_in_ms} = Server.acquire(guard, 80)
      assert now() - started < 500
      Server.release(pass, {:response, 200, []})
    end

    test "a 429 with Retry-After does not hold the other calls back" do
      guard = throttle(%{max_concurrent: 5})
      {:ok, pass} = Server.acquire(guard, 1_000)
      Server.release(pass, {:response, 429, [{"Retry-After", "60"}]})
      assert {:ok, pass} = Server.acquire(guard, 100)
      Server.release(pass, {:response, 200, []})
    end

    test "a caller that dies gives its turn back" do
      guard = throttle(%{max_concurrent: 1, max_wait_ms: 1_000})

      holder =
        spawn(fn ->
          {:ok, _pass} = Server.acquire(guard, 1_000)
          Process.sleep(:infinity)
        end)

      Process.sleep(50)
      Process.exit(holder, :kill)

      assert {:ok, pass} = Server.acquire(guard, 1_000)
      Server.release(pass, {:response, 200, []})
    end

    # The caller's call gives up 5 s past the wait (the server did not
    # answer in time), so this test takes that long.
    test "a call that timed out on a busy throttle leaves no turn behind" do
      guard = throttle(%{max_concurrent: 1, max_wait_ms: 0})
      pid = Gate.whereis({guard.tenant_id, nil, guard.name})
      owner = self()
      :ok = :sys.suspend(pid)

      gave_up = Task.async(fn -> Server.acquire(guard, 0, owner) end)
      assert {:error, "the throttle did not answer", nil} = Task.await(gave_up, 10_000)

      :ok = :sys.resume(pid)
      assert {:ok, %{out: 0, waiting: 0}} = Server.info(pid)

      assert {:ok, pass} = Server.acquire(guard, 0)
      Server.release(pass, {:response, 200, []})
    end

    test "the same name shares one state; Gate.list shows it" do
      guard = throttle(%{max_concurrent: 2})
      {:ok, pass} = Server.acquire(guard, 1_000)

      assert %{kind: :throttle, state: %{out: 1}} =
               Enum.find(Gate.list(@tenant), &(&1.name == guard.name))

      Server.release(pass, {:response, 200, []})
    end

    test "each environment keeps a state of its own under the same name" do
      guard = throttle(%{max_concurrent: 1, max_wait_ms: 50})
      qa = Map.put(guard, :environment_id, "qa")
      {:ok, pass} = Server.acquire(guard, 1_000)

      # The default environment's turn is taken; QA's is not.
      assert {:ok, qa_pass} = Server.acquire(qa, 1_000)

      assert [%{environment_id: nil, state: %{out: 1}}, %{environment_id: "qa", state: %{out: 1}}] =
               Enum.filter(Gate.list(@tenant), &(&1.name == guard.name))

      Server.release(pass, {:response, 200, []})
      Server.release(qa_pass, {:response, 200, []})
    end
  end

  describe "Gate" do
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

    test "the vocabulary: keys, defaults, limits, checks and the refusal" do
      assert Gate.setting_keys() == ~w(name calls per_ms max_concurrent max_wait_ms)
      assert Gate.default("max_wait_ms") == 10_000
      assert Gate.default("failures") == nil
      assert Gate.limit("calls") == 1..10_000
      assert Gate.limit("open_ms") == nil
      assert Gate.setting_errors(%{"calls" => 5}) == ["calls and per_ms go together"]

      assert Gate.settings(%{"max_concurrent" => 2}) ==
               %{calls: nil, per_ms: nil, max_concurrent: 2, max_wait_ms: 10_000}

      assert Gate.refusal("throttled", 1_500) == %{status: 429, retry_after_ms: 1_500}
    end
  end
end
