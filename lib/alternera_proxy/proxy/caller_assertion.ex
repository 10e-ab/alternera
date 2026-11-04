defmodule AlterneraProxy.Proxy.CallerAssertion do
  @moduledoc """
  Signs the caller assertion an Assert caller step sends upstream: a short
  JWT, signed with the tenant's key (`Accounts.CallerSigningKey`), that
  tells an upstream who the original caller is without handing it the
  caller's own credential.

  The token's `iss` is the tenant's issuer URL, `issuer/1`, on the web
  endpoint's public URL; the upstream fetches the public keys from
  `key_set_url/1` (`issuer/1` plus `/jwks.json`) and checks `iss`, `aud`
  and `exp` as for any JWT. The claims (`claims/4`):

    * `sub`: the caller's proxy user id, or, for a token caller mapped to
      no proxy user, its token's subject;
    * `auth_method`: how the caller signed in (`api_key`, `jwt`,
      `client_certificate`, or the forward door's method);
    * `proxy_user_id`, when the caller is a proxy user;
    * `token_iss` and `token_sub`, when it signed in with a token: the
      issuer that vouched for it and the subject it named;
    * `groups` and `scope` (space-separated), when it has any;
    * `act`, when a pipeline acts for the caller: see below;
    * `iat`, `nbf`, `exp` and a random `jti`.

  A Request step's call goes to the forward side as the proxy user the step
  names (`Proxy.ForwardCall`), and carries the caller of the exchange that
  made it as `on_behalf_of` in the call's `auth_info` (`on_behalf_of/1`),
  nested once per call when a call makes another. An assertion in such a
  call names the original caller, the innermost signed-in one: `sub` and the
  claims above are that caller's, and `act` names the proxy users that act
  for it, as token exchange does (RFC 8693 §4.1): `{"sub": <the call's
  proxy user>}`, with the user of the call that made it nested as its own
  `act`, and so on outwards. A call made for an anonymous caller carries no
  `on_behalf_of` and is the pipeline's own: `sub` is its proxy user and
  there is no `act`.

  The tenant's signing key is read once and cached in the ETS table
  `:proxy_caller_signing_keys` for `client_api_key_cache_ttl_ms`; a tenant
  with no key gets one on its first assertion (ES256). `rotate/1` retires
  the key and creates the next; the retired one stays in the key set for
  `retired_key_ttl_s/0`, so a node still signing with it until its cache
  entry expires, and an upstream holding a cached key set, both keep
  working. A failed read or write is logged and fails the step.

  The published key set is cached in the same table, per tenant, for
  five seconds (`@key_set_ttl_ms`), so the unauthenticated key set
  endpoint does not read the database for every request. The window is
  short because a set cached on one node can miss a key another node has
  just made; this node drops it at once when it makes or rotates a key.
  An id that names no tenant is cached as an empty set too. Past
  `@key_set_cache_max` entries the empty sets are dropped, and all sets
  only when that is not enough, so a caller looping over random ids cannot
  grow the table without bound nor push out the tenants' own sets.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Accounts.CallerSigningKey
  alias AlterneraProxy.EndpointConfig
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.Vault

  @table :proxy_caller_signing_keys
  @algorithm "ES256"
  @curve "P-256"
  @retired_key_ttl_s 86_400
  @system_actor %{system: true}
  @key_set_ttl_ms 5_000
  @key_set_cache_max 10_000

  @doc "Creates the cache table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:set, :public, :named_table, {:read_concurrency, true}])
    end

    :ok
  end

  @doc "How long a retired key stays in the published key set, in seconds."
  @spec retired_key_ttl_s() :: pos_integer()
  def retired_key_ttl_s, do: @retired_key_ttl_s

  @doc "The tenant's issuer: the `iss` of the assertions it signs."
  @spec issuer(String.t()) :: String.t()
  def issuer(tenant_id), do: EndpointConfig.url([".well-known", "alternera", tenant_id])

  @doc "Where the tenant's public keys are published."
  @spec key_set_url(String.t()) :: String.t()
  def key_set_url(tenant_id), do: issuer(tenant_id) <> "/jwks.json"

  @doc """
  The assertion's claims for the caller `auth_info` describes, for
  `audience`, valid for `lifetime_s` seconds. `nil` for an anonymous caller:
  one with neither a proxy user nor a token subject.
  """
  @spec claims(map() | nil, String.t(), String.t(), pos_integer()) :: map() | nil
  def claims(auth_info, tenant_id, audience, lifetime_s) do
    {auth_info, actors} = principal(auth_info || %{}, [])
    proxy_user_id = Map.get(auth_info, :proxy_user_id)
    subject = Map.get(auth_info, :subject)

    case proxy_user_id || subject do
      nil ->
        nil

      sub ->
        now = System.system_time(:second)

        %{
          "iss" => issuer(tenant_id),
          "aud" => audience,
          "sub" => sub,
          "iat" => now,
          "nbf" => now,
          "exp" => now + lifetime_s,
          "jti" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
          "auth_method" => to_string(Map.get(auth_info, :method) || "unknown")
        }
        |> put_present("proxy_user_id", proxy_user_id)
        |> put_present("token_iss", token_issuer(auth_info))
        |> put_present("token_sub", subject)
        |> put_present("groups", non_empty(Map.get(auth_info, :groups)))
        |> put_present("scope", scope(Map.get(auth_info, :scopes)))
        |> put_present("act", act(actors))
    end
  end

  @identity_keys [
    :method,
    :proxy_user_id,
    :display_name,
    :subject,
    :token_iss,
    :groups,
    :scopes,
    :on_behalf_of
  ]

  @doc """
  What a Request step's call carries of the caller `auth_info` describes
  (`ForwardCall`'s `on_behalf_of`): its identity, with the caller it acts
  for in turn, or `nil` for an anonymous caller. Signed in is the access
  block's test (`Pipelines.Access`): a proxy user, or a JWT caller with a
  subject.
  """
  @spec on_behalf_of(map() | nil) :: map() | nil
  def on_behalf_of(%{proxy_user_id: id} = auth_info) when is_binary(id),
    do: identity(auth_info)

  def on_behalf_of(%{method: :jwt, subject: subject} = auth_info) when is_binary(subject),
    do: identity(auth_info)

  def on_behalf_of(_auth_info), do: nil

  defp identity(auth_info) do
    auth_info |> Map.take(@identity_keys) |> Map.reject(fn {_key, value} -> value == nil end)
  end

  # The caller an assertion names, and the proxy users acting for it: the
  # first to act for it first, the call's own user last.
  defp principal(%{on_behalf_of: %{} = caller} = auth_info, actors),
    do: principal(caller, [Map.get(auth_info, :proxy_user_id) | actors])

  defp principal(auth_info, actors), do: {auth_info, Enum.reject(actors, &is_nil/1)}

  # `act` names the current actor; the one before it is nested inside.
  defp act([]), do: nil

  defp act(actors),
    do:
      Enum.reduce(actors, nil, fn actor, inner -> put_present(%{"sub" => actor}, "act", inner) end)

  # The issuer that vouched for a token caller, by its `iss`.
  defp token_issuer(%{method: :jwt, token_iss: iss}) when is_binary(iss), do: iss
  defp token_issuer(_auth_info), do: nil

  defp put_present(claims, _key, nil), do: claims
  defp put_present(claims, key, value), do: Map.put(claims, key, value)

  defp non_empty([_ | _] = list), do: list
  defp non_empty(_other), do: nil

  defp scope([_ | _] = scopes), do: Enum.join(scopes, " ")
  defp scope(_other), do: nil

  @doc """
  Signs `claims` with the tenant's key, creating the key on first use. The
  header's `typ` is `typ`: `JWT` for an assertion, `at+jwt` for an access
  token of the tenant's token endpoint (`Proxy.AccessToken`), so neither
  is taken for the other (RFC 8725 §3.11).
  """
  @spec sign(String.t(), map(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def sign(tenant_id, claims, typ \\ "JWT") do
    with {:ok, %{kid: kid, jwk: jwk}} <- signing_key(tenant_id) do
      header = %{"alg" => @algorithm, "kid" => kid, "typ" => typ}
      {_meta, token} = jwk |> JOSE.JWT.sign(header, claims) |> JOSE.JWS.compact()
      {:ok, token}
    end
  end

  @doc """
  The tenant's published key set: the key that signs and the keys retired
  within `retired_key_ttl_s/0`. Empty for a tenant that has never signed.
  """
  @spec key_set(String.t()) :: {:ok, map()} | {:error, String.t()}
  def key_set(tenant_id) do
    now = System.monotonic_time(:millisecond)

    case cached(@table, {:key_set, tenant_id}, now) do
      {:ok, key_set} ->
        {:ok, key_set}

      :miss ->
        with {:ok, key_set} <- read_key_set(tenant_id) do
          cache_key_set(tenant_id, key_set, now)
          {:ok, key_set}
        end
    end
  end

  defp read_key_set(tenant_id) do
    cutoff = DateTime.add(DateTime.utc_now(), -@retired_key_ttl_s, :second)

    CallerSigningKey
    |> Ash.Query.filter(tenant_id == ^tenant_id and (is_nil(retired_at) or retired_at > ^cutoff))
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read(actor: @system_actor)
    |> case do
      {:ok, keys} ->
        {:ok, %{"keys" => Enum.map(keys, & &1.public_jwk)}}

      {:error, error} ->
        Logger.error(
          "[CallerAssertion] could not read the key set of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the key set could not be read"}
    end
  end

  defp cached(table, key, now) do
    if :ets.whereis(table) == :undefined do
      :miss
    else
      case :ets.lookup(table, key) do
        [{^key, value, expires}] when expires > now -> {:ok, value}
        _ -> :miss
      end
    end
  end

  defp cache_key_set(tenant_id, key_set, now) do
    if :ets.whereis(@table) != :undefined do
      if :ets.info(@table, :size) >= @key_set_cache_max, do: make_room()

      :ets.insert(@table, {{:key_set, tenant_id}, key_set, now + @key_set_ttl_ms})
    end

    :ok
  end

  # Empty sets go first: what a loop over random tenant ids fills the table
  # with. Only when that frees too little are the tenants' own sets dropped.
  defp make_room do
    :ets.match_delete(@table, {{:key_set, :_}, %{"keys" => []}, :_})

    if :ets.info(@table, :size) >= @key_set_cache_max,
      do: :ets.match_delete(@table, {{:key_set, :_}, :_, :_})
  end

  @doc """
  The key that signs for the tenant, or `nil` when the tenant has none yet.
  """
  @spec current_key(String.t()) :: {:ok, CallerSigningKey.t() | nil} | {:error, String.t()}
  def current_key(tenant_id) do
    case read_active(tenant_id) do
      {:ok, key} ->
        {:ok, key}

      {:error, error} ->
        Logger.error(
          "[CallerAssertion] could not read the signing key of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the signing key could not be read"}
    end
  end

  @doc """
  Retires the tenant's signing key, if it has one, and creates the next.
  The cache on this node is dropped at once; other nodes pick the new key
  up when their entry expires.
  """
  @spec rotate(String.t()) :: {:ok, CallerSigningKey.t()} | {:error, String.t()}
  def rotate(tenant_id) do
    result =
      with {:ok, current} <- read_active(tenant_id),
           :ok <- retire(current) do
        create_key(tenant_id)
      end

    forget(tenant_id)

    case result do
      {:ok, key} ->
        {:ok, key}

      {:error, error} ->
        Logger.error(
          "[CallerAssertion] could not rotate the signing key of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the signing key could not be rotated"}
    end
  end

  @doc "Drops the tenant's cached signing key and key set on this node."
  @spec forget(String.t()) :: :ok
  def forget(tenant_id) do
    if :ets.whereis(@table) != :undefined do
      :ets.delete(@table, tenant_id)
      :ets.delete(@table, {:key_set, tenant_id})
    end

    :ok
  end

  @doc "Drops every cached signing key on this node."
  @spec clear() :: :ok
  def clear do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end

  defp signing_key(tenant_id) do
    now = System.monotonic_time(:millisecond)

    case cached(@table, tenant_id, now) do
      {:ok, entry} -> {:ok, entry}
      :miss -> load_signing_key(tenant_id, now)
    end
  end

  defp load_signing_key(tenant_id, now) do
    with {:ok, key} <- active_or_new(tenant_id),
         {:ok, jwk} <- private_jwk(key) do
      entry = %{kid: key.kid, jwk: jwk}

      # The key may be new: a cached key set would not show it yet. Without
      # the table (`init_cache/0` not run) the key is used uncached.
      if :ets.whereis(@table) != :undefined do
        :ets.delete(@table, {:key_set, tenant_id})
        :ets.insert(@table, {tenant_id, entry, now + Defaults.client_api_key_cache_ttl_ms()})
      end

      {:ok, entry}
    else
      {:error, error} ->
        Logger.error(
          "[CallerAssertion] no signing key for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the tenant's signing key could not be read"}
    end
  end

  # Another node, or another request on this one, may create the tenant's
  # first key at the same time; the partial unique index lets one through,
  # and the other reads it.
  defp active_or_new(tenant_id) do
    case read_active(tenant_id) do
      {:ok, nil} ->
        case create_key(tenant_id) do
          {:ok, key} -> {:ok, key}
          {:error, _conflict} -> read_existing(tenant_id)
        end

      other ->
        other
    end
  end

  defp read_existing(tenant_id) do
    case read_active(tenant_id) do
      {:ok, nil} -> {:error, "the signing key could not be created"}
      other -> other
    end
  end

  defp read_active(tenant_id) do
    CallerSigningKey
    |> Ash.Query.filter(tenant_id == ^tenant_id and is_nil(retired_at))
    |> Ash.read_one(actor: @system_actor)
  end

  defp retire(nil), do: :ok

  defp retire(key) do
    case key |> Ash.Changeset.for_update(:retire, %{}, actor: @system_actor) |> Ash.update() do
      {:ok, _retired} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp create_key(tenant_id) do
    jwk = JOSE.JWK.generate_key({:ec, @curve})
    kid = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    {_meta, private} = JOSE.JWK.to_map(jwk)
    {_meta, public} = jwk |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

    public = Map.merge(public, %{"kid" => kid, "alg" => @algorithm, "use" => "sig"})

    CallerSigningKey
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant_id,
        kid: kid,
        algorithm: @algorithm,
        public_jwk: public,
        encrypted_private_key: Vault.encrypt!(Jason.encode!(private))
      },
      actor: @system_actor
    )
    |> Ash.create()
  end

  defp private_jwk(key) do
    with {:ok, json} <- Vault.safe_decrypt(key.encrypted_private_key),
         {:ok, map} <- Jason.decode(json) do
      {:ok, JOSE.JWK.from_map(map)}
    end
  end
end
