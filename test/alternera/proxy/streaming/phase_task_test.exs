defmodule Alternera.Proxy.Streaming.PhaseTaskTest do
  @moduledoc """
  The kept phase process (`PhaseTask.kept/2`): one process a caller's
  phases share, which each phase finds as a new task would be, and which
  is replaced whenever it is not.
  """

  use ExUnit.Case, async: true

  alias Alternera.Pipelines.PhasePlace
  alias Alternera.Pipelines.StepWatchdog
  alias Alternera.Proxy.Streaming.PhaseTask

  defp phase_pid, do: ok(PhaseTask.kept(fn -> self() end, "a phase"))

  defp ok({:ok, value}), do: value

  describe "inline/1" do
    test "runs the phase in the caller's process, which no timeout may stop" do
      assert {:ok, {pid, true, false}} =
               PhaseTask.inline(fn ->
                 {self(), PhasePlace.inline?(), StepWatchdog.enabled?()}
               end)

      assert pid == self()
      refute PhasePlace.inline?()
    end

    test "leaves the caller's process dictionary and log metadata as they were" do
      Logger.metadata(request_id: "mine")
      Process.put(:kept_entry, 1)
      before = Enum.sort(Process.get())

      assert {:ok, {1, "mine"}} =
               PhaseTask.inline(fn ->
                 seen = {Process.get(:kept_entry), Logger.metadata()[:request_id]}
                 Process.put(:kept_entry, 2)
                 Process.put(:left_behind, 1)
                 Logger.metadata(request_id: "step", step: "s")
                 seen
               end)

      assert Enum.sort(Process.get()) == before
    end

    test "lets the random state go on from phase to phase" do
      :rand.seed(:exsss, {1, 2, 3})
      draws = for _n <- 1..3, do: PhaseTask.inline(fn -> :rand.uniform(1_000_000) end)
      assert length(Enum.uniq(draws)) == 3
    end

    test "gives back a large heap the phase left" do
      words = fn -> self() |> Process.info(:total_heap_size) |> elem(1) end

      Task.async(fn ->
        {:ok, grown} = PhaseTask.inline(fn -> {Enum.to_list(1..200_000), words.()} |> elem(1) end)
        assert grown > 200_000
        assert words.() < 65_536
      end)
      |> Task.await()
    end

    test "answers a raise, a throw and an exit as the kept process does" do
      assert {:raised, :error, %RuntimeError{message: "no"}, [_ | _]} =
               PhaseTask.inline(fn -> raise "no" end)

      assert {:raised, :throw, :out, _stacktrace} = PhaseTask.inline(fn -> throw(:out) end)
      assert {:raised, :exit, :gone, _stacktrace} = PhaseTask.inline(fn -> exit(:gone) end)
      refute PhasePlace.inline?()
    end

    test "phase/4 picks the process, and re-raises what an inline phase raised" do
      assert {:ok, pid} = PhaseTask.phase(nil, "a phase", fn -> self() end, true)
      assert pid == self()

      assert {:ok, other} = PhaseTask.phase(nil, "a phase", fn -> self() end)
      assert other != self()

      assert_raise RuntimeError, "no", fn ->
        PhaseTask.phase(nil, "a phase", fn -> raise "no" end, true)
      end
    end
  end

  describe "kept/2" do
    test "runs the phases of one caller in one process, not the caller's" do
      first = phase_pid()

      assert first != self()
      assert phase_pid() == first
      assert {:ok, 3} = PhaseTask.kept(fn -> 1 + 2 end, "a phase")
      assert phase_pid() == first
    end

    test "gives each caller a process of its own" do
      mine = phase_pid()
      theirs = Task.await(Task.async(fn -> phase_pid() end))

      assert mine != theirs
    end

    test "a phase finds nothing the phase before left in the process dictionary" do
      first =
        ok(
          PhaseTask.kept(
            fn ->
              Process.put(:left_behind, 1)
              self()
            end,
            "a phase"
          )
        )

      assert {:ok, {^first, nil}} =
               PhaseTask.kept(fn -> {self(), Process.get(:left_behind)} end, "a phase")
    end

    test "a phase has the caller's log metadata, and the next phase the next caller's" do
      Logger.metadata(request_id: "first")
      assert {:ok, "first"} = PhaseTask.kept(fn -> Logger.metadata()[:request_id] end, "a phase")

      Logger.reset_metadata([])
      assert {:ok, nil} = PhaseTask.kept(fn -> Logger.metadata()[:request_id] end, "a phase")
    end

    test "a phase that raised is answered as a task's, and the next phase gets a new process" do
      first = phase_pid()

      assert {:raised, :error, %RuntimeError{message: "no"}, [_ | _]} =
               PhaseTask.kept(fn -> raise "no" end, "a phase")

      assert {:raised, :throw, :out, _stacktrace} =
               PhaseTask.kept(fn -> throw(:out) end, "a phase")

      second = phase_pid()
      assert second != first
      refute Process.alive?(first)
    end

    test "a phase whose process was killed is answered as died, and the next one runs" do
      assert {:died, pid, :killed} =
               PhaseTask.kept(fn -> Process.exit(self(), :kill) end, "a phase")

      refute Process.alive?(pid)
      assert phase_pid() != pid
      refute_received {:DOWN, _monitor, :process, _pid, _reason}
    end

    test "a process that died between two phases is replaced" do
      first = phase_pid()
      monitor = Process.monitor(first)
      Process.exit(first, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^first, :killed}

      assert phase_pid() != first
      refute_received {:DOWN, _monitor, :process, _pid, _reason}
    end

    test "a phase past the bound is stopped and answered :bound" do
      Alternera.ScopedEnv.put_test_override(:pipeline_decision_timeout_ms, 50)
      first = phase_pid()

      assert :bound = PhaseTask.kept(fn -> Process.sleep(:infinity) end, "the slow phase")
      refute Process.alive?(first)
      assert phase_pid() != first
      refute_received {:phase_done, _token, _result, _keep?}
    end

    test "a label that is a function is not called for a phase that succeeds" do
      test = self()

      label = fn ->
        send(test, :label_built)
        "the labelled phase"
      end

      assert {:ok, :done} = PhaseTask.kept(fn -> :done end, label)
      refute_received :label_built
    end

    for {what, leave} <- [
          {"a message in its mailbox", quote(do: send(self(), :stray))},
          {"a link", quote(do: spawn_link(fn -> Process.sleep(:infinity) end))},
          {"a monitor", quote(do: Process.monitor(spawn(fn -> Process.sleep(:infinity) end)))},
          {"exit trapping", quote(do: Process.flag(:trap_exit, true))}
        ] do
      test "a phase that leaves #{what} gets its answer, and the process is not used again" do
        first = phase_pid()

        assert {:ok, ^first} =
                 PhaseTask.kept(
                   fn ->
                     _ = unquote(leave)
                     self()
                   end,
                   "a phase"
                 )

        assert phase_pid() != first
        refute_received {:DOWN, _monitor, :process, _pid, _reason}
      end
    end

    test "a phase that leaves someone watching its process is not used again" do
      first = phase_pid()
      test = self()

      watcher =
        spawn(fn ->
          receive do
            {:watch, pid} ->
              Process.monitor(pid)
              send(test, :watching)
              Process.sleep(:infinity)
          end
        end)

      assert {:ok, ^first} =
               PhaseTask.kept(
                 fn ->
                   send(watcher, {:watch, self()})

                   receive do
                     :go -> self()
                   after
                     0 -> wait_until_watched(test)
                   end
                 end,
                 "a phase"
               )

      assert phase_pid() != first
    end

    test "a message that comes between two phases is not there for the next one" do
      first = phase_pid()
      send(first, :late)

      assert {:ok, {^first, 0, :nothing}} =
               PhaseTask.kept(
                 fn ->
                   {:message_queue_len, queued} = Process.info(self(), :message_queue_len)

                   got =
                     receive do
                       message -> message
                     after
                       0 -> :nothing
                     end

                   {self(), queued, got}
                 end,
                 "a phase"
               )

      assert phase_pid() == first
    end

    test "a phase whose step finished with the watchdog's kill on its way is not used again" do
      first = phase_pid()

      # What a step leaves that finished between the watchdog's take of its
      # row and the kill: its disarm finds no row.
      assert {:ok, ^first} =
               PhaseTask.kept(
                 fn ->
                   {ref, _timer} =
                     armed =
                     StepWatchdog.arm(%{id: "step", plugin: "test"}, :request, %{
                       time_left_ms: 60_000
                     })

                   [_row] = :ets.take(StepWatchdog.table(), ref)
                   StepWatchdog.disarm(armed)
                   self()
                 end,
                 "a phase"
               )

      second = phase_pid()
      assert second != first
      # The mark went with the process: the next one is used again.
      assert phase_pid() == second
    end

    test "holds nothing of a phase that is over" do
      first = phase_pid()

      assert {:ok, 100_000} =
               PhaseTask.kept(
                 fn ->
                   body = :binary.copy("x", 100_000)
                   _garbage = Enum.to_list(1..200_000)
                   byte_size(body)
                 end,
                 "a phase"
               )

      assert phase_pid() == first

      assert eventually(fn ->
               [binary: binaries, total_heap_size: words] =
                 Process.info(first, [:binary, :total_heap_size])

               binaries == [] and words < 20_000
             end)
    end

    test "ends when its caller ends" do
      test = self()

      caller =
        spawn(fn ->
          send(test, {:kept, phase_pid()})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:kept, kept}
      monitor = Process.monitor(kept)
      send(caller, :stop)

      assert_receive {:DOWN, ^monitor, :process, ^kept, :normal}
    end

    test "hibernates when no phase comes, and runs the next one" do
      first = phase_pid()

      assert eventually(
               fn ->
                 Process.info(first, :current_function) ==
                   {:current_function, {:erlang, :hibernate, 3}}
               end,
               300
             )

      assert phase_pid() == first
    end
  end

  describe "phase/3" do
    test "answers what the phase returned and raises what it raised" do
      assert {:ok, :value} = PhaseTask.phase(nil, "a phase", fn -> :value end)

      assert_raise ArgumentError, "bad", fn ->
        PhaseTask.phase(nil, "a phase", fn -> raise ArgumentError, "bad" end)
      end
    end
  end

  describe "run/2" do
    test "runs each phase in a task of its own" do
      first = ok(PhaseTask.run(fn -> self() end, "a phase"))
      second = ok(PhaseTask.run(fn -> self() end, "a phase"))

      assert first != second
      assert first != self()
    end
  end

  defp eventually(check, tries \\ 50) do
    cond do
      check.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(10)
        eventually(check, tries - 1)
    end
  end

  # The watcher's monitor is in place once it has said so to the test
  # process, which the phase cannot receive from; it polls its own
  # `monitored_by` instead.
  defp wait_until_watched(test) do
    {:monitored_by, watchers} = Process.info(self(), :monitored_by)

    if length(watchers) > 1 do
      self()
    else
      Process.sleep(5)
      wait_until_watched(test)
    end
  end
end
