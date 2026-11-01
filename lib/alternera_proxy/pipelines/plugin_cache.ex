defmodule AlterneraProxy.Pipelines.PluginCache do
  @moduledoc """
  The proxy's side of `Plugin.Provisional.Cache`: entries in the
  `:pipelines_cache` ETS table, so that `Pipelines.Cache.clear(:all)` drops them
  and a scan of the table walks them.

  A row's key holds a SHA-256 of the plugin's key, and the row holds the key
  itself, compared on every hit, so a large key costs a hash and two keys never
  share a value. Each name has its own count, in a row of its own, and past its
  limit all its rows go.
  """

  @table :pipelines_cache

  @spec get(String.t(), term()) :: {:ok, term()} | :miss
  def get(name, key) do
    row = row_key(name, key)

    case :ets.lookup(@table, row) do
      [{^row, ^key, value}] -> {:ok, value}
      _none -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @spec put(String.t(), term(), term(), pos_integer()) :: :ok
  def put(name, key, value, max_entries) do
    count = {:plugin_cache_count, name}

    if :ets.update_counter(@table, count, 1, {count, 0}) > max_entries do
      :ets.match_delete(@table, {{:plugin_cache, name, :_}, :_, :_})
      :ets.insert(@table, {count, 1})
    end

    :ets.insert(@table, {row_key(name, key), key, value})
    :ok
  rescue
    # No table (a test without the application's cache): built, not kept.
    ArgumentError -> :ok
  end

  defp row_key(name, key) do
    {:plugin_cache, name, :crypto.hash(:sha256, :erlang.term_to_binary(key, [:deterministic]))}
  end
end
