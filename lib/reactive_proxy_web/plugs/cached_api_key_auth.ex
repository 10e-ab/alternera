defmodule ReactiveProxyWeb.Plugs.CachedApiKeyAuth do
  @moduledoc """
  Caching wrapper around `AshAuthentication.Strategy.ApiKey.Plug`.

  Caches successful API key authentications in ETS for a short TTL to avoid
  hitting the database on every MCP tool call. The MCP protocol makes many
  rapid requests (tool calls, SSE polling) and each one triggers a full
  api_keys + tenants query pair without caching.

  ## Only cache what the api key plug itself authenticated

  The api key strategy's `header_prefix` defaults to `"Bearer "` — the same
  prefix ordinary JWT bearer auth uses — so in the router's `:api` pipeline,
  where `:load_from_bearer` runs first, a JWT reaches this plug as an api key
  candidate. `ApiKeyPlug` never matches it (a JWT is not a key), but the
  `:current_user` assign is already populated from the verified JWT, so
  caching on the assign's presence alone stored *the JWT string* as if it were
  an API key. Every replay of that token within the TTL then hit the cache and
  set the actor directly, never re-running `AshAuthentication.Jwt.verify/2` —
  which kept revoked (password change, account disable) and plainly expired
  tokens authenticating for up to `api_key_cache_ttl_ms` (60s by default).

  Hence the caching condition is a transition: the assign must be *absent*
  before `ApiKeyPlug.call/2` and *present* after. `retrieve_from_bearer`
  assigns only on success, so a request carrying a real API key still has no
  assign when it arrives here and is cached as before.
  """

  @behaviour Plug

  alias AshAuthentication.Strategy.ApiKey.Plug, as: ApiKeyPlug
  alias ReactiveProxy.Accounts.ApiKey
  alias ReactiveProxy.Settings.Defaults

  @table :mcp_api_key_cache

  @impl true
  def init(opts) do
    inner_opts = ApiKeyPlug.init(opts)
    # Note: plug init/1 runs at compile time in router pipelines, so we cannot
    # read runtime config here. TTL is read in call/2 via persistent_term instead.
    %{inner_opts: inner_opts}
  end

  @impl true
  def call(conn, %{inner_opts: inner_opts}) do
    # persistent_term seeded by HttpProxyServer.init/1; falls back to Defaults in tests.
    ttl_ms =
      :persistent_term.get(
        {__MODULE__, :ttl_ms},
        Defaults.api_key_cache_ttl_ms()
      )

    ensure_table()

    case extract_api_key(conn, inner_opts.header_prefix) do
      {:ok, api_key} ->
        case cache_lookup(api_key, ttl_ms) do
          {:ok, subject} ->
            conn
            |> Ash.PlugHelpers.set_actor(subject)
            |> Plug.Conn.assign(inner_opts.assign, subject)

          :miss ->
            # Absent -> present is the only signal that ApiKeyPlug authenticated
            # this request itself; see the moduledoc. Caching on presence alone
            # cached JWTs as API keys and outlived their revocation.
            authenticated_before? = Map.has_key?(conn.assigns, inner_opts.assign)
            conn = ApiKeyPlug.call(conn, inner_opts)

            if not authenticated_before? and not conn.halted and
                 Map.has_key?(conn.assigns, inner_opts.assign) do
              cache_put(api_key, conn.assigns[inner_opts.assign])
            end

            conn
        end

      _ ->
        ApiKeyPlug.call(conn, inner_opts)
    end
  end

  defp ensure_table do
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
  end

  defp extract_api_key(conn, prefix) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      [header_value | _] ->
        if String.starts_with?(header_value, prefix) do
          {:ok, String.replace_prefix(header_value, prefix, "")}
        else
          :error
        end

      _ ->
        :error
    end
  end

  defp cache_lookup(api_key, ttl_ms) do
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

  def invalidate_user(user_id) do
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

  defp cache_put(api_key, subject) do
    ensure_table()
    :ets.insert(@table, {cache_key(api_key), subject, System.monotonic_time(:millisecond)})
  rescue
    ArgumentError -> :ok
  end

  @doc """
  An `on_error` callback that does nothing, allowing the next plug to try.
  Used in pipelines that fall back from an API key to a session or bearer token.
  """
  def passthrough_on_error(conn, _error), do: conn
end
