defmodule AlterneraProxy.Testing.LoadTestProbeTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.LoadTestProbe

  describe "snapshot/1" do
    test "reports memory, scheduler and buffer readings as plain terms" do
      snapshot = LoadTestProbe.snapshot()

      assert %{total: total, processes: processes, binary: binary, ets: ets} = snapshot.memory
      assert total > 0 and processes > 0 and binary > 0 and ets > 0
      assert snapshot.process_count > 0
      assert is_integer(snapshot.run_queue)
      assert is_integer(snapshot.connections)
      assert is_integer(snapshot.at_ms)

      assert %{exchange_buffer: %{queued: queued, mailbox: mailbox}} = snapshot.buffers
      assert is_integer(queued) and is_integer(mailbox)

      assert %{limit_bytes: _, held_bytes: held, claims: claims} = snapshot.held
      assert is_integer(held) and is_integer(claims)

      # The spool scan is a call of its own, never part of a sample.
      refute Map.has_key?(snapshot, :spool)
      assert %{files: files, bytes: bytes} = LoadTestProbe.spool()
      assert is_integer(files) and is_integer(bytes)

      # Crosses the distribution boundary: no pids, refs or funs anywhere.
      assert snapshot == snapshot |> :erlang.term_to_binary() |> :erlang.binary_to_term([:safe])
    end

    test "ranks a process with a backed-up mailbox and names it by its application frame" do
      parent = self()

      pid =
        spawn(fn ->
          send(parent, :ready)
          __MODULE__.park()
        end)

      assert_receive :ready
      for n <- 1..250, do: send(pid, {:queued, n})

      snapshot = LoadTestProbe.snapshot(50)

      assert snapshot.max_mailbox >= 250
      assert entry = Enum.find(snapshot.top_mailboxes, &(&1.pid == inspect(pid)))
      assert entry.value == 250
      assert entry.name =~ "LoadTestProbeTest.park"

      Process.exit(pid, :kill)
    end

    test "reports cumulative CPU counters that only ever grow" do
      :erlang.system_flag(:scheduler_wall_time, true)
      first = LoadTestProbe.snapshot().cpu

      # Burn some reductions between the two readings.
      Enum.reduce(1..200_000, 0, &(&1 + &2))
      second = LoadTestProbe.snapshot().cpu

      assert second.reductions > first.reductions
      assert second.runtime_ms >= first.runtime_ms

      cpu_schedulers =
        :erlang.system_info(:schedulers) + :erlang.system_info(:dirty_cpu_schedulers)

      assert length(second.schedulers) == cpu_schedulers

      for {{id, active1, total1}, {id2, active2, total2}} <-
            Enum.zip(first.schedulers, second.schedulers) do
        assert id == id2
        assert active2 >= active1 and total2 > total1
      end
    end

    test "top_n bounds the rankings, and the memory ranking is largest first" do
      snapshot = LoadTestProbe.snapshot(3)

      assert length(snapshot.top_memory) == 3
      assert length(snapshot.top_mailboxes) <= 3

      values = Enum.map(snapshot.top_memory, & &1.value)
      assert values == Enum.sort(values, :desc)
      assert snapshot.max_process_memory == hd(values)
    end
  end

  # Blocks without draining the mailbox, in a frame the probe can name.
  @doc false
  def park do
    receive do
      :never -> :ok
    end

    park()
  end
end
