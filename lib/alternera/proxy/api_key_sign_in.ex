defmodule Alternera.Proxy.ApiKeySignIn do
  @moduledoc """
  Signs a request in at a reverse site with an API key
  (`Accounts.ClientApiKey`), for `Proxy.ReverseSignIn`, which applies the
  site's policy.

  The key is read from the site's `api_key_header`, or else from
  `Authorization` as `Bearer <key>` (the scheme in any case). Only a value
  that starts with `alternera_ck_` counts as a key presented: under
  `:optional` another bearer token, meant for the upstream, goes on as it
  came.

  A key signs in when it is known, active, not past `expires_at`, its
  client is active and of the site's tenant, that tenant is enabled, and the
  user may sign in at the site (`all_reverse_sites`, or the site in
  `reverse_site_ids`).

  Keys are looked up by their hash (`Accounts.ClientKeyHash`; under each
  server key that is configured, `ClientApiKey.hashes/1`) and cached in the ETS table
  `:proxy_api_key_sign_in` (`TtlCache`) for `client_api_key_cache_ttl_ms` (30 seconds by
  default): shorter than the forward door's `auth_cache_ttl_ms`, because
  that is how long another node keeps signing in a revoked key. `forget_user/1`
  (through `Authenticator.invalidate_client_cache/1`, which every change
  to a client or one of its keys reaches) and `forget_tenant/1` drop
  entries, so a revoked key stops on the next request on this node. A key
  that is not found is not cached: the table holds only keys that exist.
  A failed read is logged and refuses the request as `{:unavailable,
  detail}`: the proxy could not check the key, which is not the client's
  failure, so `Proxy.ReverseSignIn` does not count it against the address.
  With the Database offline mode on, `Proxy.SignInCopy` answers while the
  database is away.

  Each attempt at a site, with a key or a token minted from one
  (`key_by_id/4`), is counted for the client's page (`Proxy.ClientUse`): a
  key that signs in notes its last use (at most once a minute), as does a
  key the token endpoint takes (`resolve_client/2`); one turned off or past
  its end is a refusal `:key_ended`, one whose client may not sign in at
  the site `:site_not_allowed`, both with the address it came from when
  known; a key nobody has is counted for the tenant by its hash and
  address. The other refusals (a key of another tenant, a tenant turned
  off, a client turned off) are not counted for a client.

  A client ID and secret from another platform (`attempt_pair/3`, the site's
  `:client_secret` method) is a key of the client too, known by
  `ClientApiKey.pair_hash/3` and checked, cached and counted as one. At a
  site whose upstream still checks the pair (`upstream_checks_client_secret`)
  a pair no client has is `:passed_on`, for the upstream to judge: it is not
  a failure, and it costs no read of its own, since the tenant's pairs, the
  removed ones included, are cached as one set, under `{:pairs, tenant_id}`.

  The tenant's token endpoint takes a key as a client secret through
  `resolve_client/2`, and a token it minted names its key, which
  `key_by_id/4` checks at sign-in, so revoking a key stops its tokens
  within the same cache lifetime. Those are cached under `{:key_id, id}`
  in the same table.
  """

  require Logger
  require Ash.Query

  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Accounts.ClientKeyHash
  alias Alternera.Accounts.RemovedClientApiKey
  alias Alternera.HeaderUtils
  alias Alternera.Proxy.ClientUse
  alias Alternera.Proxy.ReverseHeaders
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.TtlCache
  alias Alternera.Settings.Defaults

  @table :proxy_api_key_sign_in

  @typedoc "What the request carries once signed in, merged into `auth_info`."
  @type identity :: %{
          method: :api_key | :client_secret,
          client_id: String.t(),
          display_name: String.t(),
          tenant_id: String.t(),
          api_key_id: String.t()
        }

  @doc "Creates the cache table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache, do: TtlCache.init(@table)

  @doc """
  The API key a request with `headers` (lower-case names) presents at the
  reverse site `reverse` (`site_id`, `api_key_header`), of tenant
  `tenant_id`: `:absent` when it presents none, `{:ok, identity, header}`
  when it signs in (`header` is where the key was), `{:error, detail}` when
  the key does not sign in, or `{:unavailable, detail}` when it could not be
  looked up.
  """
  @spec attempt(map(), [{String.t(), String.t()}], String.t() | nil) ::
          :absent
          | {:ok, identity(), String.t()}
          | {:error, String.t()}
          | {:unavailable, String.t()}
  def attempt(reverse, headers, tenant_id) do
    header = key_header(reverse)

    case presented_key(headers, header) do
      nil ->
        :absent

      key ->
        case resolve_hash(ClientApiKey.hashes(key), :api_key, reverse, tenant_id) do
          {:ok, identity} -> {:ok, identity, header}
          {:error, detail} -> {:error, detail}
          {:unavailable, detail} -> {:unavailable, detail}
        end
    end
  end

  @doc """
  The client ID and secret a request presents in the site's
  `client_id_header` and `client_secret_header`, answered as `attempt/3`
  answers a key.

  Where the site removes them, `:absent` is a request with no secret, and a
  secret without an ID is refused, since the request would carry it upstream.
  Where the upstream still checks them, `:absent` is a request with neither;
  one that has either, or a pair no client has, is `:passed_on`: the upstream
  may authorize it.

  A header sent twice does not sign in, whoever checks: the upstream might
  read the other copy, and a pair turned off here must not get past by it.
  For the same reason a pair of the tenant is refused at such a site when it
  is, or either half of it is, in a header an upstream may read as the
  site's (`client_id` for `client-id`). A pair unknown here is not: a caller
  may send such a header for a reason of its own.
  """
  @spec attempt_pair(map(), [{String.t(), String.t()}], String.t() | nil) ::
          :absent
          | :passed_on
          | {:ok, identity()}
          | {:error, String.t()}
          | {:unavailable, String.t()}
  def attempt_pair(reverse, headers, tenant_id) do
    {id_header, secret_header} = pair_headers(reverse)
    ids = values(headers, id_header)
    secrets = values(headers, secret_header)

    cond do
      match?([_, _ | _], ids) or match?([_, _ | _], secrets) ->
        {:error, "client ID or secret sent more than once"}

      Map.get(reverse, :upstream_checks_client_secret, false) ->
        ids = spellings(headers, id_header)
        secrets = spellings(headers, secret_header)
        known_or_passed_on(ids, secrets, reverse, headers, tenant_id)

      secrets == [] ->
        :absent

      ids == [] ->
        {:error, "client secret without a client ID"}

      true ->
        hashes = ClientApiKey.pair_hashes(tenant_id || "", hd(ids), hd(secrets))
        resolve_hash(hashes, :client_secret, reverse, tenant_id)
    end
  end

  # More spellings of a header than there are is not a client's request, and
  # each pair of them costs a hash.
  @max_spellings 4

  defp known_or_passed_on([], [], _reverse, _headers, _tenant_id), do: :absent

  defp known_or_passed_on(ids, secrets, _reverse, _headers, _tenant_id)
       when length(ids) > @max_spellings or length(secrets) > @max_spellings,
       do: {:error, "client ID or secret in too many headers"}

  defp known_or_passed_on(ids, secrets, reverse, headers, tenant_id) do
    with {:ok, stored} <- known_pairs(tenant_id) do
      pairs =
        for id <- ids,
            secret <- secrets,
            do: ClientApiKey.pair_hashes(tenant_id || "", id, secret)

      known = Enum.find(pairs, fn hashes -> Enum.any?(hashes, &MapSet.member?(stored, &1)) end)

      case {known, pairs} do
        {nil, _pairs} ->
          :passed_on

        {hashes, [_only]} ->
          if in_the_sites_headers?(reverse, headers),
            do: resolve_hash(hashes, :client_secret, reverse, tenant_id),
            else: {:error, "client ID and secret in other headers than the site's"}

        {_known, _pairs} ->
          {:error, "client ID or secret sent more than once"}
      end
    end
  end

  defp in_the_sites_headers?(reverse, headers) do
    {id_header, secret_header} = pair_headers(reverse)
    values(headers, id_header) != [] and values(headers, secret_header) != []
  end

  # Each value of `header` and its twins, once.
  defp spellings(headers, header),
    do: Enum.uniq(values(headers, header) ++ twin_values(headers, header))

  defp twin_values(headers, header) do
    for {name, value} <- headers,
        ReverseHeaders.same_to_cgi?(name, header),
        value = String.trim(value),
        value != "",
        do: value
  end

  @doc """
  Looks up what `attempt_pair/3` answered `:passed_on` for, for a request
  that nothing else signs in at a `:required` site: nothing unsigned goes on
  there, so the pair is judged here. The database is asked, as for a key,
  since another node may have added the pair after this node's set was read.
  An ID with no secret is no credential.
  """
  @spec look_up_pair(map(), [{String.t(), String.t()}], String.t() | nil) ::
          :absent | {:ok, identity()} | {:error, String.t()} | {:unavailable, String.t()}
  def look_up_pair(reverse, headers, tenant_id) do
    {id_header, secret_header} = pair_headers(reverse)

    case {values(headers, id_header), values(headers, secret_header)} do
      {[id], [secret]} ->
        # A twin with another value is a second pair, as in `attempt_pair/3`.
        if spellings(headers, id_header) == [id] and
             spellings(headers, secret_header) == [secret] do
          hashes = ClientApiKey.pair_hashes(tenant_id || "", id, secret)
          resolve_hash(hashes, :client_secret, reverse, tenant_id)
        else
          {:error, "client ID or secret sent more than once"}
        end

      {_ids, []} ->
        if twin_values(headers, secret_header) == [],
          do: :absent,
          else: {:error, "client secret in another header than the site's"}

      {[], _secrets} ->
        {:error, "client secret without a client ID"}
    end
  end

  @doc "The headers a site's client ID and secret are read from, lower case."
  @spec pair_headers(map()) :: {String.t(), String.t()}
  def pair_headers(reverse) do
    {Map.get(reverse, :client_id_header) || "client-id",
     Map.get(reverse, :client_secret_header) || "client-secret"}
  end

  defp values(headers, name) do
    for {^name, value} <- headers, value = String.trim(value), value != "", do: value
  end

  # Every pair of the tenant, with those turned off, ended or removed: such a
  # pair is refused, not passed on to an upstream that may still take it.
  # When they cannot be read, the last set read stands; with none, the pair
  # could not be checked and the request is refused.
  defp known_pairs(tenant_id) do
    key = {:pairs, tenant_id}

    case TtlCache.fetch(@table, key, Defaults.client_api_key_cache_ttl_ms(), fn ->
           SignInCopy.read(
             fn -> load_pairs(tenant_id) end,
             fn -> {:ok, SignInCopy.pair_hashes(tenant_id)} end
           )
         end) do
      {:ok, hashes} ->
        {:ok, hashes}

      {:error, error} ->
        Logger.error("Could not read tenant #{tenant_id}'s client secrets: #{error}")

        with :none <- TtlCache.last(@table, key),
             do: {:unavailable, "client secret lookup failed"}
    end
  end

  defp load_pairs(tenant_id) do
    opts = [actor: Alternera.SystemActor.new(), authorize?: false]

    with {:ok, kept} <-
           ClientApiKey
           |> Ash.Query.filter(tenant_id == ^tenant_id and not is_nil(existing_client_id))
           |> Ash.Query.select([:key_hash])
           |> Ash.read(opts),
         {:ok, removed} <-
           RemovedClientApiKey
           |> Ash.Query.filter(tenant_id == ^tenant_id and existing_pair == true)
           |> Ash.Query.select([:key_hash])
           |> Ash.read(opts) do
      {:ok, MapSet.new(kept ++ removed, & &1.key_hash)}
    else
      {:error, error} -> {:error, inspect(error)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  @doc "The header a site's API key is read from, lower case."
  @spec key_header(map()) :: String.t()
  def key_header(reverse), do: Map.get(reverse, :api_key_header) || "authorization"

  @doc "Whether `headers` present an API key in the site's key header."
  @spec presents_key?(map(), [{String.t(), String.t()}]) :: boolean()
  def presents_key?(reverse, headers), do: presented_key(headers, key_header(reverse)) != nil

  @doc "Drops the cached keys of one client, and every tenant's set of client secrets."
  @spec forget_user(String.t()) :: :ok
  def forget_user(client_id) do
    TtlCache.match_delete(@table, {:_, %{client_id: client_id}, :_})
    TtlCache.match_delete(@table, {{:pairs, :_}, :_, :_})
  end

  @doc "Drops the cached keys of every client of one tenant."
  @spec forget_tenant(String.t()) :: :ok
  def forget_tenant(tenant_id) do
    TtlCache.match_delete(@table, {:_, %{tenant_id: tenant_id}, :_})
    TtlCache.delete(@table, {:pairs, tenant_id})
  end

  @doc "Drops every cached key."
  @spec clear() :: :ok
  def clear, do: TtlCache.clear(@table)

  # The key the request presents in `header`, or nil. From Authorization only
  # a Bearer credential is read; from any header only a value carrying the
  # key prefix counts, so another credential is never taken for a bad key.
  defp presented_key(headers, header) do
    prefix = ClientApiKey.key_prefix()

    value =
      case List.keyfind(headers, header, 0) do
        {_name, value} when is_binary(value) -> String.trim(value)
        _ -> nil
      end

    key =
      case {header, value} do
        {_, nil} -> nil
        {"authorization", value} -> bearer_token(value)
        {_, value} -> value
      end

    if is_binary(key) and String.starts_with?(key, prefix), do: key
  end

  @doc "The token of an `Authorization: Bearer <token>` value (the scheme in any case), or nil."
  @spec bearer_token(String.t()) :: String.t() | nil
  def bearer_token(value) do
    case String.split(value, " ", parts: 2) do
      [scheme, token] -> if HeaderUtils.lower?(scheme, "bearer"), do: String.trim(token)
      _ -> nil
    end
  end

  @typedoc "A key and its client, as the token endpoint and token sign-in read them."
  @type client :: %{
          key_id: String.t(),
          client_id: String.t(),
          display_name: String.t(),
          tenant_id: String.t(),
          token_scopes: [String.t()],
          all_reverse_sites: boolean(),
          reverse_site_ids: [String.t()]
        }

  @doc """
  The key `key` as a client secret at tenant `tenant_id`'s token endpoint:
  the key and its client when the key is known, active, not expired, its
  user active and of the tenant, and the tenant enabled. The sites the user
  may sign in at are the client's to check.
  """
  @spec resolve_client(String.t(), String.t()) ::
          {:ok, client()} | {:error, String.t()} | {:unavailable, String.t()}
  def resolve_client(key, tenant_id) when is_binary(key) do
    # Only a key made here: the text an existing pair's hash is made of must
    # not pass for one.
    with true <- String.starts_with?(key, ClientApiKey.key_prefix()),
         {:ok, entry} <- cached({:hashes, ClientApiKey.hashes(key)}),
         :ok <- usable(entry, nil, tenant_id) do
      ClientUse.key_used(entry.key_id)
      {:ok, client(entry)}
    else
      false -> {:error, "not an API key"}
      refused -> refused
    end
  end

  @doc """
  The key with id `key_id`, which a token names, checked as `attempt/3`
  checks a presented key at the site `site_id` of tenant `tenant_id`, for
  a request from `address` (nil when not known).
  """
  @spec key_by_id(String.t(), String.t(), String.t(), String.t() | tuple() | nil) ::
          {:ok, client()} | {:error, String.t()} | {:unavailable, String.t()}
  def key_by_id(key_id, site_id, tenant_id, address \\ nil) when is_binary(key_id) do
    with {:ok, entry} <- cached({:key_id, key_id}),
         :ok <- counted(usable(entry, site_id, tenant_id), entry, tenant_id, site_id, address) do
      ClientUse.key_used(entry.key_id)
      {:ok, client(entry)}
    end
  end

  defp client(entry) do
    Map.take(entry, [
      :key_id,
      :client_id,
      :display_name,
      :tenant_id,
      :token_scopes,
      :all_reverse_sites,
      :reverse_site_ids
    ])
  end

  defp resolve_hash([hash | _] = hashes, method, reverse, tenant_id) do
    gate = Map.get(reverse, :key_lookup_gate)
    address = Map.get(reverse, :client_ip)

    with {:ok, entry} <-
           counted(cached({:hashes, hashes}, gate), {:hash, hash}, tenant_id, nil, address),
         :ok <-
           counted(
             usable(entry, reverse.site_id, tenant_id),
             entry,
             tenant_id,
             reverse.site_id,
             address
           ) do
      ClientUse.key_used(entry.key_id)

      {:ok,
       %{
         method: method,
         client_id: entry.client_id,
         display_name: entry.display_name,
         tenant_id: entry.tenant_id,
         api_key_id: entry.key_id
       }}
    end
  end

  # A refusal the client's page counts (`Proxy.ClientUse`) at the site
  # `site_id` (nil: the forward door's bucket is not one; a refusal with
  # no site is not counted), passed on as it came.
  defp counted({:error, "unknown key"} = error, {:hash, hash}, tenant_id, _site_id, address) do
    ClientUse.unknown_key(tenant_id, hash, address)
    error
  end

  defp counted(
         {:error, _detail} = error,
         %{tenant_id: tenant_id} = entry,
         tenant_id,
         site_id,
         address
       )
       when is_binary(site_id) do
    case refusal_reason(entry) do
      nil -> :ok
      reason -> ClientUse.refused(tenant_id, site_id, entry.client_id, reason, address)
    end

    error
  end

  defp counted(result, _hash_or_entry, _tenant_id, _site_id, _address), do: result

  # Why `usable/3` refused a key of this tenant, as a client's page counts
  # it; nil for a refusal that is not the client's key or site.
  defp refusal_reason(entry) do
    cond do
      entry.tenant_disabled or not entry.user_active -> nil
      not entry.key_active or expired?(entry.expires_at) -> :key_ended
      true -> :site_not_allowed
    end
  end

  defp usable(entry, site_id, tenant_id) do
    cond do
      entry.tenant_id != tenant_id ->
        {:error, "key #{entry.key_id} is another tenant's"}

      entry.tenant_disabled ->
        {:error, "key #{entry.key_id}: tenant disabled"}

      not entry.key_active ->
        {:error, "key #{entry.key_id} is turned off"}

      expired?(entry.expires_at) ->
        {:error, "key #{entry.key_id} expired"}

      not entry.user_active ->
        {:error, "key #{entry.key_id}: client inactive"}

      site_id && not site_allowed?(entry, site_id) ->
        {:error, "key #{entry.key_id}: site not allowed"}

      true ->
        :ok
    end
  end

  defp expired?(nil), do: false
  defp expired?(%DateTime{} = at), do: DateTime.compare(at, DateTime.utc_now()) != :gt

  defp site_allowed?(%{all_reverse_sites: true}, _site_id), do: true
  defp site_allowed?(%{reverse_site_ids: ids}, site_id), do: site_id in ids

  # Keyed by the key's hash under the server key in use, or by `{:key_id, id}` for a token's key.
  # `gate`, when given, is asked before a key never seen is read from the
  # database (`ReverseSignIn.check_blocked/4`: a blocked address gets a few
  # such reads a second); refused, the key counts as unknown. A key that
  # signed in before keeps its row past the TTL until a write drops it
  # (`TtlCache.member?/2`), and is read again without asking: an attacker
  # spending the budget on unknown keys cannot lock out a client whose
  # entry just expired, and the read still sees a revocation.
  defp cached(named, gate \\ nil) do
    cache_key =
      case named do
        {:hashes, [hash | _]} -> hash
        {:key_id, _id} -> named
      end

    TtlCache.fetch(@table, cache_key, Defaults.client_api_key_cache_ttl_ms(), fn ->
      if is_nil(gate) or TtlCache.member?(@table, cache_key) or gate.(),
        do: load(named),
        else: {:error, "unknown key"}
    end)
  end

  defp key_query({:key_id, id}), do: Ash.Query.filter(ClientApiKey, id == ^id)
  defp key_query({:hashes, hashes}), do: Ash.Query.filter(ClientApiKey, key_hash in ^hashes)

  defp copied({:key_id, id}), do: List.wrap(SignInCopy.client_key(id))
  defp copied({:hashes, hashes}), do: SignInCopy.client_keys(hashes)

  defp load(named) do
    from_database = fn ->
      named
      |> key_query()
      |> Ash.Query.load(client: [:tenant])
      |> Ash.read(actor: Alternera.SystemActor.new(), authorize?: false)
    end

    case SignInCopy.read(from_database, fn -> {:ok, copied(named)} end) do
      {:ok, []} ->
        {:error, "unknown key"}

      # Two rows only when a pair was added again before `ClientKeyRekey` had
      # reached the first: the one under the server key in use counts.
      {:ok, keys} ->
        prefix = ClientKeyHash.prefix()
        key = Enum.find(keys, hd(keys), &String.starts_with?(&1.key_hash, prefix))
        {:ok, entry_of(key)}

      {:error, error} ->
        Logger.error("Could not read an API key to sign a request in; refused: #{inspect(error)}")
        {:unavailable, "key lookup failed"}
    end
  rescue
    error ->
      Logger.error(
        "Could not read an API key to sign a request in; refused: #{Exception.message(error)}"
      )

      {:unavailable, "key lookup failed"}
  end

  defp entry_of(%ClientApiKey{client: user} = key) do
    %{
      key_id: key.id,
      key_active: key.active,
      expires_at: key.expires_at,
      client_id: user.id,
      display_name: user.display_name,
      tenant_id: user.tenant_id,
      user_active: user.active,
      tenant_disabled: user.tenant.disabled == true,
      all_reverse_sites: user.all_reverse_sites,
      reverse_site_ids: user.reverse_site_ids || [],
      token_scopes: user.token_scopes || []
    }
  end
end
