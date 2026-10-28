defmodule AlterneraProxy.Pipelines.Store.EvictionTest do
  # Spec 062 (T002): limits evict the entries read least recently.
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.Limits

  setup do
    %{tenant: Ecto.UUID.generate()}
  end

  defp put_all(tenant, store, limits, keys) do
    for key <- keys, do: :ok = Store.put(tenant, store, key, key, limits: limits)
  end

  test "max_entries keeps the store at its size and evicts the coldest", %{tenant: t} do
    limits = Limits.new(%{max_entries: 10})
    store = {:named, "s"}
    put_all(t, store, limits, for(n <- 1..10, do: "k#{n}"))

    # Keys 6..10 are read after they were written: they are the hot ones.
    Process.sleep(5)
    for n <- 6..10, do: {:ok, _, _} = Store.get(t, store, "k#{n}")

    put_all(t, store, limits, for(n <- 11..15, do: "k#{n}"))

    keys = MapSet.new(Store.list_keys(t, store).keys, & &1.key)
    assert MapSet.size(keys) == 10
    for n <- 6..15, do: assert("k#{n}" in keys, "k#{n} was evicted")
    assert Store.stats(t, store).evictions == 5
    # The Stores tab's tenant total counts them too.
    assert Store.tenant_stats(t).evictions == 5
  end

  test "max_bytes evicts until the new value fits", %{tenant: t} do
    one = :erlang.external_size(String.duplicate("x", 100)) + byte_size("k1")
    limits = Limits.new(%{max_bytes: one * 3})
    store = {:named, "s"}

    for n <- 1..5,
        do: :ok = Store.put(t, store, "k#{n}", String.duplicate("x", 100), limits: limits)

    stats = Store.stats(t, store)
    assert stats.entries == 3
    assert stats.bytes <= one * 3
    assert stats.evictions == 2
  end

  test "the tenant's byte cap evicts across its stores", %{tenant: t} do
    one = :erlang.external_size(String.duplicate("x", 100)) + byte_size("k1")
    limits = Limits.new(%{tenant_max_bytes: one * 4})

    for n <- 1..3,
        do: :ok = Store.put(t, {:named, "a"}, "k#{n}", String.duplicate("x", 100), limits: limits)

    for n <- 1..3,
        do: :ok = Store.put(t, {:named, "b"}, "k#{n}", String.duplicate("x", 100), limits: limits)

    tenant = Store.tenant_stats(t)
    assert tenant.entries == 4
    assert tenant.bytes <= one * 4
    # The oldest writes, in store a, went first.
    assert Store.stats(t, {:named, "a"}).entries == 1
    assert Store.stats(t, {:named, "a"}).evictions == 2
    assert tenant.evictions == 2
  end

  test "the tenant's entry cap evicts across its stores", %{tenant: t} do
    limits = Limits.new(%{tenant_max_entries: 3})
    put_all(t, {:named, "a"}, limits, ["k1", "k2"])
    put_all(t, {:named, "b"}, limits, ["k1", "k2"])

    assert Store.tenant_stats(t).entries == 3
    assert Store.tenant_stats(t).evictions == 1
  end

  test "a single value larger than the whole budget is refused", %{tenant: t} do
    limits = Limits.new(%{max_bytes: 50, max_value_bytes: 10_000})

    assert {:error, :store_value_too_large} =
             Store.put(t, {:named, "s"}, "k", String.duplicate("x", 500), limits: limits)

    assert Store.stats(t, {:named, "s"}).entries == 0
  end

  test "another tenant's entries are never evicted", %{tenant: t} do
    other = Ecto.UUID.generate()
    roomy = Limits.new(%{})
    :ok = Store.put(other, {:named, "s"}, "k", "v", limits: roomy)

    tight = Limits.new(%{tenant_max_entries: 1})
    put_all(t, {:named, "s"}, tight, ["a", "b", "c"])

    assert {:ok, "v", _} = Store.get(other, {:named, "s"}, "k")
  end
end
