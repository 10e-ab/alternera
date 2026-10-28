defmodule AlterneraProxy.Pipelines.HostVerdictCapTest do
  @moduledoc """
  `Pipelines.Evaluator.has_pipelines_for_host?/2` writes a per-host verdict
  only while the tenant is under `max_host_verdicts/0`; past the bound the
  answer is still computed, and `Pipelines.Cache.clear/2` resets the count
  with the verdicts.
  """
  # async: false — `:pipelines_cache` is one named ETS table for the node.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Cache
  alias AlterneraProxy.Pipelines.Evaluator

  setup do
    Cache.start()
    tenant = Ecto.UUID.generate()
    now = System.monotonic_time(:millisecond)

    # An interpreted tenant whose only pipeline has a glob host pattern: the
    # pattern tier, so the index scans for the answer and the verdict is
    # cached.
    :ets.insert(:pipelines_cache, {{tenant, :eval_mode}, {:interpreted, now}})

    :ets.insert(
      :pipelines_cache,
      {{tenant, :pipelines}, [%{id: "p1", host_pattern: "api-*.example.com"}]}
    )

    on_exit(fn ->
      Cache.clear(tenant)
      :ets.delete(:pipelines_cache, {tenant, :eval_mode})
    end)

    {:ok, tenant: tenant}
  end

  defp verdict(tenant, host),
    do: :ets.lookup(:pipelines_cache, {tenant, :host_has_pipelines, host})

  defp count_key(tenant), do: {tenant, :host_has_pipelines, :count}

  test "a verdict is written while the tenant is under the bound", %{tenant: tenant} do
    assert Evaluator.has_pipelines_for_host?(tenant, "api-1.example.com") == :has_pipelines
    assert Evaluator.has_pipelines_for_host?(tenant, "other.example.com") == :no_pipelines

    assert [{_, true}] = verdict(tenant, "api-1.example.com")
    assert [{_, false}] = verdict(tenant, "other.example.com")
    assert [{_, 2}] = :ets.lookup(:pipelines_cache, count_key(tenant))
  end

  test "past the bound the answer is computed but not written", %{tenant: tenant} do
    :ets.insert(:pipelines_cache, {count_key(tenant), Evaluator.max_host_verdicts()})

    assert Evaluator.has_pipelines_for_host?(tenant, "api-2.example.com") == :has_pipelines
    assert Evaluator.has_pipelines_for_host?(tenant, "nothing.example.com") == :no_pipelines

    assert verdict(tenant, "api-2.example.com") == []
    assert verdict(tenant, "nothing.example.com") == []
  end

  test "clearing the tenant's cache resets the count with the verdicts", %{tenant: tenant} do
    assert Evaluator.has_pipelines_for_host?(tenant, "api-3.example.com") == :has_pipelines
    assert [{_, 1}] = :ets.lookup(:pipelines_cache, count_key(tenant))

    Cache.clear(tenant)

    assert :ets.lookup(:pipelines_cache, count_key(tenant)) == []
    assert verdict(tenant, "api-3.example.com") == []
    assert :ets.lookup(:pipelines_cache, {tenant, :host_has_pipelines, :index}) == []
  end
end
