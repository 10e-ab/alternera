defmodule AlterneraWeb.Plugs.CachedApiKeyAuth do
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

  The table itself is `Alternera.Accounts.ApiKeyCache`.

  ## A key bound to a tenant acts in that tenant

  Several resource policies (reverse sites, certificates) ask that the record's
  tenant is the actor's `current_tenant_id`. On the user row that is the tenant
  its owner last made their default in the browser, so a key bound to another
  of their tenants was refused in its own. The actor of a tenant-bound key
  therefore carries the key's tenant there, in memory only, as `LiveUserAuth`
  does for a tab's `?tenant_id=`. The policies still ask for the membership and
  the key's role. A key bound to no tenant keeps the user's default.

  ## While the database is away

  The key is checked against the copy in memory (`Proxy.SignInCopy`), with the
  installation's Database offline mode on. The cache is then neither read nor
  written: a subject from the copy carries its memberships, which an entry from
  before does not, and every role check would otherwise ask the database.

  `cache?: false` leaves the cache out always (the `:tenant_api` pipeline), and
  then the actor keeps its own default tenant.
  """

  @behaviour Plug

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.ApiKeyCache
  alias Alternera.Proxy.SignInCopy
  alias AshAuthentication.Strategy.ApiKey.Plug, as: ApiKeyPlug

  @impl true
  def init(opts) do
    inner_opts = ApiKeyPlug.init(opts)
    # Note: plug init/1 runs at compile time in router pipelines, so we cannot
    # read runtime config here. TTL is read in call/2 via persistent_term instead.
    %{inner_opts: inner_opts, cache?: Keyword.get(opts, :cache?, true)}
  end

  @impl true
  def call(conn, %{inner_opts: inner_opts, cache?: cache?}) do
    cond do
      SignInCopy.answers?() -> from_copy(conn, inner_opts, cache?)
      cache? -> cached(conn, inner_opts)
      true -> ApiKeyPlug.call(conn, inner_opts)
    end
  end

  defp from_copy(conn, inner_opts, key_tenant?) do
    with {:ok, api_key} <- extract_api_key(conn, inner_opts.header_prefix),
         {:ok, user} <- SignInCopy.api_user(api_key) do
      conn = conn |> Ash.PlugHelpers.set_actor(user) |> Plug.Conn.assign(inner_opts.assign, user)
      if key_tenant?, do: act_in_key_tenant(conn, inner_opts.assign), else: conn
    else
      :error -> inner_opts.on_error.(conn, :invalid_api_key)
    end
  end

  defp cached(conn, inner_opts) do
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
            conn = conn |> ApiKeyPlug.call(inner_opts) |> act_in_key_tenant(inner_opts.assign)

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

  # A JWT's or a session's actor carries no key and is left as it is.
  defp act_in_key_tenant(conn, assign) do
    actor = conn.assigns[assign]

    case ApiKey.from_actor(actor) do
      %{tenant_id: tenant_id} when is_binary(tenant_id) ->
        actor = %{actor | current_tenant_id: tenant_id}

        conn
        |> Ash.PlugHelpers.set_actor(actor)
        |> Plug.Conn.assign(assign, actor)

      _ ->
        conn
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
