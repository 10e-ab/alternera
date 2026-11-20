defmodule AlterneraProxy.Plugin.Provisional.HeapPeakTest do
  @moduledoc """
  A meter keeps the most memory a process reached, as its heap limit
  counts it, from the process's garbage collections: a process killed at
  its limit still leaves its peak, and a step's peak travels to the
  runner through `note/2` and `take/0`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Provisional.HeapPeak

  @mib 1_048_576

  # A list of `count` small tuples: heap, not binaries.
  defp allocate(count), do: Enum.map(1..count, &{&1, &1 + 1})

  test "the peak of a process that grew and let go is what it held at its largest" do
    meter = HeapPeak.start()
    test = self()

    pid =
      spawn(fn ->
        HeapPeak.watch(meter, self())
        list = allocate(1_000_000)
        send(test, {:length, length(list)})
        :erlang.garbage_collect()
        HeapPeak.done(meter)
        send(test, :done)
      end)

    assert_receive {:length, 1_000_000}, 5_000
    assert_receive :done, 5_000
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

    # A million 3-word tuples and their list cells: about 40 MB.
    peak = HeapPeak.stop(meter)
    assert peak > 30 * @mib
    assert peak < 400 * @mib
  end

  # The VM reports no collection for the one it kills the process at: the
  # peak is the last before it, which the process's growth puts within a
  # factor of a few of the limit. The runner notes the limit itself for a
  # step it knows was killed for its memory.
  test "a process killed at its heap limit leaves the peak it reached before the kill" do
    meter = HeapPeak.start()
    limit_words = 4 * 1024 * 1024

    {pid, ref} =
      spawn_monitor(fn ->
        HeapPeak.watch(meter, self())

        Process.flag(:max_heap_size, %{
          size: limit_words,
          kill: true,
          error_logger: false,
          include_shared_binaries: true
        })

        allocate(10_000_000)
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 10_000
    limit = limit_words * :erlang.system_info(:wordsize)
    peak = HeapPeak.stop(meter)
    assert peak > div(limit, 4)
    assert peak <= limit
  end

  test "binaries the process holds count, as include_shared_binaries counts them" do
    meter = HeapPeak.start()
    test = self()

    spawn(fn ->
      HeapPeak.watch(meter, self())
      big = :binary.copy("x", 20 * @mib)
      HeapPeak.done(meter)
      send(test, {:size, byte_size(big)})
    end)

    assert_receive {:size, _size}, 5_000
    assert HeapPeak.stop(meter) >= 20 * @mib
  end

  test "a meter that watched nothing reads 0, and ends with the process that started it" do
    assert HeapPeak.stop(HeapPeak.start()) == 0

    test = self()

    owner =
      spawn(fn ->
        send(test, {:meter, HeapPeak.start()})
        receive do: (:go -> :ok)
      end)

    assert_receive {:meter, meter}
    ref = Process.monitor(meter)
    send(owner, :go)
    assert_receive {:DOWN, ^ref, :process, ^meter, _reason}
  end

  test "no meter started: watching, finishing and stopping do nothing" do
    assert HeapPeak.watch(nil, self()) == :ok
    assert HeapPeak.done(nil) == :ok
    assert HeapPeak.stop(nil) == 0
  end

  test "note keeps the larger of a step's peaks with its limit, and take clears it" do
    assert HeapPeak.take() == nil

    HeapPeak.note(10, 100)
    HeapPeak.note(5, 50)
    HeapPeak.note(0, 1)
    assert HeapPeak.take() == %{peak_bytes: 10, limit_bytes: 100}
    assert HeapPeak.take() == nil

    HeapPeak.note(%{peak_bytes: 7, limit_bytes: nil})
    HeapPeak.note(nil)
    assert HeapPeak.take() == %{peak_bytes: 7, limit_bytes: nil}
  end
end
