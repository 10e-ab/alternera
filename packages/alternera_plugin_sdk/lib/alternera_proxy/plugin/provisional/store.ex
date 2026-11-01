defmodule AlterneraProxy.Plugin.Provisional.Store do
  @moduledoc """
  Provisional: added for Script, and a change to it needs a changelog line but
  no new major (`docs/USER_PLUGINS_DESIGN.md`). The namespace has nothing to do
  with the context's `:provisional?` key.

  The tenant's named key-value stores, through `AlterneraProxy.Plugin.Host`.
  `tenant` is the context's `:store_tenant`. Under `dry_run?: true`, the
  context's `:dry_run?`, a write answers what it would have and writes nothing.

  A name the proxy does not accept is `{:error, :store_invalid_name}`, and a
  write to a key that holds a cache entry `{:error, :store_reserved_key}`.
  """

  alias AlterneraProxy.Plugin.Host

  @type error :: atom()
  @type mode :: {:replace, term()} | {:increment, number()} | {:merge, map()}

  @doc "The entry of `key`, or `:miss`."
  @spec get(String.t(), String.t(), String.t()) ::
          {:ok, %{value: term(), bytes: non_neg_integer()}} | :miss | {:error, error()}
  def get(tenant, name, key), do: Host.impl().store_get(tenant, name, key)

  @doc "Writes `key`. Takes `:ttl`, `:if_absent` and `:dry_run?`."
  @spec put(String.t(), String.t(), String.t(), term(), keyword()) :: :ok | {:error, error()}
  def put(tenant, name, key, value, opts \\ []),
    do: Host.impl().store_put(tenant, name, key, value, opts)

  @doc "Changes `key` by `mode`. Takes `:ttl`, `:create_if_missing`, `:initial` and `:dry_run?`."
  @spec update(String.t(), String.t(), String.t(), mode(), keyword()) ::
          {:ok, term()} | {:error, error()}
  def update(tenant, name, key, mode, opts \\ []),
    do: Host.impl().store_update(tenant, name, key, mode, opts)

  @doc "Deletes `key`, answering whether it held one. Takes `:dry_run?`."
  @spec delete(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, boolean()} | {:error, error()}
  def delete(tenant, name, key, opts \\ []),
    do: Host.impl().store_delete(tenant, name, key, opts)

  @doc "The entries of a store. Takes `:prefix` and `:limit`."
  @spec entries(String.t(), String.t(), keyword()) ::
          {:ok, [%{key: String.t(), value: term(), age_s: non_neg_integer()}],
           %{truncated: boolean()}}
          | {:error, error()}
  def entries(tenant, name, opts \\ []), do: Host.impl().store_entries(tenant, name, opts)
end
