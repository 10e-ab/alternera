defmodule AlterneraProxy.Proxy.TtlCacheTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.TtlCache

  setup do
    table = :"ttl_cache_test_#{System.unique_integer([:positive])}"
    :ok = TtlCache.init(table)
    on_exit(fn -> if :ets.whereis(table) != :undefined, do: :ets.delete(table) end)
    %{table: table}
  end

  defp counting_load(value) do
    counter = :counters.new(1, [])

    load = fn ->
      :counters.add(counter, 1, 1)
      value
    end

    {load, fn -> :counters.get(counter, 1) end}
  end

  test "an {:ok, value} is stored and served until it expires", %{table: table} do
    {load, reads} = counting_load({:ok, :v})

    assert TtlCache.fetch(table, :k, 60_000, load) == {:ok, :v}
    assert TtlCache.fetch(table, :k, 60_000, load) == {:ok, :v}
    assert reads.() == 1
  end

  test "an expired entry is read again", %{table: table} do
    {load, reads} = counting_load({:ok, :v})

    TtlCache.fetch(table, :k, 1, load)
    Process.sleep(5)
    TtlCache.fetch(table, :k, 1, load)
    assert reads.() == 2
  end

  test "anything but {:ok, value} is returned and not stored", %{table: table} do
    {load, reads} = counting_load({:error, :not_found})

    assert TtlCache.fetch(table, :k, 60_000, load) == {:error, :not_found}
    assert TtlCache.fetch(table, :k, 60_000, load) == {:error, :not_found}
    assert reads.() == 2
  end

  test "delete, match_delete and clear drop entries", %{table: table} do
    TtlCache.fetch(table, {:a, 1}, 60_000, fn -> {:ok, 1} end)
    TtlCache.fetch(table, {:a, 2}, 60_000, fn -> {:ok, 2} end)
    TtlCache.fetch(table, {:b, 1}, 60_000, fn -> {:ok, 3} end)

    :ok = TtlCache.delete(table, {:a, 1})
    assert :ets.lookup(table, {:a, 1}) == []

    :ok = TtlCache.match_delete(table, {{:a, :_}, :_, :_})
    assert :ets.lookup(table, {:a, 2}) == []
    assert [_] = :ets.lookup(table, {:b, 1})

    :ok = TtlCache.clear(table)
    assert :ets.lookup(table, {:b, 1}) == []

    # The generation survives a clear, and the cache still stores.
    assert TtlCache.fetch(table, :k, 60_000, fn -> {:ok, :v} end) == {:ok, :v}
    assert [_] = :ets.lookup(table, :k)
  end

  # The race this module exists for: a write drops the entry while a read
  # of the value it changed is in flight; the read must not become the cache.
  test "a value read while a drop came in is returned but not stored", %{table: table} do
    load = fn ->
      :ok = TtlCache.delete(table, :k)
      {:ok, :read_before_the_write}
    end

    assert TtlCache.fetch(table, :k, 60_000, load) == {:ok, :read_before_the_write}
    assert :ets.lookup(table, :k) == []
  end

  test "a drop of another key also keeps an in-flight read out", %{table: table} do
    load = fn ->
      :ok = TtlCache.match_delete(table, {:other, :_, :_})
      {:ok, :v}
    end

    assert TtlCache.fetch(table, :k, 60_000, load) == {:ok, :v}
    assert :ets.lookup(table, :k) == []
  end

  test "without the table nothing is cached and nothing raises" do
    table = :ttl_cache_test_no_table
    {load, reads} = counting_load({:ok, :v})

    assert TtlCache.fetch(table, :k, 60_000, load) == {:ok, :v}
    assert TtlCache.fetch(table, :k, 60_000, load) == {:ok, :v}
    assert reads.() == 2
    assert TtlCache.delete(table, :k) == :ok
    assert TtlCache.clear(table) == :ok
  end
end
