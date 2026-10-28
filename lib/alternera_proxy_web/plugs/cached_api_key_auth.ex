defmodule AlterneraProxyWeb.Plugs.CachedApiKeyAuth do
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

  The table itself is `AlterneraProxy.Accounts.ApiKeyCache`.
  """

  @behaviour Plug

  alias AlterneraProxy.Accounts.ApiKeyCache
  alias AshAuthentication.Strategy.ApiKey.Plug, as: ApiKeyPlug

  @impl true
  def init(opts) do
    inner_opts = ApiKeyPlug.init(opts)
    # Note: plug init/1 runs at compile time in router pipelines, so we cannot
    # read runtime config here. TTL is read in call/2 via persistent_term instead.
    %{inner_opts: inner_opts}
  end

  @impl true
  def call(conn, %{inner_opts: inner_opts}) do
    ttl_ms = ApiKeyCache.ttl_ms()
    ApiKeyCache.ensure_table()

    case extract_api_key(conn, inner_opts.header_prefix) do
      {:ok, api_key} ->
        case ApiKeyCache.lookup(api_key, ttl_ms) do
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
              ApiKeyCache.put(api_key, conn.assigns[inner_opts.assign])
            end

            conn
        end

      _ ->
        ApiKeyPlug.call(conn, inner_opts)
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

  @doc """
  An `on_error` callback that does nothing, allowing the next plug to try.
  Used in pipelines that fall back from an API key to a session or bearer token.
  """
  def passthrough_on_error(conn, _error), do: conn
end
