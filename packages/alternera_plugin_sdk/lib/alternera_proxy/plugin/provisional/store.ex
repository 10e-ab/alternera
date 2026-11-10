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

  A store the tenant marked secret (`secret?/2`) holds values the recording
  must never show. A step that hands one on says so in its summary:
  `secret_outputs: true` records its `value` output as a placeholder, and
  `header_vars`, a map of each variable it wrote the value to and
  `secret_mark/0`, records those variables the same way.

  A cache container keeps its entries in a store of its own, which a step
  reaches only through `invalidate/4`: the host gives a step whose options
  hold `operation: :invalidate` and `cache: id` the container's target as
  `:cache_target` when it prepares the pipeline, and `invalidate/4` makes
  the container's key on the exchange and removes its entries.
  """

  @secret_mark "$secret"

  alias AlterneraProxy.Plugin.Host

  @type error :: atom()
  @type mode :: {:replace, term()} | {:increment, number()} | {:merge, map()}

  @doc "The entry of `key` (its value, its size and its age in seconds), or `:miss`."
  @spec get(String.t(), String.t(), String.t()) ::
          {:ok, %{value: term(), bytes: non_neg_integer(), age_s: non_neg_integer()}}
          | :miss
          | {:error, error()}
  def get(tenant, name, key), do: Host.impl().store_get(tenant, name, key)

  @doc "Writes `key`. Takes `:ttl`, `:if_absent` and `:dry_run?`."
  @spec put(String.t(), String.t(), String.t(), term(), keyword()) :: :ok | {:error, error()}
  def put(tenant, name, key, value, opts \\ []),
    do: Host.impl().store_put(tenant, name, key, value, opts)

  @doc """
  Changes `key` by `mode`, answering the value it holds now and whether the
  change created it. Takes `:ttl`, `:create_if_missing`, `:initial` and
  `:dry_run?`.
  """
  @spec update(String.t(), String.t(), String.t(), mode(), keyword()) ::
          {:ok, term(), %{created: boolean()}} | {:error, error()}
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

  @doc "Whether the proxy accepts `name` as a store's name."
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name), do: Host.impl().store_valid_name?(name)

  @doc "Whether a store can hold `value` as it is: text, numbers, booleans, nil, lists and objects of them."
  @spec plain?(term()) :: boolean()
  def plain?(value), do: Host.impl().store_plain?(value)

  @doc "Whether the tenant marked store `name` secret."
  @spec secret?(String.t(), String.t()) :: boolean()
  def secret?(tenant, name), do: Host.impl().store_secret?(tenant, name)

  @doc "The mark `header_vars` puts on a variable written from a secret store."
  @spec secret_mark() :: String.t()
  def secret_mark, do: @secret_mark

  @doc """
  Removes the entries cache container `cache` keeps under the key it would
  make on this exchange, `inputs` (key placeholder to value) in place of
  what the exchange has. `target` is the step's `:cache_target`; `context`
  is the step's, whose view, tenant and store scope the host reads.
  Answers whether it removed any and the key as the step may show it
  (`"[secret]"` for a secret store's), `{:error, :store_no_cache}` for a
  target the host did not make, or `:unresolved` when the key does
  not resolve on this exchange. Takes `:cache` (the container's id) and
  `:dry_run?`, which answers whether an entry is there and removes none.
  """
  @spec invalidate(map(), term(), %{String.t() => String.t()}, keyword()) ::
          {:ok, %{deleted: boolean(), key: String.t()}} | :unresolved | {:error, error()}
  def invalidate(context, target, inputs, opts \\ []),
    do: Host.impl().store_invalidate(context, target, inputs, opts)
end
