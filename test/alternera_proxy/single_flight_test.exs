defmodule AlterneraProxy.SingleFlightTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.SingleFlight

  setup do
    %{table: :ets.new(:single_flight_test, [:set, :public])}
  end

  defp dead_pid do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    pid
  end

  defp live_pid do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp aged(age_ms), do: System.monotonic_time(:millisecond) - age_ms

  test "the first claim holds the key, and others find it held", %{table: table} do
    assert {:ok, claim} = SingleFlight.claim(table, :k)
    assert SingleFlight.held?(table, claim)
    assert SingleFlight.claimed?(table, :k)
    assert Task.await(Task.async(fn -> SingleFlight.claim(table, :k) end)) == :held
  end

  test "release frees the key", %{table: table} do
    {:ok, claim} = SingleFlight.claim(table, :k)
    :ok = SingleFlight.release(table, claim)
    refute SingleFlight.claimed?(table, :k)
    assert {:ok, _} = SingleFlight.claim(table, :k)
  end

  test "a released claim never frees a later one on the same key", %{table: table} do
    {:ok, first} = SingleFlight.claim(table, :k)
    :ets.delete(table, :k)
    {:ok, second} = SingleFlight.claim(table, :k)

    :ok = SingleFlight.release(table, first)
    refute SingleFlight.held?(table, first)
    assert SingleFlight.held?(table, second)
  end

  test "a claim whose owner died is taken over at once", %{table: table} do
    :ets.insert(table, {:k, dead_pid(), aged(0), make_ref()})
    refute SingleFlight.claimed?(table, :k)
    assert {:ok, claim} = SingleFlight.claim(table, :k)
    assert SingleFlight.held?(table, claim)
  end

  test "of many that find the same dead claim, one takes it over", %{table: table} do
    :ets.insert(table, {:k, dead_pid(), aged(0), make_ref()})
    # Owned by this process, so the winner's claim outlives its task.
    owner = self()

    results =
      1..20
      |> Enum.map(fn _ -> Task.async(fn -> SingleFlight.claim(table, :k, owner: owner) end) end)
      |> Enum.map(&Task.await/1)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == :held)) == 19
  end

  test "a live owner's claim holds until max_age_ms", %{table: table} do
    owner = live_pid()
    :ets.insert(table, {:k, owner, aged(50), make_ref()})

    assert SingleFlight.claim(table, :k, max_age_ms: 1_000) == :held
    assert {:ok, _} = SingleFlight.claim(table, :k, max_age_ms: 10)
  end

  test "a claim with no owner is taken over only by age", %{table: table} do
    :ets.insert(table, {:k, nil, aged(50), make_ref()})

    assert SingleFlight.claim(table, :k) == :held
    assert SingleFlight.claim(table, :k, max_age_ms: 1_000) == :held
    assert {:ok, _} = SingleFlight.claim(table, :k, max_age_ms: 10)
  end

  test "a row of another shape is taken over", %{table: table} do
    :ets.insert(table, {:k, true})
    assert {:ok, _} = SingleFlight.claim(table, :k)
  end

  test "a missing table raises" do
    assert_raise ArgumentError, fn -> SingleFlight.claim(:no_such_single_flight_table, :k) end
  end
end
