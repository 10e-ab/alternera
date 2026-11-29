defmodule Alternera.Proxy.RequestEnvironment do
  @moduledoc """
  The environment a request runs in: the signed-in proxy user's
  `environment_id` if it names one, else the reverse site's, else none
  (`nil`). A proxy user wins over a site, so a tester account reaches the
  same environment through any hostname, on either door.

  `HttpExchangeRecorder` stamps it on every exchange row it routes, and the
  exchange's execution rows copy it (`PipelineHook.exchange_outcome/1`), so
  Monitor and Executions can filter by it.

  Both ids are read once and cached (`TtlCache`) for `auth_cache_ttl_ms`,
  per proxy user and per site, as `CallerGroups` caches a user's groups.
  `Authenticator.invalidate_proxy_user_cache/1` drops a user's entry,
  `SiteCache.RefreshChange` a site's, and deleting an environment drops
  them all (the foreign keys set the ids to null). Other nodes keep their
  entries until the TTL runs out.

  Without the `environments` licence every request runs in none, whatever is
  stored. A failed read is logged and gives none for that request; nothing
  is cached, so the next request reads again.
  """

  require Logger

  alias Alternera.Licensing
  alias Alternera.Proxy.TtlCache
  alias Alternera.Settings.Defaults

  @table :proxy_request_environment_cache

  @doc "Creates the cache table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache, do: TtlCache.init(@table)

  @doc """
  The environment id for a request of proxy user `proxy_user_id` at reverse
  site `reverse_site_id` (either may be nil), or nil.
  """
  @spec resolve(String.t() | nil, String.t() | nil) :: String.t() | nil
  def resolve(proxy_user_id, reverse_site_id) do
    if (proxy_user_id || reverse_site_id) && Licensing.feature_enabled?(:environments) do
      cached(:proxy_users, proxy_user_id) || cached(:reverse_sites, reverse_site_id)
    end
  end

  @doc "Drops the cached environment of one proxy user."
  @spec forget_user(String.t()) :: :ok
  def forget_user(proxy_user_id), do: TtlCache.delete(@table, {:proxy_users, proxy_user_id})

  @doc "Drops the cached environment of one reverse site."
  @spec forget_site(String.t()) :: :ok
  def forget_site(site_id), do: TtlCache.delete(@table, {:reverse_sites, site_id})

  @doc "Drops every cached entry."
  @spec clear() :: :ok
  def clear, do: TtlCache.clear(@table)

  defp cached(_table, nil), do: nil

  defp cached(table, id) do
    case TtlCache.fetch(@table, {table, id}, Defaults.auth_cache_ttl_ms(), fn ->
           load(table, id)
         end) do
      {:ok, environment_id} -> environment_id
      :unread -> nil
    end
  end

  # Plain SQL: one column, read on the request path, and `ProxyUser` and
  # `ReverseSite` both carry it as a plain id.
  defp load(table, id) when table in [:proxy_users, :reverse_sites] do
    case Ecto.UUID.dump(id) do
      {:ok, raw} ->
        case Alternera.Repo.query(
               "SELECT environment_id FROM #{table} WHERE id = $1",
               [raw]
             ) do
          {:ok, %{rows: [[nil]]}} -> {:ok, nil}
          {:ok, %{rows: [[env]]}} -> {:ok, Ecto.UUID.load!(env)}
          {:ok, %{rows: []}} -> {:ok, nil}
          {:error, error} -> unread(table, id, error)
        end

      :error ->
        {:ok, nil}
    end
  rescue
    error -> unread(table, id, Exception.message(error))
  end

  defp unread(table, id, error) do
    Logger.error(
      "Could not read the environment of #{table} #{inspect(id)}; " <>
        "the request runs in none: #{inspect(error)}"
    )

    :unread
  end
end
