defmodule AlterneraProxy.Proxy.CallerGroups do
  @moduledoc """
  The groups of the proxy user a request authenticated as, for the
  `caller_group` condition (`Matching.Conditions`).

  `stamp/1` puts them into the request's `auth_info` under `:groups`, once,
  before pipelines are matched (`Pipelines.Engine.apply_pipelines/3`). The
  doors that build `auth_info` do not carry them: there are several of them
  (`Authenticator`, `SecureIngress`'s certificate and relay paths, the
  HTTP/2 handler), and a request's groups are needed only where pipelines
  run.

  The groups are read from `ProxyUser` and cached per proxy user (`TtlCache`)
  for `auth_cache_ttl_ms`, as the authentication decisions are.
  `Authenticator.invalidate_proxy_user_cache/1` drops a user's entry when the
  user changes, so a group taken away applies on the next request on this
  node. Other nodes keep their entry until the TTL runs out, as they keep
  their authentication decisions.

  Without the `client_auth` licence every caller has no groups, so a
  `caller_group` condition matches nothing (and a negated one everything),
  whatever is stored.

  A failed read is logged and gives no groups for that request; nothing is
  cached, so the next request reads again.
  """

  require Logger

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.TtlCache
  alias AlterneraProxy.Settings.Defaults

  @table :proxy_caller_groups_cache

  @doc "Creates the cache table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache, do: TtlCache.init(@table)

  @doc """
  `request` with `auth_info.groups` set: the groups of its proxy user, `[]`
  when it authenticated as none or the licence is off. A request whose
  `auth_info` already carries `:groups` is returned as it is.
  """
  @spec stamp(map()) :: map()
  def stamp(%{auth_info: %{groups: groups}} = request) when is_list(groups), do: request

  def stamp(%{auth_info: %{} = auth_info} = request) do
    groups =
      case auth_info do
        %{proxy_user_id: id} when is_binary(id) -> groups_for(id)
        _ -> []
      end

    %{request | auth_info: Map.put(auth_info, :groups, groups)}
  end

  def stamp(request), do: request

  @doc "The groups of proxy user `proxy_user_id`, `[]` without the `client_auth` licence."
  @spec groups_for(String.t()) :: [String.t()]
  def groups_for(proxy_user_id) when is_binary(proxy_user_id) do
    if Licensing.feature_enabled?(:client_auth), do: cached(proxy_user_id), else: []
  end

  @doc "Drops the cached groups of one proxy user."
  @spec forget(String.t()) :: :ok
  def forget(proxy_user_id), do: TtlCache.delete(@table, proxy_user_id)

  @doc "Drops every cached entry."
  @spec clear() :: :ok
  def clear, do: TtlCache.clear(@table)

  defp cached(proxy_user_id) do
    case TtlCache.fetch(@table, proxy_user_id, Defaults.auth_cache_ttl_ms(), fn ->
           load(proxy_user_id)
         end) do
      {:ok, groups} -> groups
      :unread -> []
    end
  end

  defp load(proxy_user_id) do
    case Ash.get(ProxyUser, proxy_user_id,
           actor: AlterneraProxy.SystemActor.new(),
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %ProxyUser{groups: groups}} ->
        {:ok, groups}

      {:ok, nil} ->
        {:ok, []}

      {:error, error} ->
        Logger.error(
          "Could not read the groups of proxy user #{proxy_user_id}; " <>
            "the request has none: #{inspect(error)}"
        )

        :unread
    end
  rescue
    error ->
      Logger.error(
        "Could not read the groups of proxy user #{inspect(proxy_user_id)}; " <>
          "the request has none: #{Exception.message(error)}"
      )

      :unread
  end
end
