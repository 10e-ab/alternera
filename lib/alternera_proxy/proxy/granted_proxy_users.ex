defmodule AlterneraProxy.Proxy.GrantedProxyUsers do
  @moduledoc """
  The proxy user a pipeline's Request step calls the forward side as, when
  it is granted to pipelines (`ProxyUser.fetch_granted_proxy_user/2`):
  read once and cached per tenant and user (`TtlCache`) for
  `auth_cache_ttl_ms`, as the authentication decisions are.

  Every Request step call checks the grant (`ForwardCall`); without the
  cache that was a database read per call, the largest single cost of a
  call under load.

  Only a granted user is cached: a refusal reads again on the next call, so
  a user granted a moment later works at once.
  `Authenticator.invalidate_proxy_user_cache/1` drops a user's entries when
  the user changes (the grant taken away, deactivated, deleted), and
  `Authenticator.invalidate_tenant_cache/1` a tenant's when it is disabled
  or enabled, so either applies on the next call on this node; a read in
  flight when the change commits is not stored (`TtlCache`). Other nodes
  keep their entry until the TTL runs out, as they keep their
  authentication decisions.
  """

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Proxy.TtlCache
  alias AlterneraProxy.Settings.Defaults

  @table :proxy_granted_users_cache

  @doc "Creates the cache table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache, do: TtlCache.init(@table)

  @doc "`ProxyUser.fetch_granted_proxy_user/2`, cached."
  @spec fetch(binary() | nil, binary() | nil) :: {:ok, ProxyUser.t()} | {:error, :not_found}
  def fetch(tenant_id, proxy_user_id) when is_binary(tenant_id) and is_binary(proxy_user_id) do
    TtlCache.fetch(@table, {tenant_id, proxy_user_id}, Defaults.auth_cache_ttl_ms(), fn ->
      ProxyUser.fetch_granted_proxy_user(tenant_id, proxy_user_id)
    end)
  end

  def fetch(tenant_id, proxy_user_id),
    do: ProxyUser.fetch_granted_proxy_user(tenant_id, proxy_user_id)

  @doc "Drops the cached grant of one proxy user, in whichever tenant."
  @spec forget(String.t()) :: :ok
  def forget(proxy_user_id), do: TtlCache.match_delete(@table, {{:_, proxy_user_id}, :_, :_})

  @doc "Drops the cached grants of one tenant's proxy users."
  @spec forget_tenant(String.t()) :: :ok
  def forget_tenant(tenant_id), do: TtlCache.match_delete(@table, {{tenant_id, :_}, :_, :_})

  @doc "Drops every cached entry."
  @spec clear() :: :ok
  def clear, do: TtlCache.clear(@table)
end
