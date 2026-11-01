defmodule AlterneraProxy.Pipelines.PluginCacheTest do
  @moduledoc "`Plugin.Provisional.Cache` on the proxy's `:pipelines_cache` table."
  # async: false — it clears the application's shared `:pipelines_cache` table.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Cache, as: PipelinesCache
  alias AlterneraProxy.Plugin.Provisional.Cache

  setup do
    name = "cache-test-#{System.unique_integer([:positive])}"
    on_exit(fn -> PipelinesCache.clear(:all) end)
    %{name: name}
  end

  defp rows(name),
    do: length(:ets.match(:pipelines_cache, {{:plugin_cache, name, :_}, :"$1", :_}))

  test "a value is built once", %{name: name} do
    assert :miss = Cache.get(name, %{"k" => 1})
    assert :built = Cache.fetch(name, %{"k" => 1}, fn -> :built end)
    assert :built = Cache.fetch(name, %{"k" => 1}, fn -> flunk("built twice") end)
  end

  test "what build raises keeps nothing", %{name: name} do
    assert_raise RuntimeError, fn -> Cache.fetch(name, :k, fn -> raise "no" end) end
    assert :miss = Cache.get(name, :k)
  end

  test "names do not share entries", %{name: name} do
    other = name <> "-other"
    assert :ok = Cache.put(name, :k, 1)
    assert :miss = Cache.get(other, :k)
  end

  test "a row that holds another key is a miss", %{name: name} do
    assert :ok = Cache.put(name, :k, 1)
    [row] = :ets.match(:pipelines_cache, {:"$1", :k, 1}) |> List.flatten()
    :ets.insert(:pipelines_cache, {row, :other, 1})
    assert :miss = Cache.get(name, :k)
  end

  test "past its limit a name starts again, and leaves the others", %{name: name} do
    other = name <> "-other"
    assert :ok = Cache.put(other, :k, 1)

    for n <- 1..11, do: assert(:ok = Cache.put(name, n, n, max_entries: 10))

    assert rows(name) == 1
    assert {:ok, 11} = Cache.get(name, 11)
    assert {:ok, 1} = Cache.get(other, :k)
  end

  test "clearing everything drops them", %{name: name} do
    assert :ok = Cache.put(name, :k, 1)
    PipelinesCache.clear(:all)
    assert :miss = Cache.get(name, :k)
  end
end
