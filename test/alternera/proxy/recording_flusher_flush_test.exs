defmodule Alternera.Proxy.RecordingFlusherFlushTest do
  @moduledoc """
  `RecordingFlusher.flush/1` writes the rows that wait when it is called. It
  used to go on until a pass found none, so with rows arriving all the time it
  ended when they did, and `WebSocketRecorder` waited with every tenant's
  session updates behind it.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.RecordingFlusher

  defmodule EndlessBuffer do
    @moduledoc "A buffer where every chunk that is written brings a new row."
    @behaviour Alternera.Proxy.RecordingFlusher

    @table :recording_flusher_flush_test

    def ets_table_specs, do: [{@table, [:named_table, :public, :set]}]

    @impl true
    def watermark, do: nil

    @impl true
    def event_prefix, do: [:alternera, :recording_flusher_flush_test]

    @impl true
    def buffered_count, do: RecordingFlusher.count_rows(@table)

    @impl true
    def select_ids(max), do: RecordingFlusher.ids(__MODULE__, @table, max)

    @impl true
    def flush_chunk(ids) do
      for {id, test_pid} <- RecordingFlusher.rows(__MODULE__, @table, ids) do
        if id == :slow do
          send(test_pid, {:stopped, self()})
          receive do: (:go_on -> :ok)
        end

        :ets.delete(@table, id)
      end

      if :persistent_term.get(@table, true), do: :ets.insert(@table, {make_ref(), nil})
      {:flushed, length(ids)}
    end

    def put(id), do: :ets.insert(@table, {id, self()})
    def waiting?(id), do: :ets.member(@table, id)
    def stop_arrivals, do: :persistent_term.put(@table, false)
    def clean_up, do: :persistent_term.erase(@table)
  end

  setup do
    for {name, opts} <- EndlessBuffer.ets_table_specs(), do: :ets.new(name, opts)

    {:ok, pid} =
      RecordingFlusher.start_link(EndlessBuffer, %{
        flush_interval: 60_000,
        flush_batch_size: 1,
        flush_concurrency: 2,
        max_rows_per_tick: 10
      })

    # Let the tick it starts with pass.
    _ = :sys.get_state(pid)
    on_exit(&EndlessBuffer.clean_up/0)
    %{pid: pid}
  end

  # The drain at shutdown does go on until nothing is left.
  defp stop(pid) do
    EndlessBuffer.stop_arrivals()
    GenServer.stop(pid)
    assert EndlessBuffer.buffered_count() == 0
  end

  test "ends while rows keep arriving", %{pid: pid} do
    for id <- 1..25, do: EndlessBuffer.put(id)

    # A tick of the flusher's may have written some of those that came meanwhile.
    assert {:ok, flushed} = GenServer.call(pid, :flush, 2_000)
    assert flushed >= 25
    refute Enum.any?(1..25, &EndlessBuffer.waiting?/1)
    assert EndlessBuffer.buffered_count() == 25

    stop(pid)
  end

  test "writes a row that came while a pass was going", %{pid: pid} do
    EndlessBuffer.put(:slow)
    RecordingFlusher.wake(EndlessBuffer)
    assert_receive {:stopped, chunk}, 2_000

    EndlessBuffer.put(:late)
    flush = Task.async(fn -> GenServer.call(pid, :flush, 2_000) end)
    refute Task.yield(flush, 50), "the flush did not wait for the running chunk"
    send(chunk, :go_on)

    assert {:ok, flushed} = Task.await(flush)
    assert flushed >= 2
    refute EndlessBuffer.waiting?(:slow)
    refute EndlessBuffer.waiting?(:late)

    stop(pid)
  end
end
