defmodule Alternera.Pipelines.CacheClearTest do
  @moduledoc """
  `Pipelines.Cache.clear/1` for one tenant drops the entry the engine reads,
  `{tenant_id, :pipelines}`, and the tenant's host-pipelines entries, and
  leaves other tenants and the evaluation mode alone. For every tenant it
  empties the table and erases the lists it named.
  """
  # async: false — `:pipelines_cache` is one named ETS table for the node,
  # and `Cache.clear(:all)` empties it: beside an async test it deletes the
  # rows that test just wrote (an evaluation mode primed by an activation).
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.Cache

  setup do
    Cache.start()
    tenant = Ecto.UUID.generate()
    other = Ecto.UUID.generate()

    on_exit(fn ->
      for t <- [tenant, other],
          key <- [{t, :pipelines}, {t, :eval_mode}, {t, :host_has_pipelines, "a.example"}],
          do: :ets.delete(:pipelines_cache, key)
    end)

    {:ok, tenant: tenant, other: other}
  end

  test "clears what the engine reads for that tenant only", %{tenant: tenant, other: other} do
    for t <- [tenant, other] do
      :ets.insert(:pipelines_cache, {{t, :pipelines}, [:cached]})
      :ets.insert(:pipelines_cache, {{t, :host_has_pipelines, "a.example"}, true})
      :ets.insert(:pipelines_cache, {{t, :eval_mode}, :interpreted})
    end

    assert :ok = Cache.clear(tenant)

    assert :ets.lookup(:pipelines_cache, {tenant, :pipelines}) == []
    assert :ets.lookup(:pipelines_cache, {tenant, :host_has_pipelines, "a.example"}) == []
    assert [_] = :ets.lookup(:pipelines_cache, {tenant, :eval_mode})

    assert [_] = :ets.lookup(:pipelines_cache, {other, :pipelines})
    assert [_] = :ets.lookup(:pipelines_cache, {other, :host_has_pipelines, "a.example"})
  end

  test "a clear of every tenant empties the table and erases the lists it named",
       %{tenant: tenant} do
    key = {Alternera.Pipelines.Engine, :pipelines, tenant, 1}
    :persistent_term.put(key, [:cached])
    on_exit(fn -> :persistent_term.erase(key) end)
    :ets.insert(:pipelines_cache, {{tenant, :pipelines}, {:persistent_term, key}})
    :ets.insert(:pipelines_cache, {{tenant, :eval_mode}, :interpreted})

    assert :ok = Cache.clear(:all)

    assert :ets.lookup(:pipelines_cache, {tenant, :pipelines}) == []
    assert :ets.lookup(:pipelines_cache, {tenant, :eval_mode}) == []
    assert :persistent_term.get(key, :erased) == :erased
  end
end
