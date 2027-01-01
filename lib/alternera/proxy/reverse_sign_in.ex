defmodule Alternera.Proxy.ReverseSignIn do
  @moduledoc """
  Signs a request in at a reverse site by the site's policy (`sign_in`) and
  the methods it accepts (`sign_in_methods`): an API key
  (`Proxy.ApiKeySignIn`), a client ID and secret the client has from another
  platform (`:client_secret`, `ApiKeySignIn.attempt_pair/3`), a JWT from a trusted issuer (`Proxy.JwtSignIn`),
  an access token from the tenant's own token endpoint
  (`Proxy.AccessToken`), or the client certificate of the TLS connection
  (`ProxyClientCertStore.match_at_reverse_site/2`). Both codecs ask it once
  per request, before pipelines, mocks or the upstream see the request:
  `H1PoolForwarder` (and so a WebSocket upgrade) and `H2HolderCodec` per
  stream. A connection carries requests of different clients (a load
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
  checks it itself, and a client ID and secret at a site with
  `upstream_checks_client_secret`; the tenant's own tokens always go. A client
  certificate belongs to the connection and has nothing to remove.

  A credential that is presented and fails is refused, never taken for
  anonymous, whatever else the request presents. The one exception is a
  client ID and secret no client has, at a site with
  `upstream_checks_client_secret`: under `:optional` it is passed on,
  since the upstream knows clients this proxy does not. The request goes on
  signed in as no one, and is known to carry a credential. Two that sign in as
  different clients are refused as well. A credential of a method the site
  does not accept is not looked at.

  The site says what it accepts; the client says what it signs in with
  (`auth_methods`, `Accounts.SignInMethods`). A credential whose method the
  user does not have fails like a revoked one, and under `auth_match: :all`
  every method a reverse site checks must be proved for the same user, or
  the request is refused without counting. The client address signs in
  only a request that carries no `Authorization` and no key header.

  A refusal says whose failure it is. `{:failed, detail}`: the request
  presented a credential that does not sign in (an unknown or revoked key, a
  bad signature, an expired token, a certificate of no client), what a
  client guessing keys produces; the codecs count it against the client
  address in the site's bucket of `Proxy.AuthRateLimiter`
  (`AuthRateLimiter.site_key/2`), as the forward door counts a wrong
  password, and answer a request from an address that is blocked through
  `check_blocked/3`: 429 unless its credential signs in. `{:refuse, detail}`: nothing was presented where the site
  requires it, two credentials name different clients, or the proxy could
  not check what was presented (a lookup failed, an issuer's key set
  cannot be fetched: `{:unavailable, detail}` from the method), none of
  which counts. Both are answered 401.
  """

  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Accounts.SignInMethods
  alias Alternera.Plugin.Variables
  alias Alternera.Proxy.AccessToken
  alias Alternera.Proxy.ApiKeySignIn
  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.ClientNetworks
  alias Alternera.Proxy.JwtSignIn
  alias Alternera.Proxy.ReverseHeaders
  alias Alternera.Proxy.SignInCopy
  alias Alternera.SSL.ProxyClientCertStore

  @methods [:api_key, :client_secret, :jwt, :tenant_token, :client_certificate, :client_address]

  @typedoc """
  * `:open` — the site does not sign clients in; nothing changes.
  * `:anonymous` — an `:optional` site and no credential; nothing changes.
  * `{:passed_on, identity, []}` — an `:optional` site and a client ID and secret only the
    upstream may know: merge `identity` into `auth_info`, and go on unsigned.
  * `{:signed_in, identity, headers}` — merge `identity` into `auth_info` and
    remove `headers` (lower case) from the request.
  * `{:failed, detail}` — a credential was presented and did not sign in:
    count it against the address, and answer 401 with `www_authenticate/1`;
    `detail` is for the log.
  * `{:forbidden, detail}` — the client signed in from an address outside
    its client's allowed networks: answer 403, counting nothing.
  * `{:refuse, detail}` — answer 401 with `www_authenticate/1`, counting
    nothing.
  """
  @type result ::
          :open
          | :anonymous
          | {:passed_on, map(), []}
          | {:signed_in, map(), [String.t()]}
          | {:failed, String.t()}
          | {:forbidden, String.t()}
          | {:refuse, String.t()}

  @doc """
  Whether the reverse site `reverse` signs clients in (`:optional` or
  `:required`): where a blocked address is refused before `check/3`.
  """
  @spec signs_in?(map() | nil) :: boolean()
  def signs_in?(nil), do: false
  def signs_in?(reverse), do: Map.get(reverse, :sign_in, :open) in [:optional, :required]

  @doc """
  The answer for a request from an address `AuthRateLimiter` has blocked at
  this site: `check/3`'s when it signs the request in or passes its client
  ID and secret on for the upstream to judge, else `:blocked`
  (429), and nothing more is counted.

  A blocked address is shared by every client behind it (a balancer in
  front, a NAT), so refusing before the credential is read would lock out
  the clients whose keys and tokens are good. Those credentials cannot be
  guessed and are cheap to check (a key by its hash, a token by its
  signature against a cached key set), so checking them gives a guesser
  nothing. A site with an introspection issuer is the exception: an
  unknown opaque token costs a call to the provider, so a blocked address
  is refused there before anything is read.

  An API key that is not in `ApiKeySignIn`'s cache costs a database read,
  and an unknown key is never cached, so a blocked address may cause such
  reads only within `AuthRateLimiter.blocked_lookup_allowed?/1`'s budget
  for `limiter_key`; past it, a key never seen is not read and the request
  is answered 429. A key that signed in before is read again past its TTL
  without asking (`ApiKeySignIn`'s `cached/2`), so spending the budget on
  unknown keys locks no good client out.

  Keys are minted with 192 random bits (`Accounts.ClientApiKey`) and tokens
  are signed. A client secret from another platform was made there; it is
  taken only at 16 characters or more, and guessed only within the budget
  above. Where an `:optional` site's upstream checks it too, a guess is
  passed on uncounted: it is a guess at the upstream, as it was before.
  """
  @spec check_blocked(map(), [{String.t(), String.t()}], String.t() | nil, term()) ::
          {:signed_in, map(), [String.t()]} | {:passed_on, map(), []} | :blocked
  def check_blocked(reverse, headers, tenant_id, limiter_key) do
    if :jwt in accepted(reverse) and JwtSignIn.introspects?(reverse) do
      :blocked
    else
      gate = fn -> AuthRateLimiter.blocked_lookup_allowed?(limiter_key) end

      case check(Map.put(reverse, :key_lookup_gate, gate), headers, tenant_id) do
        {:signed_in, _identity, _drop} = signed_in -> signed_in
        {:passed_on, _identity, []} = passed_on -> passed_on
        _other -> :blocked
      end
    end
  end

  @doc "The sign-in methods a site may accept."
  @spec methods() :: [atom()]
  def methods, do: @methods

  @doc """
  The sign-in answer for a request with `headers` (lower-case names) at the
  reverse site `reverse` (the codec's `reverse` context: `site_id`,
  `sign_in`, `sign_in_methods`, `api_key_header`, `client_id_header`,
  `client_secret_header`, `upstream_checks_client_secret`, `trusted_issuer_ids`,
  `pass_token_upstream`, `client_certificate_der`, `client_ip`), of tenant
  `tenant_id`. A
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

  # Only the first Authorization is read, and with the token passed on both
  # reach the upstream, which may read the other: it would then answer a
  # client that nobody checked.
  defp decide(policy, reverse, headers, tenant_id) do
    if reads_authorization?(reverse) and
         Enum.count(headers, fn {name, _value} -> name == "authorization" end) > 1,
       do: {:failed, "Authorization sent more than once"},
       else: sign_in(policy, reverse, headers, tenant_id)
  end

  defp reads_authorization?(reverse) do
    Enum.any?(accepted(reverse), fn
      :api_key -> ApiKeySignIn.key_header(reverse) == "authorization"
      method -> method in [:jwt, :tenant_token]
    end)
  end

  defp sign_in(policy, reverse, headers, tenant_id) do
    {address, presented} = Enum.split_with(accepted(reverse), &(&1 == :client_address))
    results = Enum.map(presented, &attempt(&1, reverse, headers, tenant_id))

    # The address signs a client in only when the request presents nothing:
    # a credential names its client, one that fails is refused rather than
    # handed to whoever reserved the address, and so is a header that holds
    # no credential this site can read (`Bearer wrong`): the client chose
    # to present something.
    results =
      if address != [] and Enum.all?(results, &(&1 == :absent)) and
           not credential_header?(reverse, headers),
         do: [attempt(:client_address, reverse, headers, tenant_id) | results],
         else: results

    results = judge_passed_on(policy, results, reverse, headers, tenant_id)

    case failure(results) do
      nil ->
        signed_in = for {:ok, identity, drop} <- results, do: {identity, drop}

        policy
        |> settle(reverse, signed_in)
        |> passed_on(results)
        |> user_methods(signed_in, reverse)
        |> within_networks(reverse)

      refusal ->
        refusal
    end
  end

  # Nothing goes upstream unsigned under `:required`, so there a client ID and
  # secret left for the upstream is judged here, unless another credential
  # signs the request in or refuses it.
  defp judge_passed_on(:required, results, reverse, headers, tenant_id) do
    if :passed_on in results and Enum.all?(results, &(&1 in [:absent, :passed_on])) do
      case ApiKeySignIn.look_up_pair(reverse, headers, tenant_id) do
        {:ok, identity} -> [{:ok, identity, pair_drop(reverse)}]
        other -> [other]
      end
    else
      results
    end
  end

  defp judge_passed_on(_policy, results, _reverse, _headers, _tenant_id), do: results

  defp credential_header?(reverse, headers) do
    names = ["authorization", ApiKeySignIn.key_header(reverse) | pair_names(reverse)]
    Enum.any?(headers, fn {name, _value} -> name in names end)
  end

  # The headers of the client ID and secret, where the site accepts them.
  defp pair_names(reverse) do
    if :client_secret in accepted(reverse),
      do: Tuple.to_list(ApiKeySignIn.pair_headers(reverse)),
      else: []
  end

  # The client's own policy (`Accounts.SignInMethods`): a credential
  # signs in only when the user has its method, and under `auth_match: :all`
  # every method this door can check must pass for the same user. A key
  # whose user has keys switched off is refused like a revoked one; a
  # client that proved who it is but not everything its user demands is
  # refused without counting.
  defp user_methods({:signed_in, identity, _drop} = signed_in, credentials, reverse) do
    case Map.get(identity, :client_id) do
      nil -> signed_in
      client_id -> user_methods(signed_in, client_id, credentials, reverse)
    end
  end

  defp user_methods(result, _credentials, _reverse), do: result

  defp user_methods(signed_in, client_id, credentials, reverse) do
    proofs =
      credentials
      |> Enum.map(&SignInMethods.of_reverse_method(elem(&1, 0).method))
      |> Enum.uniq()

    case ClientNetworks.methods(client_id) do
      {:unavailable, detail} ->
        {:refuse, detail}

      {:ok, methods, match} ->
        case Enum.reject(proofs, &(&1 in methods)) do
          [method | _] ->
            {:failed,
             "client #{client_id} does not sign in with " <>
               String.downcase(SignInMethods.label(method))}

          [] when match == :all ->
            all_methods(signed_in, client_id, methods, proofs, reverse)

          [] ->
            signed_in
        end
    end
  end

  # Under `:all`: one credential of the request (a key or an issuer's token:
  # they share the header, so either), the connection's certificate and the
  # address, as many of them as the user has, all naming this user. A
  # method the site does not accept cannot be proved here.
  defp all_methods(signed_in, client_id, methods, proofs, reverse) do
    required = SignInMethods.reverse(methods)

    missing =
      Enum.filter(
        [
          Enum.any?(required, &(&1 in [:api_key, :jwt])) and
            not Enum.any?(proofs, &(&1 in [:api_key, :jwt])) and "a key or a token",
          :client_cert in required and :client_cert not in proofs and "a client certificate",
          :ip in required and :ip not in proofs and
            not reserved_address?(client_id, reverse) and "one of its IP addresses"
        ],
        &is_binary/1
      )

    case missing do
      [] ->
        signed_in

      missing ->
        {:refuse,
         "client #{client_id} signs in with all its methods; missing " <>
           Enum.join(missing, ", ")}
    end
  end

  defp reserved_address?(client_id, reverse) do
    :client_address in accepted(reverse) and
      match?(
        %{client_id: ^client_id},
        Authenticator.reserved_address_user(Map.get(reverse, :client_ip))
      )
  end

  # The second layer: a client that signed in, by any method, calls from one
  # of its client's allowed networks, when the user has any
  # (`Proxy.ClientNetworks`).
  defp within_networks({:signed_in, identity, _drop} = signed_in, reverse) do
    case ClientNetworks.check(Map.get(identity, :client_id), Map.get(reverse, :client_ip)) do
      :ok -> signed_in
      {:error, detail} -> {:forbidden, detail}
      {:unavailable, detail} -> {:refuse, detail}
    end
  end

  defp within_networks(result, _reverse), do: result

  # A credential that failed is the client's failure, whatever else could not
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
        {:refuse, "credentials of different clients"}

      # `signed_in_at_site` stays on the request's `auth_info`: the
      # credential headers are gone from the head, so this is what tells a
      # response cache the request was an authorized one
      # (`Pipelines.Store.ResponseLookup.decide/3`).
      true ->
        [{identity, _} | _] = signed_in

        {:signed_in, Map.put(identity, :signed_in_at_site, true),
         signed_in |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq()}
    end
  end

  defp passed_on(:anonymous, results),
    do: if(:passed_on in results, do: {:passed_on, passed_on_identity(), []}, else: :anonymous)

  defp passed_on(result, _results), do: result

  @doc """
  What a passed-on request's `auth_info` carries: that the upstream will
  authorize it by a credential of its own, which a response cache must know
  (`Pipelines.Store.ResponseLookup.decide/3`), as no header it knows says so.
  """
  @spec passed_on_identity() :: map()
  def passed_on_identity, do: %{credential_passed_on: true}

  defp caller(identity), do: client_ref(identity, nil)

  @doc """
  The key of the client `auth_info` names, the client address `client_ip`
  for one that did not sign in: `Plugin.Variables.client_ref/2`, the same a
  template reads as `${client.ref}`.
  """
  @spec client_ref(map() | nil, String.t() | tuple() | nil) :: String.t() | nil
  defdelegate client_ref(auth_info, client_ip), to: Variables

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

  defp attempt(:client_secret, reverse, headers, tenant_id) do
    case ApiKeySignIn.attempt_pair(reverse, headers, tenant_id) do
      {:ok, identity} -> {:ok, identity, pair_drop(reverse)}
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

  # A reserved address (`Accounts.ProxyIpAddress`) of a user who signs in by
  # address alone here (`:ip` among its methods, under `:any`, or the only
  # method a reverse site can check) and may sign in at the site. Anything
  # else is no credential: the client presented nothing, so nothing failed.
  defp attempt(:client_address, reverse, _headers, tenant_id) do
    with %{} = user <- Authenticator.reserved_address_user(Map.get(reverse, :client_ip)),
         ^tenant_id <- user.tenant_id,
         {:ok, methods, match} <- ClientNetworks.methods(user.client_id),
         true <- :ip in methods,
         true <- match == :any or SignInMethods.reverse(methods) == [:ip],
         true <- ClientNetworks.site_allowed(user.client_id, reverse.site_id) do
      {:ok,
       %{
         method: :client_address,
         client_id: user.client_id,
         display_name: user.display_name,
         tenant_id: user.tenant_id
       }, []}
    else
      {:unavailable, _detail} = unavailable -> unavailable
      _ -> :absent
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

  defp pair_drop(%{upstream_checks_client_secret: true}), do: []
  defp pair_drop(reverse), do: Tuple.to_list(ApiKeySignIn.pair_headers(reverse))

  defp certificate(der, site_id, tenant_id) do
    case SignInCopy.certificate(ProxyClientCertStore.match_at_reverse_site(der, site_id)) do
      {:ok, %{tenant_id: ^tenant_id} = entry} ->
        {:ok,
         %{
           method: :client_certificate,
           client_id: entry.client_id,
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
         false <- String.starts_with?(token, ClientApiKey.key_prefix()) do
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

      :client_secret ->
        {id_header, secret_header} = ApiKeySignIn.pair_headers(reverse)
        ~s(ClientSecret realm="api", id_header="#{id_header}", secret_header="#{secret_header}")

      method when method in [:jwt, :tenant_token] ->
        ~s(Bearer realm="api")

      :client_certificate ->
        ~s(ClientCertificate realm="api")

      :client_address ->
        nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> case do
      [] -> ~s(Bearer realm="api")
      challenges -> Enum.join(challenges, ", ")
    end
  end

  @doc """
  `headers` (lower-case names) without every copy of the header the site
  reads its API key or client secret from: what the recording keeps of the forwarding
  headers a site dropped (`ReverseHeaders.drop_client_forwarding/1`). A
  site may name its key header as one of that family (`X-Forwarded-Key`);
  the drop then takes the key before sign-in reads it, and it must not be
  stored with the rest.
  """
  @spec strip_key_header(map(), [{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def strip_key_header(reverse, headers) do
    key_header = ApiKeySignIn.key_header(reverse)

    Enum.reject(headers, fn {name, _value} ->
      name == key_header or secret_header?(reverse, name)
    end)
  end

  # Whether `name` holds a client secret, where the site accepts one: its
  # header, or one that `ApiKeySignIn.attempt_pair/3` reads as that header.
  defp secret_header?(reverse, name) do
    if :client_secret in accepted(reverse) do
      {_id_header, header} = ApiKeySignIn.pair_headers(reverse)
      name == header or ReverseHeaders.same_to_cgi?(name, header)
    else
      false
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

    headers = Enum.reject(headers, fn {name, _value} -> secret_header?(reverse, name) end)

    if (:jwt in methods or :tenant_token in methods) and
         presented_bearer?(reverse, methods, headers),
       do: List.keydelete(headers, "authorization", 0),
       else: headers
  end

  # A JWT is presented to a site that takes tokens; any bearer token is, to a
  # site with an introspection issuer.
  defp presented_bearer?(reverse, methods, headers) do
    token = bearer(headers)

    jwt_shaped?(token) or
      (is_binary(token) and :jwt in methods and JwtSignIn.introspects?(reverse))
  end

  defp jwt_shaped?(token) when is_binary(token), do: length(String.split(token, ".")) == 3
  defp jwt_shaped?(_token), do: false
end
