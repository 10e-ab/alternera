defmodule AlterneraProxy.Plugin.Provisional.HeapPeak do
  @moduledoc """
  Provisional: added for the runner and Script, and a change to it needs a
  changelog line but no new major (`docs/USER_PLUGINS_DESIGN.md`).

  The most memory a step's process reached, as its heap limit
  (`StepHeap`, `max_heap_size` with `include_shared_binaries`) counts it:
  the heap's blocks, the old heap's, the heap fragments and the
  reference-counted binaries the process holds. The BEAM keeps no peak, and
  a reading taken now and then misses a parse that grows and is collected
  in between, so a meter traces the process's garbage collections in a
  trace session of its own (`:trace.session_create/3`, which leaves any
  other tracer of the process alone) and keeps the largest size any
  collection reports, before or after it, and the size when it is stopped.
  The VM checks `max_heap_size` at the same collections, so the peak and
  the limit are the same kind of number. The collection the VM kills a
  process at reports nothing, so the trace of a process killed at its
  limit ends at the collection before, often half the limit or less: a
  caller that knows the process was killed for its memory notes the limit
  as its peak (`note/2`), which the kill shows it reached.

  A meter is a process of its own (`start/0`), started by the process that
  waits for the step, so a step's process killed at its limit still
  leaves its peak with the meter; the step's process puts itself under it
  first thing (`watch/2`), before it allocates, and the waiting process
  reads the peak with `stop/1`. The meter exits on `stop/1`, or when the
  process that started it goes. A meter costs a process, a trace session
  and a message per collection, a few hundred on a step that parses tens
  of megabytes, so it is started only for work on a body over the inline
  threshold: the runner meters a step it runs under a heap limit, the
  Script sandbox a call that takes in more than the threshold
  (`Plugin.Host.inline_threshold_bytes/0`). `watch/2`, `done/1` and
  `stop/1` take nil, the meter not started, and do nothing.

  A step's peak travels like its reductions (`Reductions`): the process
  that waited notes it (`note/2`), with the limit the process ran under,
  and the runner takes it after the step (`take/0`), so no plugin result
  carries it. Two notes in one step (a step on a held body whose Script
  call ran in a sandbox of its own) keep the larger peak and its limit.
  """

  @key {__MODULE__, :noted}

  @typedoc "A meter (`start/0`); nil where none was started."
  @opaque meter :: pid() | nil

  @typedoc "A step's noted peak and the limit it ran under, in bytes (`take/0`)."
  @type noted :: %{peak_bytes: non_neg_integer(), limit_bytes: pos_integer() | nil}

  @gc_events [:gc_minor_start, :gc_minor_end, :gc_major_start, :gc_major_end]

  @doc "Starts a meter owned by the calling process; it measures nothing until `watch/2`."
  @spec start() :: meter()
  def start do
    owner = self()
    spawn(fn -> meter_init(owner) end)
  end

  @doc """
  Puts `pid` under `meter`, returning once its collections are traced:
  called by the step's process on itself before it does any work.
  """
  @spec watch(meter(), pid()) :: :ok
  def watch(nil, _pid), do: :ok

  def watch(meter, pid) do
    ref = Process.monitor(meter)
    send(meter, {:watch, pid, self(), ref})

    receive do
      {^ref, :watching} ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, :process, _meter, _reason} ->
        :ok
    end
  end

  @doc """
  Hands `meter` the calling process's size now, returning once it has it:
  called by the watched process at the end of its work, since a process
  that never collected garbage reported nothing, and one that has exited
  can no longer be read.
  """
  @spec done(meter()) :: :ok
  def done(nil), do: :ok

  def done(meter) do
    ref = Process.monitor(meter)
    send(meter, {:now, bytes_now(self()), self(), ref})

    receive do
      {^ref, :noted} ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, :process, _meter, _reason} ->
        :ok
    end
  end

  @doc """
  The peak, in bytes, of the process `meter` watched (0 when it watched
  none), and the meter's end.
  """
  @spec stop(meter()) :: non_neg_integer()
  def stop(nil), do: 0

  def stop(meter) do
    ref = Process.monitor(meter)
    send(meter, {:stop, self(), ref})

    receive do
      {^ref, {:peak, bytes}} ->
        Process.demonitor(ref, [:flush])
        bytes

      {:DOWN, ^ref, :process, _meter, _reason} ->
        0
    end
  end

  @doc """
  Notes a peak of `peak_bytes` under a limit of `limit_bytes` (nil: none)
  for the step the calling process is running; `take/0` reads it.
  """
  @spec note(non_neg_integer(), pos_integer() | nil) :: :ok
  def note(peak_bytes, limit_bytes) when is_integer(peak_bytes) and peak_bytes > 0 do
    case :erlang.get(@key) do
      %{peak_bytes: noted} when noted >= peak_bytes ->
        :ok

      _none_or_lower ->
        :erlang.put(@key, %{peak_bytes: peak_bytes, limit_bytes: limit_bytes})
        :ok
    end
  end

  def note(_peak_bytes, _limit_bytes), do: :ok

  @doc "Notes what `take/0` returned elsewhere (nil: nothing)."
  @spec note(noted() | nil) :: :ok
  def note(%{peak_bytes: peak, limit_bytes: limit}), do: note(peak, limit)
  def note(nil), do: :ok

  @doc "The peak noted since the last `take/0`, cleared; nil when none was."
  @spec take() :: noted() | nil
  def take do
    case :erlang.erase(@key) do
      :undefined -> nil
      noted -> noted
    end
  end

  # ── the meter ──────────────────────────────────────────────────────────

  defp meter_init(owner) do
    monitor = Process.monitor(owner)
    await_watch(owner, monitor)
  end

  defp await_watch(owner, monitor) do
    receive do
      {:watch, pid, from, ref} ->
        session = :trace.session_create(__MODULE__, self(), [])
        _ = :trace.process(session, pid, true, [:garbage_collection])
        send(from, {ref, :watching})
        measure(%{pid: pid, session: session, owner: owner, monitor: monitor, peak: 0})

      {:stop, from, ref} ->
        send(from, {ref, {:peak, 0}})

      {:DOWN, ^monitor, :process, ^owner, _reason} ->
        :ok
    end
  end

  defp measure(state) do
    pid = state.pid
    monitor = state.monitor
    owner = state.owner

    receive do
      {:trace, ^pid, event, info} when event in @gc_events ->
        measure(%{state | peak: max(state.peak, gc_words(info) * :erlang.system_info(:wordsize))})

      {:now, bytes, from, ref} ->
        send(from, {ref, :noted})
        measure(%{state | peak: max(state.peak, bytes)})

      {:stop, from, ref} ->
        :trace.session_destroy(state.session)
        send(from, {ref, {:peak, max(state.peak, bytes_now(pid))}})

      {:DOWN, ^monitor, :process, ^owner, _reason} ->
        :trace.session_destroy(state.session)
    end
  end

  # What `max_heap_size` with `include_shared_binaries` counts, in words.
  defp gc_words(info) do
    Enum.reduce(
      [:heap_block_size, :old_heap_block_size, :mbuf_size, :bin_vheap_size, :bin_old_vheap_size],
      0,
      fn key, sum -> sum + Keyword.get(info, key, 0) end
    )
  end

  # The process's size now, in bytes, when it is still there: one that
  # never collected garbage reports nothing to the trace.
  defp bytes_now(pid) do
    case Process.info(pid, [:total_heap_size, :binary]) do
      [total_heap_size: words, binary: binaries] ->
        words * :erlang.system_info(:wordsize) +
          Enum.reduce(binaries, 0, fn {_id, size, _refs}, sum -> sum + size end)

      nil ->
        0
    end
  end
end
