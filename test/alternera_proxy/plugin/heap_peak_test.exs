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

  test "a meter that watched nothing reads 0" do
    assert HeapPeak.stop(HeapPeak.start()) == 0
  end

  test "a meter ends with the process that started it: its process is no longer traced" do
    test = self()

    {owner, owner_ref} =
      spawn_monitor(fn ->
        send(test, {:meter, HeapPeak.start()})
        receive do: (:go -> :ok)
      end)

    assert_receive {:meter, meter}

    watched =
      spawn(fn ->
        HeapPeak.watch(meter, self())
        list = allocate(200_000)
        HeapPeak.done(meter)
        send(test, {:length, length(list)})
        receive do: (:go -> :ok)
      end)

    assert_receive {:length, 200_000}, 5_000
    send(owner, :go)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, _reason}

    # The collector hears of the owner's end on its own: until then the
    # meter still reads the process's size.
    assert Enum.any?(1..100, fn _ ->
             HeapPeak.stop(meter) == 0 or (Process.sleep(10) && false)
           end)

    send(watched, :go)
  end

  test "two meters on one process each keep its peak" do
    first = HeapPeak.start()
    second = HeapPeak.start()
    test = self()

    spawn(fn ->
      HeapPeak.watch(first, self())
      HeapPeak.watch(second, self())
      list = allocate(500_000)
      HeapPeak.done(first)
      HeapPeak.done(second)
      send(test, {:length, length(list)})
    end)

    assert_receive {:length, 500_000}, 5_000
    assert HeapPeak.stop(first) > 10 * @mib
    assert HeapPeak.stop(second) > 10 * @mib
  end

  test "many processes metered at once keep their own peaks" do
    test = self()

    meters =
      for size <- [100_000, 400_000, 1_600_000] do
        meter = HeapPeak.start()

        spawn(fn ->
          HeapPeak.watch(meter, self())
          list = allocate(size)
          HeapPeak.done(meter)
          send(test, {:length, size, length(list)})
        end)

        {size, meter}
      end

    for {size, _meter} <- meters, do: assert_receive({:length, ^size, ^size}, 10_000)
    [small, middle, large] = for {_size, meter} <- meters, do: HeapPeak.stop(meter)
    assert small < middle
    assert middle < large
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
