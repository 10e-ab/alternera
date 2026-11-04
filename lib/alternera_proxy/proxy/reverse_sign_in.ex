defmodule AlterneraProxy.Proxy.ReverseSignIn do
  @moduledoc """
  Signs a request in at a reverse site by the site's policy (`sign_in`) and
  the methods it accepts (`sign_in_methods`): an API key
  (`Proxy.ApiKeySignIn`), a JWT from a trusted issuer (`Proxy.JwtSignIn`),
  an access token from the tenant's own token endpoint
  (`Proxy.AccessToken`), or the client certificate of the TLS connection
  (`ProxyClientCertStore.match_at_reverse_site/2`). Both codecs ask it once
  per request, before pipelines, mocks or the upstream see the request:
  `H1PoolForwarder` (and so a WebSocket upgrade) and `H2HolderCodec` per
  stream. A connection carries requests of different callers (a load
  balancer in front, HTTP/2 streams), so the answer is per request, never
  per connection; a client certificate is the connection's, and so the same
  for each of its requests.

  Each accepted method looks for its credential. A method finds none
  (`:absent`), one that signs in, or one that does not:

  | policy | none presented | one signs in | one does not |
  |---|---|---|---|
  | `:open` | goes on | goes on, untouched | goes on, untouched |
  | `:optional` | goes on, anonymous | signed in, credential removed | 401 |
  | `:required` | 401 | signed in, credential removed | 401 |

  The credential that signed in is removed, except a trusted issuer's token
  at a site with `pass_token_upstream`, which goes on for an upstream that
  checks it itself; the tenant's own tokens always go. A client
  certificate belongs to the connection and has nothing to remove.

  A credential that is presented and fails is refused, never taken for
  anonymous, whatever else the request presents. Two that sign in as
  different callers are refused as well. A credential of a method the site
  does not accept is not looked at.

  A refusal says whose failure it is. `{:failed, detail}`: the request
  presented a credential that does not sign in (an unknown or revoked key, a
  bad signature, an expired token, a certificate of no proxy user), what a
  caller guessing keys produces; the codecs count it against the client
  address in `Proxy.AuthRateLimiter`, as the forward door counts a wrong
  password, and refuse an address that is blocked with 429 before they ask
  this module. `{:refuse, detail}`: nothing was presented where the site
  requires it, two credentials name different callers, or the proxy could
  not check what was presented (a lookup failed, an issuer's key set
  cannot be fetched, the licence the tenant's tokens need has lapsed:
  `{:unavailable, detail}` from the method), none of which counts. Both
  are answered 401.

  The stored policy applies with or without the `client_auth` licence: a
  lapse must not open a protected API. The licence gates writing a policy,
  not obeying one.
  """

  alias AlterneraProxy.Accounts.ProxyUserApiKey
  alias AlterneraProxy.Plugin.Variables
  alias AlterneraProxy.Proxy.AccessToken
  alias AlterneraProxy.Proxy.ApiKeySignIn
  alias AlterneraProxy.Proxy.JwtSignIn
  alias AlterneraProxy.SSL.ProxyClientCertStore

  @methods [:api_key, :jwt, :tenant_token, :client_certificate]

  @typedoc """
  * `:open` — the site does not sign callers in; nothing changes.
  * `:anonymous` — an `:optional` site and no credential; nothing changes.
  * `{:signed_in, identity, headers}` — merge `identity` into `auth_info` and
    remove `headers` (lower case) from the request.
  * `{:failed, detail}` — a credential was presented and did not sign in:
    count it against the address, and answer 401 with `www_authenticate/1`;
    `detail` is for the log.
  * `{:refuse, detail}` — answer 401 with `www_authenticate/1`, counting
    nothing.
  """
  @type result ::
          :open
          | :anonymous
          | {:signed_in, map(), [String.t()]}
          | {:failed, String.t()}
          | {:refuse, String.t()}

  @doc """
  Whether the reverse site `reverse` signs callers in (`:optional` or
  `:required`): where a blocked address is refused before `check/3`.
  """
  @spec signs_in?(map() | nil) :: boolean()
  def signs_in?(nil), do: false
  def signs_in?(reverse), do: Map.get(reverse, :sign_in, :open) in [:optional, :required]

  @doc "The sign-in methods a site may accept."
  @spec methods() :: [atom()]
  def methods, do: @methods

  @doc """
  The sign-in answer for a request with `headers` (lower-case names) at the
  reverse site `reverse` (the codec's `reverse` context: `site_id`,
  `sign_in`, `sign_in_methods`, `api_key_header`, `trusted_issuer_ids`,
  `pass_token_upstream`, `client_certificate_der`), of tenant `tenant_id`. A
  request that is not on a reverse site (`reverse` nil) is `:open`.
  """
  @spec check(map() | nil, [{String.t(), String.t()}], String.t() | nil) :: result()
  def check(nil, _headers, _tenant_id), do: :open

  def check(reverse, headers, tenant_id) do
    case Map.get(reverse, :sign_in, :open) do
      :open -> :open
      policy when policy in [:optional, :required] -> decide(policy, reverse, headers, tenant_id)
    end
  end

  defp decide(policy, reverse, headers, tenant_id) do
    results = Enum.map(accepted(reverse), &attempt(&1, reverse, headers, tenant_id))

    case failure(results) do
      nil -> settle(policy, reverse, for({:ok, identity, drop} <- results, do: {identity, drop}))
      refusal -> refusal
    end
  end

  # A credential that failed is the caller's failure, whatever else could not
  # be checked; a check that could not run alone is the proxy's.
  defp failure(results) do
    errors = for {:error, detail} <- results, do: detail
    unavailable = for {:unavailable, detail} <- results, do: detail

    cond do
      errors != [] -> {:failed, Enum.join(errors ++ unavailable, "; ")}
      unavailable != [] -> {:refuse, Enum.join(unavailable, "; ")}
      true -> nil
    end
  end

  defp settle(policy, reverse, signed_in) do
    cond do
      signed_in == [] and policy == :optional ->
        :anonymous

      signed_in == [] ->
        {:refuse,
         "no credential (accepted: #{Enum.map_join(accepted(reverse), ", ", &Atom.to_string/1)})"}

      signed_in |> Enum.map(&caller(elem(&1, 0))) |> Enum.uniq() |> length() > 1 ->
        {:refuse, "credentials of different callers"}

      true ->
        [{identity, _} | _] = signed_in
        {:signed_in, identity, signed_in |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq()}
    end
  end

  defp caller(identity), do: caller_key(identity, nil)

  @doc """
  The key of the caller `auth_info` names, the client address `client_ip`
  for one that did not sign in: `Plugin.Variables.caller_key/2`, the same a
  template reads as `${caller.key}`.
  """
  @spec caller_key(map() | nil, String.t() | tuple() | nil) :: String.t() | nil
  defdelegate caller_key(auth_info, client_ip), to: Variables

  defp accepted(reverse) do
    reverse
    |> Map.get(:sign_in_methods, [:api_key])
    |> Enum.filter(&(&1 in @methods))
  end

  defp attempt(:api_key, reverse, headers, tenant_id) do
    case ApiKeySignIn.attempt(reverse, headers, tenant_id) do
      {:ok, identity, header} -> {:ok, identity, [header]}
      other -> other
    end
  end

  defp attempt(:jwt, reverse, headers, tenant_id) do
    case JwtSignIn.check(reverse, bearer(headers), tenant_id) do
      {:ok, identity} -> {:ok, identity, token_drop(reverse)}
      other -> other
    end
  end

  defp attempt(:tenant_token, reverse, headers, tenant_id) do
    case AccessToken.check(reverse, bearer(headers), tenant_id) do
      {:ok, identity} -> {:ok, identity, ["authorization"]}
      other -> other
    end
  end

  defp attempt(:client_certificate, reverse, _headers, tenant_id) do
    case Map.get(reverse, :client_certificate_der) do
      der when is_binary(der) -> certificate(der, reverse.site_id, tenant_id)
      _ -> :absent
    end
  end

  # A site that passes tokens on keeps the header for the upstream, which
  # checks the same token itself; otherwise it goes, as an API key does.
  defp token_drop(%{pass_token_upstream: true}), do: []
  defp token_drop(_reverse), do: ["authorization"]

  defp certificate(der, site_id, tenant_id) do
    case ProxyClientCertStore.match_at_reverse_site(der, site_id) do
      {:ok, %{tenant_id: ^tenant_id} = entry} ->
        {:ok,
         %{
           method: :client_certificate,
           proxy_user_id: entry.proxy_user_id,
           display_name: entry.display_name,
           tenant_id: entry.tenant_id
         }, []}

      {:ok, _other_tenant} ->
        {:error, "client certificate is another tenant's"}

      {:error, reason} ->
        {:error, "client certificate: #{reason}"}
    end
  end

  # The bearer token of Authorization that is not an API key.
  defp bearer(headers) do
    with {_name, value} when is_binary(value) <- List.keyfind(headers, "authorization", 0),
         token when is_binary(token) <- ApiKeySignIn.bearer_token(String.trim(value)),
         false <- String.starts_with?(token, ProxyUserApiKey.key_prefix()) do
      token
    else
      _ -> nil
    end
  end

  @doc """
  The `WWW-Authenticate` value of a 401 at `reverse`: one challenge per
  accepted method, `Bearer` for a key in Authorization and for a JWT.
  """
  @spec www_authenticate(map() | nil) :: String.t()
  def www_authenticate(nil), do: ~s(Bearer realm="api")

  def www_authenticate(reverse) do
    reverse
    |> accepted()
    |> Enum.map(fn
      :api_key ->
        case Map.get(reverse, :api_key_header) do
          nil -> ~s(Bearer realm="api")
          header -> ~s(ApiKey realm="api", header="#{header}")
        end

      method when method in [:jwt, :tenant_token] ->
        ~s(Bearer realm="api")

      :client_certificate ->
        ~s(ClientCertificate realm="api")
    end)
    |> Enum.uniq()
    |> case do
      [] -> ~s(Bearer realm="api")
      challenges -> Enum.join(challenges, ", ")
    end
  end

  @doc """
  `headers` without the credentials the request presents to the site's
  accepted methods: what a refused request is recorded with, so a key or
  token that did not sign in, perhaps one character off a real one, is never
  stored.
  """
  @spec strip_credentials(map() | nil, [{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def strip_credentials(nil, headers), do: headers

  def strip_credentials(reverse, headers) do
    methods = accepted(reverse)

    headers =
      if :api_key in methods and ApiKeySignIn.presents_key?(reverse, headers),
        do: List.keydelete(headers, ApiKeySignIn.key_header(reverse), 0),
        else: headers

    if (:jwt in methods or :tenant_token in methods) and jwt_shaped?(bearer(headers)),
      do: List.keydelete(headers, "authorization", 0),
      else: headers
  end

  defp jwt_shaped?(token) when is_binary(token), do: length(String.split(token, ".")) == 3
  defp jwt_shaped?(_token), do: false
end
