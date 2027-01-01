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
  authentication decisions. While the database is away the grant is read from
  `Proxy.SignInCopy`, if the Database offline mode is on.
  """

  alias Alternera.Accounts.Client
  alias Alternera.Proxy.SignInCopy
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
      asked(
        fn -> Client.fetch_granted_client(tenant_id, client_id) end,
        fn -> granted(active(tenant_id, client_id)) end
      )
    end)
  end

  def fetch(tenant_id, client_id),
    do: Client.fetch_granted_client(tenant_id, client_id)

  defp granted({:ok, %{pipelines_may_act_as: true}} = granted), do: granted
  defp granted(_not_granted), do: {:error, :not_found}

  @doc "`Client.fetch_active_client/2`, from the copy while the database is away."
  @spec fetch_active(binary() | nil, binary() | nil) :: {:ok, Client.t()} | {:error, :not_found}
  def fetch_active(tenant_id, client_id) do
    asked(
      fn -> Client.fetch_active_client(tenant_id, client_id) end,
      fn -> active(tenant_id, client_id) end
    )
  end

  # Both reads answer a failure as a client that is not there, so a refusal
  # counts only if the database still answers.
  defp asked(from_database, from_copy) do
    with false <- SignInCopy.answers?(),
         {:error, :not_found} = refused <- from_database.() do
      if SignInCopy.answers?(), do: from_copy.(), else: refused
    else
      true -> from_copy.()
      {:ok, client} -> {:ok, client}
    end
  end

  defp active(tenant_id, client_id) do
    case SignInCopy.active(SignInCopy.client(client_id)) do
      %{tenant_id: ^tenant_id} = client -> {:ok, client}
      _none -> {:error, :not_found}
    end
  end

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
