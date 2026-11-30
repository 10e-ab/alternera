defmodule AlterneraProxy.Accounts.ApiKeyCache do
  @moduledoc """
  The cache of successful API key authentications that
  `AlterneraProxyWeb.Plugs.CachedApiKeyAuth` reads before it asks the
  database: an ETS table of the authenticated subject by a hash of the key,
  each entry good for `api_key_cache_ttl_ms`.

  The plug decides what is cached (see its moduledoc); this module holds the
  table, so the core can drop a user's entries when their keys change
  (`Accounts.Changes.InvalidateApiKeyCache`) without reaching into the web
  layer.
  """

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Settings.Defaults

  @table :mcp_api_key_cache

  @doc """
  How long an entry is good for, in milliseconds: the value
  `AlterneraProxy.Proxy.HttpProxyServer` seeds at boot, or
  `Defaults.api_key_cache_ttl_ms/0` before it has (in tests).
  """
  @spec ttl_ms() :: non_neg_integer()
  def ttl_ms, do: :persistent_term.get({__MODULE__, :ttl_ms}, Defaults.api_key_cache_ttl_ms())

  @doc "Creates the table if no process has yet."
  @spec ensure_table() :: :ok
  def ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end

    :ok
  end

  @doc """
  The subject cached for `api_key`, or `:miss` when there is none, it is
  older than `ttl_ms`, or the key itself has expired since.
  """
  @spec lookup(String.t(), non_neg_integer()) :: {:ok, term()} | :miss
  def lookup(api_key, ttl_ms) do
    # Guard against the ETS table being destroyed between ensure_table() and
    # this lookup. This race occurs in test environments where async tests
    # share the lazily-created table: if the owner process exits, the table
    # disappears. We check existence explicitly rather than rescuing a broad
    # ArgumentError which could mask unrelated bugs.
    key = cache_key(api_key)

    if :ets.whereis(@table) == :undefined do
      :miss
    else
      case :ets.lookup(@table, key) do
        [{^key, subject, inserted_at}] ->
          if System.monotonic_time(:millisecond) - inserted_at < ttl_ms and
               not key_expired?(subject) do
            {:ok, subject}
          else
            :ets.delete(@table, key)
            :miss
          end

        [] ->
          :miss
      end
    end
  end

  @doc "Caches `subject` as the authentication of `api_key`."
  @spec put(String.t(), term()) :: true | :ok
  def put(api_key, subject) do
    ensure_table()
    :ets.insert(@table, {cache_key(api_key), subject, System.monotonic_time(:millisecond)})
  rescue
    ArgumentError -> :ok
  end

  @doc """
  The cache's key for `api_key`: a SHA-256 of it. The table is public and
  named, so it never holds a key as written.
  """
  @spec cache_key(String.t()) :: binary()
  def cache_key(api_key), do: :crypto.hash(:sha256, api_key)

  # A cached authentication outlived its key's own expiry by up to the TTL.
  defp key_expired?(subject) do
    case ApiKey.from_actor(subject) do
      %{expires_at: %DateTime{} = expires_at} ->
        DateTime.compare(expires_at, DateTime.utc_now()) != :gt

      _ ->
        false
    end
  end

  @doc """
  Drops cached authentications belonging to a user.

  Entries are keyed by a hash of the API key (`cache_key/1`), and the database
  holds a different hash of it, so a revoked key cannot be located by key. The cached value
  is the authenticated subject, so we clear by that subject's id instead: every
  key belonging to the user is dropped and re-verified against the database on
  the next call.

  Without this, deleting or regenerating an API key left it working for the rest
  of `api_key_cache_ttl_ms` (60s by default). Entries were only ever removed by
  a lookup finding them expired.
  """
  @spec invalidate_user(String.t() | nil) :: :ok
  def invalidate_user(nil), do: :ok

  # The cache is one table per node. Clearing only this node's left a deleted
  # key, or a disabled user's, authenticating on every other clustered node
  # for the rest of the TTL, so the other nodes are told too: a cast, since
  # the change that revoked the key does not wait on them, and a node that
  # misses it is bounded by the TTL as before. Every connected node is told
  # (`Node.list/0`): the nodes that run the proxy are known only to
  # boundaries this module may not reference, so a visible node that is not
  # one (a debug shell started with `--name`) logs an undefined-function
  # error for the cast and nothing else happens there.
  def invalidate_user(user_id) do
    :erpc.multicast(Node.list(), __MODULE__, :invalidate_local, [user_id])
    invalidate_local(user_id)
  end

  @doc "Drops this node's cached authentications of a user; see `invalidate_user/1`."
  @spec invalidate_local(String.t()) :: :ok
  def invalidate_local(user_id) do
    if :ets.whereis(@table) != :undefined do
      # A match spec cannot reach inside the subject struct, so scan. This runs
      # only on API key mutations, which are rare, and the table holds one entry
      # per active key.
      @table
      |> :ets.tab2list()
      |> Enum.each(fn
        {key, %{id: ^user_id}, _inserted_at} -> :ets.delete(@table, key)
        _ -> :ok
      end)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end
end
