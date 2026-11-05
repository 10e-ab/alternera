defmodule AlterneraProxy.Proxy.AccessToken do
  @moduledoc """
  The access tokens of a tenant's token endpoint (OAuth 2.0 client
  credentials, RFC 6749 §4.4): minting them (`issue/2`, for
  `AlterneraProxyWeb.TokenController`) and signing a caller in at a reverse
  site with one (`check/3`, the `tenant_token` method of
  `Proxy.ReverseSignIn`).

  ## Minting

  The client is a proxy user: `client_id` is the user's id and the client
  secret is one of its API keys (`Proxy.ApiKeySignIn.resolve_client/2`:
  known, active, not expired, its user active, the tenant enabled). The
  token names one reverse site of the tenant as its audience, picked by the
  request's `resource` (RFC 8707: a URL whose host is one of the site's
  hostnames), or, without one, the only site the client may get a token
  for. A site qualifies when it is served, accepts `tenant_token` among its
  sign-in methods and is one the user may sign in at; anything else is
  `invalid_target`. The `scope` asked for must be within the user's
  `token_scopes` (`invalid_scope` otherwise); none asked for grants them
  all.

  The token is a JWT signed with the tenant's caller key
  (`CallerAssertion.sign/3`) under the header `typ` `at+jwt` (RFC 9068),
  with `iss` the tenant's issuer (`CallerAssertion.issuer/1`), `sub` and
  `client_id` the user's id, `aud` the site's origin (`https://host`),
  `scope` when any is granted, `iat`, `nbf`, `exp` (the tenant's
  `access_token_lifetime_s` later), a random `jti`, and `alternera_key_id`,
  the API key it was minted with.

  ## Signing in

  A bearer token counts as presented when it is shaped as a JWT and its
  `iss` is the tenant's issuer; any other goes to the other methods. It
  signs in when its `typ` is `at+jwt` (so a caller assertion, which shares
  issuer and key, is refused), it is ES256 and verifies with a key of the
  tenant's key set (`CallerAssertion.key_set/1`), `exp` and `nbf` hold
  (`JwtSignIn.check_time/1`), an `aud` names this site (its host resolves
  to the site through `SiteCache.match/1`), and its key still signs in at
  the site (`ApiKeySignIn.key_by_id/3`) as the user `sub` names. Revoking
  the key, turning the user off or taking the site from its list stops the
  token within `client_api_key_cache_ttl_ms`, as it stops the key. The
  scopes are the token's that the user still holds.

  Both need the `client_auth` licence: without it the endpoint refuses and
  a presented token does not sign in.
  """

  require Logger

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.ApiKeySignIn
  alias AlterneraProxy.Proxy.CallerAssertion
  alias AlterneraProxy.Proxy.CallerNetworks
  alias AlterneraProxy.Proxy.JwtSignIn
  alias AlterneraProxy.Proxy.SiteCache

  @typ "at+jwt"
  @algorithm "ES256"

  @typedoc "An RFC 6749 §5.2 error code and its description."
  @type refusal :: {:error, String.t(), String.t()}

  @typedoc "What a request signed in with a token carries, merged into `auth_info`."
  @type identity :: %{
          method: :tenant_token,
          proxy_user_id: String.t(),
          display_name: String.t(),
          tenant_id: String.t(),
          api_key_id: String.t(),
          scopes: [String.t()]
        }

  @doc "The header `typ` of an access token."
  @spec typ() :: String.t()
  def typ, do: @typ

  @doc "The token endpoint's URL for tenant `tenant_id`."
  @spec endpoint_url(String.t()) :: String.t()
  def endpoint_url(tenant_id),
    do: AlterneraProxy.EndpointConfig.url(["oauth", tenant_id, "token"])

  @doc """
  Mints a token for the client credentials in `params` (`client_id`,
  `client_secret`, `scope`, `resource`, all strings or nil) at tenant
  `tenant_id`, asked from the client address `client_ip`. Answers
  `{:ok, %{access_token, expires_in, scope}}` or an RFC 6749 error;
  `access_denied` when the client authenticated from an address outside its
  proxy user's allowed networks (`Proxy.CallerNetworks`).
  """
  @spec issue(String.t(), map(), :inet.ip_address() | String.t() | nil) ::
          {:ok, %{access_token: String.t(), expires_in: pos_integer(), scope: String.t() | nil}}
          | refusal()
  def issue(tenant_id, params, client_ip \\ nil) do
    with :ok <- licensed(),
         {:ok, client} <- client(tenant_id, params),
         :ok <- uses_keys(client),
         :ok <- within_networks(client, client_ip),
         {:ok, scopes} <- granted_scopes(client, params["scope"]),
         {:ok, audience} <- audience(client, tenant_id, params["resource"]),
         {:ok, lifetime_s} <- lifetime(tenant_id),
         {:ok, token} <- sign(tenant_id, client, audience, scopes, lifetime_s) do
      {:ok, %{access_token: token, expires_in: lifetime_s, scope: scope_value(scopes)}}
    end
  end

  defp licensed do
    if Licensing.feature_enabled?(:client_auth),
      do: :ok,
      else: {:error, "unauthorized_client", "the token endpoint needs the client auth licence"}
  end

  defp client(_tenant_id, %{"client_id" => id, "client_secret" => secret})
       when not is_binary(id) or not is_binary(secret) or id == "" or secret == "",
       do: {:error, "invalid_client", "client_id and client_secret are required"}

  defp client(tenant_id, %{"client_id" => id, "client_secret" => secret}) do
    case ApiKeySignIn.resolve_client(secret, tenant_id) do
      {:ok, %{proxy_user_id: ^id} = client} -> {:ok, client}
      {:ok, _other} -> {:error, "invalid_client", "client authentication failed"}
      {:error, _detail} -> {:error, "invalid_client", "client authentication failed"}
      {:unavailable, _detail} -> {:error, "server_error", "the client could not be checked"}
    end
  end

  defp client(_tenant_id, _params),
    do: {:error, "invalid_client", "client_id and client_secret are required"}

  # A token is minted from an API key, so a client whose proxy user does not
  # sign in with keys (`Accounts.SignInMethods`) gets none.
  defp uses_keys(client) do
    case CallerNetworks.methods(client.proxy_user_id) do
      {:ok, methods, _match} ->
        if :api_key in methods,
          do: :ok,
          else: {:error, "unauthorized_client", "this client does not sign in with API keys"}

      {:unavailable, _detail} ->
        {:error, "server_error", "the client could not be checked"}
    end
  end

  # A token is a credential of its own, so a client outside its networks
  # gets none; the token is checked again where it is used, since a token
  # carried elsewhere would otherwise get round the restriction.
  defp within_networks(client, client_ip) do
    case CallerNetworks.check(client.proxy_user_id, client_ip) do
      :ok -> :ok
      {:error, detail} -> {:error, "access_denied", detail}
      {:unavailable, _detail} -> {:error, "server_error", "the client could not be checked"}
    end
  end

  defp granted_scopes(client, requested) when requested in [nil, ""],
    do: {:ok, client.token_scopes}

  defp granted_scopes(client, requested) when is_binary(requested) do
    asked = requested |> String.split(" ", trim: true) |> Enum.uniq()

    case Enum.reject(asked, &(&1 in client.token_scopes)) do
      [] ->
        {:ok, asked}

      unknown ->
        {:error, "invalid_scope", "not granted to this client: #{Enum.join(unknown, " ")}"}
    end
  end

  defp granted_scopes(_client, _requested),
    do: {:error, "invalid_request", "scope must be a string"}

  # The site's origin the token is for: the one `resource` names, or the
  # only site the client may get a token for.
  defp audience(client, tenant_id, resource) when resource in [nil, ""] do
    tenant_id
    |> SiteCache.exact_hosts()
    |> Enum.filter(fn {_host, entry} -> target?(entry, client) end)
    |> Enum.uniq_by(fn {_host, entry} -> entry.site_id end)
    |> case do
      [{host, _entry}] ->
        {:ok, "https://" <> host}

      [] ->
        {:error, "invalid_target", "no site accepts this tenant's tokens for this client"}

      _several ->
        {:error, "invalid_target",
         "several sites accept this client's tokens: name one with resource"}
    end
  end

  defp audience(client, tenant_id, resource) when is_binary(resource) do
    with {:ok, origin, host} <- origin(resource) do
      case SiteCache.match(host) do
        {:ok, %{tenant_id: ^tenant_id} = entry} ->
          if target?(entry, client),
            do: {:ok, origin},
            else: {:error, "invalid_target", "the site does not accept this client's tokens"}

        _other ->
          {:error, "invalid_target", "resource names no site of this tenant"}
      end
    end
  end

  defp audience(_client, _tenant_id, _resource),
    do: {:error, "invalid_target", "name one resource"}

  defp target?(entry, client) do
    :tenant_token in (entry[:sign_in_methods] || []) and entry[:sign_in] != :open and
      (client.all_reverse_sites or entry.site_id in client.reverse_site_ids)
  end

  # RFC 8707 §2: an absolute URI without a fragment. The audience is its
  # origin, so a path the client adds does not make another audience.
  defp origin(resource) do
    case URI.parse(resource) do
      %URI{scheme: scheme, host: host, fragment: nil} = uri
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        host = String.downcase(host)
        {:ok, "#{scheme}://#{host}#{port_part(uri)}", host}

      _other ->
        {:error, "invalid_target", "resource must be an http or https URL without a fragment"}
    end
  end

  defp port_part(%URI{scheme: "https", port: 443}), do: ""
  defp port_part(%URI{scheme: "http", port: 80}), do: ""
  defp port_part(%URI{port: port}) when is_integer(port), do: ":#{port}"
  defp port_part(_uri), do: ""

  defp lifetime(tenant_id) do
    case Ash.get(Tenant, tenant_id, authorize?: false, not_found_error?: false) do
      {:ok, %Tenant{access_token_lifetime_s: lifetime_s}} ->
        {:ok, lifetime_s}

      {:ok, nil} ->
        {:error, "invalid_client", "client authentication failed"}

      {:error, error} ->
        Logger.error("[AccessToken] could not read tenant #{tenant_id}: #{inspect(error)}")
        {:error, "server_error", "the token could not be issued"}
    end
  end

  defp sign(tenant_id, client, audience, scopes, lifetime_s) do
    now = System.system_time(:second)

    claims =
      %{
        "iss" => CallerAssertion.issuer(tenant_id),
        "sub" => client.proxy_user_id,
        "client_id" => client.proxy_user_id,
        "aud" => audience,
        "iat" => now,
        "nbf" => now,
        "exp" => now + lifetime_s,
        "jti" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
        "alternera_key_id" => client.key_id
      }
      |> put_scope(scopes)

    case CallerAssertion.sign(tenant_id, claims, @typ) do
      {:ok, token} ->
        {:ok, token}

      {:error, detail} ->
        Logger.error("[AccessToken] could not sign a token for tenant #{tenant_id}: #{detail}")
        {:error, "server_error", "the token could not be issued"}
    end
  end

  defp put_scope(claims, []), do: claims
  defp put_scope(claims, scopes), do: Map.put(claims, "scope", Enum.join(scopes, " "))

  defp scope_value([]), do: nil
  defp scope_value(scopes), do: Enum.join(scopes, " ")

  # ── signing in ─────────────────────────────────────────────────────

  @doc """
  The answer for the bearer `token` at `reverse` (`site_id`) of tenant
  `tenant_id`: `:absent` when it is no JWT of the tenant's issuer,
  `{:ok, identity}`, `{:error, detail}` when it does not sign in, or
  `{:unavailable, detail}` when the proxy could not check it (the licence
  has lapsed, the tenant's key set or the token's key could not be read).
  """
  @spec check(map(), String.t() | nil, String.t()) ::
          :absent | {:ok, identity()} | {:error, String.t()} | {:unavailable, String.t()}
  def check(_reverse, nil, _tenant_id), do: :absent

  def check(reverse, token, tenant_id) do
    with {:ok, header, claims} <- JwtSignIn.peek(token),
         true <- claims["iss"] == CallerAssertion.issuer(tenant_id) || :absent do
      case verify(reverse, header, token, tenant_id) do
        {:ok, identity} -> {:ok, identity}
        {:error, detail} -> {:error, "tenant token: #{detail}"}
        {:unavailable, detail} -> {:unavailable, "tenant token: #{detail}"}
      end
    end
  end

  defp verify(reverse, header, token, tenant_id) do
    with :ok <- check_licensed(),
         :ok <- check_typ(header["typ"]),
         :ok <- check_alg(header["alg"]),
         {:ok, claims} <- verify_signature(tenant_id, header["kid"], token),
         :ok <- JwtSignIn.check_time(claims),
         :ok <- check_audience(claims["aud"], reverse.site_id),
         {:ok, client} <- check_key(claims, reverse.site_id, tenant_id) do
      {:ok,
       %{
         method: :tenant_token,
         proxy_user_id: client.proxy_user_id,
         display_name: client.display_name,
         tenant_id: client.tenant_id,
         api_key_id: client.key_id,
         scopes: Enum.filter(JwtSignIn.scopes(claims["scope"]), &(&1 in client.token_scopes))
       }}
    end
  end

  defp check_licensed do
    if Licensing.feature_enabled?(:client_auth),
      do: :ok,
      else: {:unavailable, "needs the client auth licence"}
  end

  defp check_typ(typ) when is_binary(typ) do
    if String.downcase(typ) in [@typ, "application/" <> @typ],
      do: :ok,
      else: {:error, "typ #{inspect(typ)} is not an access token"}
  end

  defp check_typ(typ), do: {:error, "typ #{inspect(typ)} is not an access token"}

  defp check_alg(@algorithm), do: :ok
  defp check_alg(alg), do: {:error, "algorithm #{inspect(alg)} is not accepted"}

  defp verify_signature(_tenant_id, kid, _token) when not is_binary(kid),
    do: {:error, "no kid"}

  defp verify_signature(tenant_id, kid, token) do
    with {:ok, %{"keys" => keys}} <- tenant_key_set(tenant_id),
         %{} = key <- Enum.find(keys, &(&1["kid"] == kid)) || {:error, "no key #{kid}"} do
      case JOSE.JWT.verify_strict(JOSE.JWK.from_map(key), [@algorithm], token) do
        {true, %JOSE.JWT{fields: claims}, _jws} -> {:ok, claims}
        _ -> {:error, "the signature does not verify"}
      end
    end
  rescue
    error ->
      Logger.warning(
        "[AccessToken] verifying with key #{inspect(kid)} raised: " <> Exception.message(error)
      )

      {:error, "the signature does not verify"}
  end

  # The tenant's key set; one that cannot be read (`CallerAssertion.key_set/1`
  # logs why) is the proxy's failure, not the caller's.
  defp tenant_key_set(tenant_id) do
    case CallerAssertion.key_set(tenant_id) do
      {:ok, key_set} -> {:ok, key_set}
      {:error, _detail} -> {:unavailable, "the tenant's key set could not be read"}
    end
  end

  defp check_audience(aud, site_id) do
    if aud |> List.wrap() |> Enum.any?(&names_site?(&1, site_id)),
      do: :ok,
      else: {:error, "aud names another site"}
  end

  defp names_site?(aud, site_id) when is_binary(aud) do
    case URI.parse(aud) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        match?({:ok, %{site_id: ^site_id}}, SiteCache.match(host))

      _other ->
        false
    end
  end

  defp names_site?(_aud, _site_id), do: false

  defp check_key(%{"alternera_key_id" => key_id, "sub" => sub}, site_id, tenant_id)
       when is_binary(key_id) and is_binary(sub) do
    case ApiKeySignIn.key_by_id(key_id, site_id, tenant_id) do
      {:ok, %{proxy_user_id: ^sub} = client} -> {:ok, client}
      {:ok, _other} -> {:error, "key #{key_id} is another proxy user's"}
      {:error, detail} -> {:error, detail}
      {:unavailable, detail} -> {:unavailable, detail}
    end
  end

  defp check_key(_claims, _site_id, _tenant_id), do: {:error, "no sub or alternera_key_id"}
end
