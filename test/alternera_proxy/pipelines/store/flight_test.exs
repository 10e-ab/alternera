defmodule AlterneraProxy.Pipelines.Store.FlightTest do
  @moduledoc """
  The single flight of a cache container (spec 062 R6): the first miss
  leads, later misses of the same key wait for its entry, a bounded time.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Store.Flight

  setup do
    %{key: {Ecto.UUID.generate(), {:named, "f"}, "k"}}
  end

  defp leader, do: {self(), make_ref()}

  # A waiter in a process of its own; its answer comes back as a message.
  defp wait(key, wait_ms) do
    test = self()

    spawn(fn ->
      send(test, {:waited, self(), Flight.join(key, {self(), make_ref()}, wait_ms)})
    end)
  end

  defp waiting?(key, count) do
    Enum.any?(1..50, fn _ ->
      Flight.waiters(key) == count or (Process.sleep(10) && false)
    end)
  end

  test "the first miss leads; waiters get the leader's entry", %{key: key} do
    me = leader()
    assert Flight.join(key, me, 1_000) == :lead

    a = wait(key, 2_000)
    b = wait(key, 2_000)
    assert waiting?(key, 2)

    :ok = Flight.complete(key, me, %{value: 1})
    assert_receive {:waited, ^a, {:hit, %{value: 1}}}
    assert_receive {:waited, ^b, {:hit, %{value: 1}}}

    # Done: the next miss leads again.
    assert Flight.join(key, leader(), 1_000) == :lead
  end

  test "a leader that abandons sends its waiters on their way", %{key: key} do
    me = leader()
    assert Flight.join(key, me, 1_000) == :lead
    a = wait(key, 2_000)
    assert waiting?(key, 1)

    :ok = Flight.abandon(key, me)
    assert_receive {:waited, ^a, :go}
  end

  test "a leader process that dies sends its waiters on their way", %{key: key} do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:led, Flight.join(key, {self(), make_ref()}, 1_000)})
        receive do: (:stop -> :ok)
      end)

    assert_receive {:led, :lead}
    a = wait(key, 2_000)
    assert waiting?(key, 1)

    send(pid, :stop)
    assert_receive {:waited, ^a, :go}
  end

  test "a waiter that times out goes on uncached", %{key: key} do
    assert Flight.join(key, leader(), 5_000) == :lead
    a = wait(key, 50)
    assert_receive {:waited, ^a, :wait_timeout}, 1_000
  end

  test "a wait of 0 never waits", %{key: key} do
    assert Flight.join(key, leader(), 5_000) == :lead
    assert Flight.join(key, {spawn(fn -> :ok end), make_ref()}, 0) == :wait_timeout
  end

  test "the wait is capped by the deadline" do
    assert Flight.wait_ms(5_000, 200) == 200
    assert Flight.wait_ms(100, 10_000) == 100
    assert Flight.wait_ms(70_000, nil) == 60_000
  end

  test "two streams of one process: the second never waits on the first", %{key: key} do
    pid = self()
    assert Flight.join(key, {pid, :stream_1}, 5_000) == :lead
    # Waiting would block the process that must finish the first stream.
    assert Flight.join(key, {pid, :stream_2}, 5_000) == :go
  end

  test "release drops what a stream led", %{key: key} do
    stream = {self(), :stream_1}
    other_key = put_elem(key, 2, "other")

    assert Flight.join(key, stream, 5_000) == :lead
    assert Flight.join(other_key, {self(), :stream_2}, 5_000) == :lead
    a = wait(key, 2_000)
    assert waiting?(key, 1)

    :ok = Flight.release(stream)
    assert_receive {:waited, ^a, :go}
    # The other stream still leads its own key.
    assert Flight.waiters(other_key) == 0
    assert Flight.join(other_key, {spawn(fn -> :ok end), make_ref()}, 0) == :wait_timeout
  end

  test "a flight whose leader never finishes ends after its lead time", %{key: key} do
    assert Flight.join(key, leader(), 5_000, lead_ms: 50) == :lead
    a = wait(key, 2_000)
    assert_receive {:waited, ^a, :go}, 1_000
    assert Flight.join(key, leader(), 1_000) == :lead
  end
end
