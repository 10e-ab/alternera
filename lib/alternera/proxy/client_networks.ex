defmodule Alternera.Proxy.ClientNetworks do
  @moduledoc """
  Whether a signed-in client may call from the client address of the
  request: the client's `allowed_networks` (`Accounts.Client`), IP
  addresses and CIDR blocks (`Alternera.IpBlock`). Empty, the client may
  call from anywhere.

  It is the second layer over every sign-in method: whatever named the client
  (an API key, a JWT, a token of the tenant's token endpoint, a client
  certificate, a password, a reserved address), a set list is checked
  after it, at a reverse site (`Proxy.ReverseSignIn`), at the forward proxy
  port (`Proxy.Authenticator`, `Proxy.SecureIngress`) and at the token
  endpoint (`AlterneraWeb.TokenController`). A refusal is 403: the
  credential was right, so it is not counted as a guess
  (`Proxy.AuthRateLimiter`).

  The lists, the reverse sites the client may sign in at (`site_allowed/2`)
  and its sign-in methods (`methods/1`) are cached per user in the ETS table `:proxy_client_networks`
  for `client_api_key_cache_ttl_ms`, as the API keys are, and dropped by
  `forget_user/1` and `clear/0` with the other sign-in caches
  (`Authenticator.invalidate_client_cache/1`, which every change to a
  client reaches). A failed read is logged and refuses the request as
  `{:unavailable, detail}`: the proxy could not check the address, and an
  unchecked restriction must not let the request through. With the Database
  offline mode on, `Proxy.SignInCopy` answers while the database is away.
  """

  require Logger
  require Ash.Query

  alias Alternera.Accounts.Client
  alias Alternera.IpBlock
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.TtlCache
  alias Alternera.Settings.Defaults

  @table :proxy_client_networks

  @doc "Creates the cache table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache, do: TtlCache.init(@table)

  @doc """
  Whether client `client_id` may call from `client_ip` (a string or
  an `:inet` tuple): `:ok` when its list is empty or holds the address,
  `{:error, detail}` when it does not, `{:unavailable, detail}` when the
  list could not be read. A request with no client (`nil`) has no list.
  """
  @spec check(String.t() | nil, String.t() | :inet.ip_address() | nil) ::
          :ok | {:error, String.t()} | {:unavailable, String.t()}
  def check(nil, _client_ip), do: :ok

  def check(client_id, client_ip) do
    case entry(client_id) do
      {:ok, %{blocks: blocks}} -> check_blocks(blocks, client_ip)
      {:unavailable, _detail} = unavailable -> unavailable
    end
  end

  defp check_blocks([], _client_ip), do: :ok

  defp check_blocks([:none], _client_ip),
    do: {:error, "the client's allowed networks hold no usable entry"}

  defp check_blocks(blocks, client_ip) do
    if IpBlock.member?(client_ip, blocks),
      do: :ok,
      else: {:error, "#{address(client_ip)} is outside the client's allowed networks"}
  end

  @doc """
  The sign-in methods of client `client_id` and how they combine
  (`auth_methods`, `auth_match`), from the same cached entry: for the
  reverse door's own policy (`Proxy.ReverseSignIn`). An unknown user has
  none.
  """
  @spec methods(String.t()) :: {:ok, [atom()], :any | :all} | {:unavailable, String.t()}
  def methods(client_id) do
    case entry(client_id) do
      {:ok, %{methods: methods, match: match}} -> {:ok, methods, match}
      {:unavailable, _detail} = unavailable -> unavailable
    end
  end

  @doc """
  Whether client `client_id` may sign in at the reverse site
  `site_id` (`all_reverse_sites`, or the site in `reverse_site_ids`), from
  the same cached entry: for a sign-in method that names no key, as the
  client address does (`Proxy.ReverseSignIn`). False for an unknown user.
  """
  @spec site_allowed(String.t(), String.t()) :: boolean() | {:unavailable, String.t()}
  def site_allowed(client_id, site_id) do
    case entry(client_id) do
      {:ok, %{all_reverse_sites: true}} -> true
      {:ok, %{reverse_site_ids: ids}} -> site_id in ids
      {:unavailable, _detail} = unavailable -> unavailable
    end
  end

  defp address(ip) when is_tuple(ip), do: ip |> :inet.ntoa() |> List.to_string()
  defp address(nil), do: "an unknown address"
  defp address(ip), do: ip

  @doc "Drops the cached list of one client."
  @spec forget_user(String.t()) :: :ok
  def forget_user(client_id), do: TtlCache.delete(@table, client_id)

  @doc "Drops every cached list."
  @spec clear() :: :ok
  def clear, do: TtlCache.clear(@table)

  defp entry(client_id) do
    TtlCache.fetch(@table, client_id, Defaults.client_api_key_cache_ttl_ms(), fn ->
      load(client_id)
    end)
  end

  defp load(client_id) do
    Client
    |> Ash.Query.filter(id == ^client_id)
    |> Ash.Query.select([
      :id,
      :allowed_networks,
      :all_reverse_sites,
      :reverse_site_ids,
      :auth_methods,
      :auth_match
    ])
    |> then(fn query ->
      SignInCopy.read(
        fn -> Ash.read(query, actor: Alternera.SystemActor.new(), authorize?: false) end,
        fn -> {:ok, List.wrap(SignInCopy.client(client_id))} end
      )
    end)
    |> case do
      {:ok, users} ->
        entry =
          case users do
            [user] ->
              %{
                blocks: parse(user.allowed_networks || [], client_id),
                all_reverse_sites: user.all_reverse_sites == true,
                reverse_site_ids: user.reverse_site_ids || [],
                methods: user.auth_methods || [],
                match: user.auth_match || :any
              }

            [] ->
              %{
                blocks: [],
                all_reverse_sites: false,
                reverse_site_ids: [],
                methods: [],
                match: :any
              }
          end

        {:ok, entry}

      {:error, error} ->
        Logger.error(
          "Could not read the allowed networks of client #{client_id}; " <>
            "refused: #{inspect(error)}"
        )

        {:unavailable, "allowed networks lookup failed"}
    end
  rescue
    error ->
      Logger.error(
        "Could not read the allowed networks of client #{client_id}; " <>
          "refused: #{Exception.message(error)}"
      )

      {:unavailable, "allowed networks lookup failed"}
  end

  # Entries are stored canonical (`Accounts.Changes.NormalizeAllowedNetworks`);
  # one that no longer parses is logged and kept out, which narrows the list
  # rather than widening it. A list whose every entry fails stays a
  # restriction: it allows nothing.
  defp parse(entries, client_id) do
    blocks =
      Enum.flat_map(entries, fn entry ->
        case IpBlock.parse(entry) do
          {:ok, block} ->
            [block]

          {:error, reason} ->
            Logger.error("Client #{client_id}: allowed network ignored: #{reason}")
            []
        end
      end)

    if blocks == [] and entries != [], do: [:none], else: blocks
  end
end
