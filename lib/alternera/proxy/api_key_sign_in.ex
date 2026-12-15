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

  Keys are looked up by their SHA-256 and cached in the ETS table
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

  Each attempt at a site, with a key or a token minted from one
  (`key_by_id/4`), is counted for the client's page (`Proxy.ClientUse`): a
  key that signs in notes its last use (at most once a minute), as does a
  key the token endpoint takes (`resolve_client/2`); one turned off or past
  its end is a refusal `:key_ended`, one whose client may not sign in at
  the site `:site_not_allowed`, both with the address it came from when
  known; a key nobody has is counted for the tenant by its hash and
  address. The other refusals (a key of another tenant, a tenant turned
  off, a client turned off) are not counted for a client.

  The tenant's token endpoint takes a key as a client secret through
  `resolve_client/2`, and a token it minted names its key, which
  `key_by_id/4` checks at sign-in, so revoking a key stops its tokens
  within the same cache lifetime. Those are cached under `{:key_id, id}`
  in the same table.
  """

  require Logger
  require Ash.Query

  alias Alternera.Accounts.ClientApiKey
  alias Alternera.HeaderUtils
  alias Alternera.Proxy.ClientUse
  alias Alternera.Proxy.TtlCache
  alias Alternera.Settings.Defaults

  @table :proxy_api_key_sign_in

  @typedoc "What the request carries once signed in, merged into `auth_info`."
  @type identity :: %{
          method: :api_key,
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
        case resolve(key, reverse, tenant_id, Map.get(reverse, :key_lookup_gate)) do
          {:ok, identity} -> {:ok, identity, header}
          {:error, detail} -> {:error, detail}
          {:unavailable, detail} -> {:unavailable, detail}
        end
    end
  end

  @doc "The header a site's API key is read from, lower case."
  @spec key_header(map()) :: String.t()
  def key_header(reverse), do: Map.get(reverse, :api_key_header) || "authorization"

  @doc "Whether `headers` present an API key in the site's key header."
  @spec presents_key?(map(), [{String.t(), String.t()}]) :: boolean()
  def presents_key?(reverse, headers), do: presented_key(headers, key_header(reverse)) != nil

  @doc "Drops the cached keys of one client."
  @spec forget_user(String.t()) :: :ok
  def forget_user(client_id),
    do: TtlCache.match_delete(@table, {:_, %{client_id: client_id}, :_})

  @doc "Drops the cached keys of every client of one tenant."
  @spec forget_tenant(String.t()) :: :ok
  def forget_tenant(tenant_id),
    do: TtlCache.match_delete(@table, {:_, %{tenant_id: tenant_id}, :_})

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
    hash = ClientApiKey.hash(key)

    with {:ok, entry} <- cached(hash),
         :ok <- usable(entry, nil, tenant_id) do
      ClientUse.key_used(entry.key_id)
      {:ok, client(entry)}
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

  defp resolve(key, reverse, tenant_id, gate) do
    hash = ClientApiKey.hash(key)

    address = Map.get(reverse, :client_ip)

    with {:ok, entry} <- counted(cached(hash, gate), {:hash, hash}, tenant_id, nil, address),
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
         method: :api_key,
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

  # Keyed by the key's hash, or by `{:key_id, id}` for a token's key.
  # `gate`, when given, is asked before a key never seen is read from the
  # database (`ReverseSignIn.check_blocked/4`: a blocked address gets a few
  # such reads a second); refused, the key counts as unknown. A key that
  # signed in before keeps its row past the TTL until a write drops it
  # (`TtlCache.member?/2`), and is read again without asking: an attacker
  # spending the budget on unknown keys cannot lock out a client whose
  # entry just expired, and the read still sees a revocation.
  defp cached(cache_key, gate \\ nil) do
    TtlCache.fetch(@table, cache_key, Defaults.client_api_key_cache_ttl_ms(), fn ->
      if is_nil(gate) or TtlCache.member?(@table, cache_key) or gate.(),
        do: load(cache_key),
        else: {:error, "unknown key"}
    end)
  end

  defp key_query({:key_id, id}), do: Ash.Query.filter(ClientApiKey, id == ^id)
  defp key_query(hash), do: Ash.Query.filter(ClientApiKey, key_hash == ^hash)

  defp load(cache_key) do
    cache_key
    |> key_query()
    |> Ash.Query.load(client: [:tenant])
    |> Ash.read(actor: Alternera.SystemActor.new(), authorize?: false)
    |> case do
      {:ok, [key]} ->
        {:ok, entry_of(key)}

      {:ok, []} ->
        {:error, "unknown key"}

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
