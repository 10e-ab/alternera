defmodule Alternera.Pipelines.StepWatchdogTest do
  @moduledoc """
  An inline step that runs past its time left is stopped by a kill of the
  process that runs it (`Pipelines.StepWatchdog`), when that process said
  it may be killed (`StepWatchdog.enable/0`); the owner that monitors it
  reads which step (`verdict/1`) and answers with `Runner.killed_step_stop/2`.
  A process that did not enable it, a step that keeps its time and a step
  that stops itself (`stoppable?`) are left alone.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.StepWatchdog

  defmodule Sleeper do
    use Alternera.Plugin,
      id: "test-watchdog-sleeper",
      name: "Sleeper",
      description: "Sleeps, then tags the message."

    alias Alternera.Plugin.Signature

    @impl true
    def init(settings), do: {:ok, settings}

    # It tags the head of the phase it runs in, either side's.
    @impl true
    def signature(_settings, derived),
      do: %{
        derived
        | writes:
            derived.writes ++
              [Signature.part_entry(:request_headers), Signature.part_entry(:response_headers)]
      }

    @impl true
    def call(_inputs, %{"ms" => ms, "tag" => tag} = settings, context) do
      if pid = settings["tell"], do: send(pid, {:in_step, self()})
      Process.sleep(ms)
      headers = if context.phase == :request, do: :request_headers, else: :response_headers
      {:ok, [{%{in: headers, name: tag}, "1"}]}
    end

    @impl true
    def editor, do: nil

    @impl true
    def describe(_settings), do: "sleeper"
  end

  @request %{method: "GET", host: "h", url: "http://h/", headers: %{}, id: "exch-wd"}

  defp sleeper(ms, tag, extra \\ %{}),
    do:
      Map.merge(
        %{
          plugin: "test-watchdog-sleeper",
          module: Sleeper,
          opts: %{"ms" => ms, "tag" => tag},
          error: nil,
          id: tag,
          # Either side's head: its signature names no side.
          needs: [:request, :response]
        },
        extra
      )

  defp pipeline(on_receive, extra \\ %{}),
    do:
      Map.merge(
        %{id: "p", name: "watched", tenant_id: "t", on_receive: on_receive},
        extra
      )

  # Runs the decision in a process that may be killed, as a codec's
  # decision task does, and waits for its result or its death.
  defp decide(pipeline, request \\ @request) do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        StepWatchdog.enable()
        send(parent, {:decided, Runner.run_request(pipeline, request)})
      end)

    receive do
      {:decided, result} ->
        Process.demonitor(monitor, [:flush])
        {:ok, result}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:down, reason, StepWatchdog.verdict(pid)}
    after
      2_000 -> flunk("the decision neither answered nor died")
    end
  end

  defp rows(pid),
    do: :ets.select_count(StepWatchdog.table(), [{{:_, pid, :_}, [], [true]}])

  test "a step past its timeout is stopped with its process, and the owner reads which" do
    started = System.monotonic_time(:millisecond)

    # The kill is logged by the watchdog process, which `capture_log` does
    # not see from here (it follows `$callers`); the verdict is the proof.
    assert {:down, :killed, verdict} =
             decide(pipeline([sleeper(1_000, "slow", %{timeout_ms: 50})]))

    assert System.monotonic_time(:millisecond) - started < 800

    assert %{
             step_id: "slow",
             plugin: "test-watchdog-sleeper",
             pipeline_id: "p",
             pipeline_name: "watched",
             phase: :request,
             time_left_ms: 50
           } = verdict

    stop = Runner.killed_step_stop(verdict, @request)
    assert stop.status == :error
    assert stop.error.type == "timeout"
    assert stop.error.step_id == "slow"
    assert stop.error.message =~ "50 ms"
    # Every `timeout` fails closed as 502 (`Pipelines.ErrorAnswer.status/1`).
    assert stop.fail_closed_answer.status == 504
  end

  test "the budget bounds the step when it is the smaller" do
    assert {:down, :killed, %{time_left_ms: 30}} =
             decide(pipeline([sleeper(1_000, "slow", %{timeout_ms: 5_000})], %{deadline_ms: 30}))
  end

  test "a step that keeps its time runs, and leaves nothing armed" do
    assert {:ok, result} = decide(pipeline([sleeper(5, "quick", %{timeout_ms: 1_000})]))
    assert result.status == :cont
    assert result.message.headers["quick"] == "1"
    assert :ets.select_count(StepWatchdog.table(), [{{:_, self(), :_}, [], [true]}]) == 0
  end

  test "a verdict is read once" do
    assert {:down, :killed, %{step_id: "slow"}} =
             decide(pipeline([sleeper(1_000, "slow", %{timeout_ms: 50})]))

    # A second read of any killed pid finds nothing: the owner took it.
    assert :ets.select_count(StepWatchdog.table(), [{{{:verdict, :_}, :_, :_}, [], [true]}]) ==
             0
  end

  test "a step that stops itself is not armed: its late result is discarded as before" do
    assert {:ok, result} =
             decide(pipeline([sleeper(100, "slow", %{timeout_ms: 20, stoppable?: true})]))

    assert result.status == :error
    assert result.error.type == "timeout"
    refute Map.has_key?(result.message.headers, "slow")
  end

  test "a process that did not enable the watchdog is never killed" do
    result = Runner.run_request(pipeline([sleeper(100, "slow", %{timeout_ms: 20})]), @request)
    assert result.status == :error
    assert result.error.type == "timeout"
  end

  test "a kill in a later step leaves the pipeline's answer to the owner, not to continue" do
    # The first step's write is lost with the process: the owner answers
    # for the whole decision, the step's policy does not apply.
    assert {:down, :killed, %{step_id: "slow"}} =
             decide(
               pipeline([
                 sleeper(0, "first"),
                 sleeper(1_000, "slow", %{timeout_ms: 50, policy: :continue}),
                 sleeper(0, "never")
               ])
             )
  end

  test "a timer that fires for a process already gone leaves no verdict" do
    # Killed from outside before it could disarm (as `PhaseTask` kills a
    # task at the decision bound): the watchdog finds the row but no
    # process, and writes no verdict for the dead pid. The step says when it
    # runs, so it is armed by then, and its time is far off: the timer's
    # message is sent here, so nothing depends on how fast the machine is.
    slow =
      sleeper(60_000, "slow", %{
        timeout_ms: 30_000,
        opts: %{"ms" => 60_000, "tag" => "slow", "tell" => self()}
      })

    {pid, monitor} =
      spawn_monitor(fn ->
        StepWatchdog.enable()
        Runner.run_request(pipeline([slow], %{deadline_ms: 30_000}), @request)
      end)

    assert_receive {:in_step, ^pid}, 5_000
    # Read while it runs: the watchdog's own sweep may drop it after.
    assert [ref] = :ets.select(StepWatchdog.table(), [{{:"$1", pid, :_}, [], [:"$1"]}])
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5_000

    send(StepWatchdog, {:overdue, ref})
    # Answered after the message sent before it.
    :sys.get_state(StepWatchdog)

    assert StepWatchdog.verdict(pid) == nil
    assert :ets.select_count(StepWatchdog.table(), [{{:_, pid, :_}, [], [true]}]) == 0
  end

  test "the sweep drops the row of a process already gone, and keeps a running step's" do
    # Both are told when their step runs, so both are armed; the timers are
    # far off, and the sweep's message is sent here.
    slow = fn tag ->
      sleeper(60_000, tag, %{
        timeout_ms: 30_000,
        opts: %{"ms" => 60_000, "tag" => tag, "tell" => self()}
      })
    end

    [{gone, monitor}, {running, _monitor}] =
      for tag <- ["gone", "running"] do
        step = slow.(tag)

        started =
          spawn_monitor(fn ->
            StepWatchdog.enable()
            Runner.run_request(pipeline([step], %{deadline_ms: 30_000}), @request)
          end)

        assert_receive {:in_step, _pid}, 5_000
        started
      end

    on_exit(fn -> Process.exit(running, :kill) end)

    assert rows(gone) == 1
    Process.exit(gone, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^gone, :killed}, 5_000

    send(StepWatchdog, :sweep)
    :sys.get_state(StepWatchdog)

    assert rows(gone) == 0
    assert rows(running) == 1
    assert Process.alive?(running)
    assert StepWatchdog.verdict(gone) == nil
  end

  test "a step that finishes after the watchdog took its row is told a kill is on its way" do
    step = %{id: "step", plugin: "test"}
    refute StepWatchdog.kill_pending?()

    task =
      Task.async(fn ->
        StepWatchdog.enable()

        in_time = StepWatchdog.arm(step, :request, %{time_left_ms: 60_000})
        :ok = StepWatchdog.disarm(in_time)
        after_in_time = StepWatchdog.kill_pending?()

        # As the watchdog takes the row when the step's timer fires.
        {ref, _timer} = late = StepWatchdog.arm(step, :request, %{time_left_ms: 60_000})
        [_row] = :ets.take(StepWatchdog.table(), ref)
        :ok = StepWatchdog.disarm(late)

        {after_in_time, StepWatchdog.kill_pending?()}
      end)

    assert {false, true} = Task.await(task)
  end

  test "disarming nil is a no-op and a verdict for an unknown pid is nil" do
    assert :ok = StepWatchdog.disarm(nil)
    assert StepWatchdog.verdict(self()) == nil
  end
end
