defmodule ReactiveProxy.Testing.LoadTestProbeTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.LoadTestProbe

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
