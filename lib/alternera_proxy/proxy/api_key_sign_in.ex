defmodule AlterneraProxy.Proxy.ApiKeySignIn do
  @moduledoc """
  Signs a request in at a reverse site with an API key
  (`Accounts.ProxyUserApiKey`), for `Proxy.ReverseSignIn`, which applies the
  site's policy.

  The key is read from the site's `api_key_header`, or else from
  `Authorization` as `Bearer <key>` (the scheme in any case). Only a value
  that starts with `alternera_ck_` counts as a key presented: under
  `:optional` another bearer token, meant for the upstream, goes on as it
  came.

  A key signs in when it is known, active, not past `expires_at`, its proxy
  user is active and of the site's tenant, that tenant is enabled, and the
  user may sign in at the site (`all_reverse_sites`, or the site in
  `reverse_site_ids`).

  Keys are looked up by their SHA-256 and cached in the ETS table
  `:proxy_api_key_sign_in` for `client_api_key_cache_ttl_ms` (30 seconds by
  default): shorter than the forward door's `auth_cache_ttl_ms`, because
  that is how long another node keeps signing in a revoked key. `forget_user/1`
  (through `Authenticator.invalidate_proxy_user_cache/1`, which every change
  to a proxy user or one of its keys reaches) and `forget_tenant/1` drop
  entries, so a revoked key stops on the next request on this node. A key
  that is not found is not cached: the table holds only keys that exist.
  A failed read is logged and refuses the request as `{:unavailable,
  detail}`: the proxy could not check the key, which is not the caller's
  failure, so `Proxy.ReverseSignIn` does not count it against the address.

  The tenant's token endpoint takes a key as a client secret through
  `resolve_client/2`, and a token it minted names its key, which
  `key_by_id/3` checks at sign-in, so revoking a key stops its tokens
  within the same cache lifetime. Those are cached under `{:key_id, id}`
  in the same table.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyUserApiKey
  alias AlterneraProxy.Settings.Defaults

  @table :proxy_api_key_sign_in

  @typedoc "What the request carries once signed in, merged into `auth_info`."
  @type identity :: %{
          method: :api_key,
          proxy_user_id: String.t(),
          display_name: String.t(),
          tenant_id: String.t(),
          api_key_id: String.t()
        }

  @doc "Creates the cache table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache do
    if :ets.info(@table, :size) == :undefined do
      :ets.new(@table, [:set, :public, :named_table, {:read_concurrency, true}])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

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
        case resolve(key, reverse.site_id, tenant_id) do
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

  @doc "Drops the cached keys of one proxy user."
  @spec forget_user(String.t()) :: :ok
  def forget_user(proxy_user_id) do
    if table?(), do: :ets.match_delete(@table, {:_, %{proxy_user_id: proxy_user_id}, :_})
    :ok
  end

  @doc "Drops the cached keys of every proxy user of one tenant."
  @spec forget_tenant(String.t()) :: :ok
  def forget_tenant(tenant_id) do
    if table?(), do: :ets.match_delete(@table, {:_, %{tenant_id: tenant_id}, :_})
    :ok
  end

  @doc "Drops every cached key."
  @spec clear() :: :ok
  def clear do
    if table?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  # The key the request presents in `header`, or nil. From Authorization only
  # a Bearer credential is read; from any header only a value carrying the
  # key prefix counts, so another credential is never taken for a bad key.
  defp presented_key(headers, header) do
    prefix = ProxyUserApiKey.key_prefix()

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
      [scheme, token] -> if String.downcase(scheme) == "bearer", do: String.trim(token)
      _ -> nil
    end
  end

  @typedoc "A key and its proxy user, as the token endpoint and token sign-in read them."
  @type client :: %{
          key_id: String.t(),
          proxy_user_id: String.t(),
          display_name: String.t(),
          tenant_id: String.t(),
          token_scopes: [String.t()],
          all_reverse_sites: boolean(),
          reverse_site_ids: [String.t()]
        }

  @doc """
  The key `key` as a client secret at tenant `tenant_id`'s token endpoint:
  the key and its proxy user when the key is known, active, not expired, its
  user active and of the tenant, and the tenant enabled. The sites the user
  may sign in at are the caller's to check.
  """
  @spec resolve_client(String.t(), String.t()) ::
          {:ok, client()} | {:error, String.t()} | {:unavailable, String.t()}
  def resolve_client(key, tenant_id) when is_binary(key) do
    hash = ProxyUserApiKey.hash(key)

    with {:ok, entry} <- cached(hash),
         :ok <- usable(entry, nil, tenant_id) do
      {:ok, client(entry)}
    end
  end

  @doc """
  The key with id `key_id`, which a token names, checked as `attempt/3`
  checks a presented key at the site `site_id` of tenant `tenant_id`.
  """
  @spec key_by_id(String.t(), String.t(), String.t()) ::
          {:ok, client()} | {:error, String.t()} | {:unavailable, String.t()}
  def key_by_id(key_id, site_id, tenant_id) when is_binary(key_id) do
    with {:ok, entry} <- cached({:key_id, key_id}),
         :ok <- usable(entry, site_id, tenant_id) do
      {:ok, client(entry)}
    end
  end

  defp client(entry) do
    Map.take(entry, [
      :key_id,
      :proxy_user_id,
      :display_name,
      :tenant_id,
      :token_scopes,
      :all_reverse_sites,
      :reverse_site_ids
    ])
  end

  defp resolve(key, site_id, tenant_id) do
    hash = ProxyUserApiKey.hash(key)

    with {:ok, entry} <- cached(hash),
         :ok <- usable(entry, site_id, tenant_id) do
      {:ok,
       %{
         method: :api_key,
         proxy_user_id: entry.proxy_user_id,
         display_name: entry.display_name,
         tenant_id: entry.tenant_id,
         api_key_id: entry.key_id
       }}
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
        {:error, "key #{entry.key_id}: proxy user inactive"}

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
  defp cached(cache_key) do
    now = System.monotonic_time(:millisecond)

    case table?() && :ets.lookup(@table, cache_key) do
      [{^cache_key, entry, expires_at}] when expires_at > now -> {:ok, entry}
      _ -> load(cache_key, now)
    end
  end

  defp key_query({:key_id, id}), do: Ash.Query.filter(ProxyUserApiKey, id == ^id)
  defp key_query(hash), do: Ash.Query.filter(ProxyUserApiKey, key_hash == ^hash)

  defp load(cache_key, now) do
    cache_key
    |> key_query()
    |> Ash.Query.load(proxy_user: [:tenant])
    |> Ash.read(actor: AlterneraProxy.SystemActor.new(), authorize?: false)
    |> case do
      {:ok, [key]} ->
        entry = entry_of(key)

        if table?(),
          do:
            :ets.insert(@table, {cache_key, entry, now + Defaults.client_api_key_cache_ttl_ms()})

        {:ok, entry}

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

  defp entry_of(%ProxyUserApiKey{proxy_user: user} = key) do
    %{
      key_id: key.id,
      key_active: key.active,
      expires_at: key.expires_at,
      proxy_user_id: user.id,
      display_name: user.display_name,
      tenant_id: user.tenant_id,
      user_active: user.active,
      tenant_disabled: user.tenant.disabled == true,
      all_reverse_sites: user.all_reverse_sites,
      reverse_site_ids: user.reverse_site_ids || [],
      token_scopes: user.token_scopes || []
    }
  end

  defp table?, do: :ets.info(@table, :size) != :undefined
end
