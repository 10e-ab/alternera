defmodule AlterneraProxy.Pipelines.PluginStore do
  @moduledoc """
  `Plugin.Provisional.Store` on `Pipelines.Store`: named stores only, a check of
  the name, the keys under `$cache/` refused to a write, and the dry run.
  """

  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.CacheKey

  @doc "See `AlterneraProxy.Plugin.Provisional.Store.get/3`."
  def get(tenant, name, key) do
    with {:ok, ref} <- ref(name), do: Store.lookup(tenant, ref, key)
  end

  @doc "See `AlterneraProxy.Plugin.Provisional.Store.put/5`."
  def put(tenant, name, key, value, opts) do
    with {:ok, ref} <- ref(name), :ok <- writable(key) do
      if opts[:dry_run?],
        do: preview_put(tenant, ref, key, opts),
        else: Store.put(tenant, ref, key, value, Keyword.delete(opts, :dry_run?))
    end
  end

  @doc "See `AlterneraProxy.Plugin.Provisional.Store.update/5`."
  def update(tenant, name, key, mode, opts) do
    with {:ok, ref} <- ref(name), :ok <- writable(key) do
      args = Keyword.delete(opts, :dry_run?)

      result =
        if opts[:dry_run?],
          do: Store.preview_update(tenant, ref, key, mode, args),
          else: Store.update(tenant, ref, key, mode, args)

      with {:ok, value, _meta} <- result, do: {:ok, value}
    end
  end

  @doc "See `AlterneraProxy.Plugin.Provisional.Store.delete/4`."
  def delete(tenant, name, key, opts) do
    with {:ok, ref} <- ref(name) do
      if opts[:dry_run?],
        do: {:ok, match?({:ok, _value, _meta}, Store.get(tenant, ref, key))},
        else: Store.delete(tenant, ref, key)
    end
  end

  @doc "See `AlterneraProxy.Plugin.Provisional.Store.entries/3`."
  def entries(tenant, name, opts) do
    with {:ok, ref} <- ref(name), do: Store.entries(tenant, ref, opts)
  end

  defp ref(name) do
    if Store.valid_name?(name), do: {:ok, {:named, name}}, else: {:error, :store_invalid_name}
  end

  defp writable(key) do
    if CacheKey.reserved?(key), do: {:error, :store_reserved_key}, else: :ok
  end

  defp preview_put(tenant, ref, key, opts) do
    if opts[:if_absent] && match?({:ok, _value, _meta}, Store.get(tenant, ref, key)),
      do: {:error, :store_key_exists},
      else: :ok
  end
end
