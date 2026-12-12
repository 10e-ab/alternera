defmodule Alternera.Proxy.GrantedClients do
  @moduledoc """
  The client a pipeline's Request step calls the forward side as, when
  it is granted to pipelines (`Client.fetch_granted_client/2`):
  read once and cached per tenant and user (`TtlCache`) for
  `auth_cache_ttl_ms`, as the authentication decisions are.

  Every Request step call checks the grant (`ForwardCall`); without the
  cache that was a database read per call, the largest single cost of a
  call under load.

  Only a granted user is cached: a refusal reads again on the next call, so
  a user granted a moment later works at once.
  `Authenticator.invalidate_client_cache/1` drops a user's entries when
  the user changes (the grant taken away, deactivated, deleted), and
  `Authenticator.invalidate_tenant_cache/1` a tenant's when it is disabled
  or enabled, so either applies on the next call on this node; a read in
  flight when the change commits is not stored (`TtlCache`). Other nodes
  keep their entry until the TTL runs out, as they keep their
  authentication decisions.
  """

  alias Alternera.Accounts.Client
  alias Alternera.Proxy.TtlCache
  alias Alternera.Settings.Defaults

  @table :proxy_granted_users_cache

  @doc "Creates the cache table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache, do: TtlCache.init(@table)

  @doc "`Client.fetch_granted_client/2`, cached."
  @spec fetch(binary() | nil, binary() | nil) :: {:ok, Client.t()} | {:error, :not_found}
  def fetch(tenant_id, client_id) when is_binary(tenant_id) and is_binary(client_id) do
    TtlCache.fetch(@table, {tenant_id, client_id}, Defaults.auth_cache_ttl_ms(), fn ->
      Client.fetch_granted_client(tenant_id, client_id)
    end)
  end

  def fetch(tenant_id, client_id),
    do: Client.fetch_granted_client(tenant_id, client_id)

  @doc "Drops the cached grant of one client, in whichever tenant."
  @spec forget(String.t()) :: :ok
  def forget(client_id), do: TtlCache.match_delete(@table, {{:_, client_id}, :_, :_})

  @doc "Drops the cached grants of one tenant's clients."
  @spec forget_tenant(String.t()) :: :ok
  def forget_tenant(tenant_id), do: TtlCache.match_delete(@table, {{tenant_id, :_}, :_, :_})

  @doc "Drops every cached entry."
  @spec clear() :: :ok
  def clear, do: TtlCache.clear(@table)
end
