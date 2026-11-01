defmodule AlterneraProxy.Plugin.Provisional.Cache do
  @moduledoc """
  Provisional: added for Validate, and a change to it needs a changelog line but
  no new major (`docs/USER_PLUGINS_DESIGN.md`). The namespace has nothing to do
  with the context's `:provisional?` key.

  What a plugin compiled once and would rather not compile again, through
  `AlterneraProxy.Plugin.Host`. It is for a value that can be rebuilt from its
  key: an entry lives in this node's memory, can be gone on the next read, and a
  write to the pipelines of a tenant does not touch it. Data that has to stay
  belongs in `AlterneraProxy.Plugin.Provisional.Store`.

  `name` is the plugin's own, usually its id, and is shared by every tenant. Two
  tenants asking for the same key get the same value, so a key holds all a value
  depends on, and a tenant goes into the key when the value is its own. A key is
  any term and compared as a whole; two keys never share a value.

  A name keeps about `:max_entries` entries, 512 by default. Past that they are
  all dropped and rebuilt as they are used, since a tenant may be what writes the
  keys. The count is not atomic and may run a little ahead, so the flush can come
  early.
  """

  alias AlterneraProxy.Plugin.Host

  @max_entries 512

  @doc "The value kept under `key`, or `:miss`."
  @spec get(String.t(), term()) :: {:ok, term()} | :miss
  def get(name, key), do: Host.impl().cache_get(name, key)

  @doc "Keeps `value` under `key`. Takes `:max_entries`."
  @spec put(String.t(), term(), term(), keyword()) :: :ok
  def put(name, key, value, opts \\ []) do
    Host.impl().cache_put(name, key, value, Keyword.get(opts, :max_entries, @max_entries))
  end

  @doc """
  The value kept under `key`, or what `build` returns, which is kept. What
  `build` raises goes through and keeps nothing. Two processes that miss together
  both build. Takes `:max_entries`.
  """
  @spec fetch(String.t(), term(), (-> value), keyword()) :: value when value: term()
  def fetch(name, key, build, opts \\ []) when is_function(build, 0) do
    case get(name, key) do
      {:ok, value} ->
        value

      :miss ->
        value = build.()
        :ok = put(name, key, value, opts)
        value
    end
  end
end
