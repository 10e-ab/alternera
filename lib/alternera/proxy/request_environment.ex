defmodule Alternera.Proxy.RequestEnvironment do
  @moduledoc """
  The environment a request runs in: the signed-in client's
  `environment_id` if it names one, else the reverse site's, else none
  (`nil`). A client wins over a site, so a tester account reaches the
  same environment through any hostname, on either door.

  The doors put it on the request's `auth_info` after sign-in (`put/2`),
  where the pipeline reads it for its variables
  (`Pipelines.TenantVars.environment/1`) and the codecs pass it to the
  recording. `HttpExchangeRecorder` stamps it on every exchange row it
  routes (resolving it itself for a row whose context does not carry it),
  and the exchange's execution rows copy it
  (`PipelineHook.exchange_outcome/1`), so Monitor and Executions can filter
  by it.

  Both ids are read once and cached (`TtlCache`) for `auth_cache_ttl_ms`,
  per client and per site, as `ClientGroups` caches a user's groups.
  `Authenticator.invalidate_client_cache/1` drops a user's entry,
  `SiteCache.RefreshChange` a site's, and deleting an environment drops
  them all (the foreign keys set the ids to null). Other nodes keep their
  entries until the TTL runs out.

  Without the `environments` licence a request runs only in the tenant's
  built-in Saved environment (`Testing.Environment`'s `builtin`), the one
  that follows saves: any other stored choice counts as none. A failed read is logged and gives none for that request; nothing
  is cached, so the next request reads again.
  """

  require Logger

  alias Alternera.Licensing
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.TtlCache
  alias Alternera.Settings.Defaults

  @table :proxy_request_environment_cache

  @doc "Creates the cache table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache, do: TtlCache.init(@table)

  @doc """
  The environment id for a request of client `client_id` at reverse
  site `reverse_site_id` (either may be nil), or nil.
  """
  @spec resolve(String.t() | nil, String.t() | nil) :: String.t() | nil
  def resolve(client_id, reverse_site_id) do
    if client_id || reverse_site_id do
      licensed? = Licensing.feature_enabled?(:environments)

      usable(cached(:clients, client_id), licensed?) ||
        usable(cached(:reverse_sites, reverse_site_id), licensed?)
    end
  end

  # Any environment with the licence; without it, Saved alone.
  defp usable({environment_id, builtin?}, licensed?) when licensed? or builtin?,
    do: environment_id

  defp usable(_stored, _licensed?), do: nil

  @doc """
  `auth_info` with the request's environment as `environment_id`, set on
  every request after sign-in so a connection's `auth_info` never carries
  an earlier request's: the client's `auth_info` names, else the site
  `site_id`'s (`resolve/2`). A Request step's call (`Proxy.ForwardCall`)
  arrives with `inherited_environment: true` and keeps the environment of
  the request that made it; an auth profile's token fetch
  (`auth_info.token_fetch`, `Proxy.InternalAuth`) runs in the environment
  whose token it fetches, and a replay in the one its sender chose
  (`auth_info.chosen_environment`, none for nil; without the
  `environments` licence only Saved). A nil `auth_info` with none stays nil.

  The pipeline reads it from there (`Pipelines.TenantVars.environment/1`),
  and the recording from the codecs' recording context.
  """
  @spec put(map() | nil, String.t() | nil) :: map() | nil
  # A simulated request's is its run's (`Proxy.Simulated.put/2`).
  def put(%{simulation: %{environment_id: environment_id}} = auth_info, _site_id),
    do: Map.put(auth_info, :environment_id, environment_id)

  def put(%{inherited_environment: true} = auth_info, _site_id), do: auth_info

  def put(%{token_fetch: %{environment_id: environment_id}} = auth_info, _site_id),
    do: Map.put(auth_info, :environment_id, environment_id)

  def put(%{chosen_environment: %{id: environment_id}} = auth_info, _site_id) do
    if environment_id &&
         (Licensing.feature_enabled?(:environments) or builtin?(environment_id)),
       do: Map.put(auth_info, :environment_id, environment_id),
       else: Map.delete(auth_info, :environment_id)
  end

  def put(auth_info, site_id) do
    case resolve(client_id(auth_info), site_id) do
      nil when is_nil(auth_info) -> nil
      environment_id -> Map.put(auth_info || %{}, :environment_id, environment_id)
    end
  end

  @doc """
  `auth_info` without the environment `put/2` set for the request before:
  a keep-alive connection calls it before reading the next head, so a
  request refused before `put/2` is not recorded in the last one's. An
  environment the connection itself carries (a Request step's call, a
  token fetch, a replay's choice) stays.

  The draft an `Alternera-Draft` header named (`Proxy.DraftCall`) goes the
  same way, and stays for the same connections: it belongs to one request.
  So does the simulation run it belongs to (`Proxy.Simulated`), on every
  connection.
  """
  @spec forget(map() | nil) :: map() | nil
  def forget(%{simulation: _} = auth_info),
    do: auth_info |> Map.delete(:simulation) |> forget()

  def forget(%{inherited_environment: true} = auth_info), do: auth_info
  def forget(%{token_fetch: %{environment_id: _}} = auth_info), do: auth_info
  def forget(%{chosen_environment: %{id: _}} = auth_info), do: auth_info

  def forget(%{} = auth_info) do
    case auth_info |> Map.delete(:environment_id) |> DraftCall.forget() do
      ^auth_info -> auth_info
      empty when map_size(empty) == 0 -> nil
      rest -> rest
    end
  end

  def forget(nil), do: nil

  @doc "The environment `put/2` set on `auth_info`, or nil."
  @spec of(map() | nil) :: String.t() | nil
  def of(%{environment_id: environment_id}) when is_binary(environment_id), do: environment_id
  def of(_auth_info), do: nil

  @doc """
  `{:ok, environment_id}` (nil for none) once `put/2` set it on
  `auth_info`, `:error` before: what a recording context carries, so the
  recorder resolves only a request refused before it was set.
  """
  @spec fetch(map() | nil) :: {:ok, String.t() | nil} | :error
  def fetch(%{} = auth_info), do: Map.fetch(auth_info, :environment_id)
  def fetch(_auth_info), do: :error

  defp client_id(%{client_id: id}) when is_binary(id) and id != "", do: id
  defp client_id(_auth_info), do: nil

  @doc "Drops the cached environment of one client."
  @spec forget_user(String.t()) :: :ok
  def forget_user(client_id), do: TtlCache.delete(@table, {:clients, client_id})

  @doc "Drops the cached environment of one reverse site after a change to it."
  @spec forget_site(String.t()) :: :ok
  def forget_site(site_id) do
    forget_site_here(site_id)
    SignInCopy.changed({:site, site_id})
  end

  @doc "Drops what this node has cached of one reverse site."
  @spec forget_site_here(String.t()) :: :ok
  def forget_site_here(site_id), do: TtlCache.delete(@table, {:reverse_sites, site_id})

  @doc "Drops every cached entry."
  @spec clear() :: :ok
  def clear, do: TtlCache.clear(@table)

  @doc """
  Whether environment `environment_id` is its tenant's built-in Saved
  environment, read once and cached like the rest. False for one that is
  gone or could not be read (logged).
  """
  @spec builtin?(String.t()) :: boolean()
  def builtin?(environment_id) when is_binary(environment_id),
    do: match?({_id, true}, cached(:environments, environment_id))

  defp cached(_table, nil), do: nil

  defp cached(table, id) do
    case TtlCache.fetch(@table, {table, id}, Defaults.auth_cache_ttl_ms(), fn ->
           load(table, id)
         end) do
      {:ok, stored} -> stored
      :unread -> nil
    end
  end

  # Plain SQL, read on the request path: the environment id
  # `Client` and `ReverseSite` both carry as a plain id, with whether it
  # is Saved; for an environment, whether it is Saved. `{id, builtin?}`,
  # nil for none.
  defp load(table, id) when table in [:clients, :reverse_sites, :environments] do
    case Ecto.UUID.dump(id) do
      {:ok, raw} ->
        case SignInCopy.read(
               fn -> Alternera.Repo.query(query(table), [raw]) end,
               fn -> {:ok, %{rows: copied(table, id)}} end
             ) do
          {:ok, %{rows: [[nil, _builtin]]}} -> {:ok, nil}
          {:ok, %{rows: [[env, builtin]]}} -> {:ok, {Ecto.UUID.load!(env), builtin == true}}
          {:ok, %{rows: []}} -> {:ok, nil}
          {:error, error} -> unread(table, id, error)
        end

      :error ->
        {:ok, nil}
    end
  rescue
    error -> unread(table, id, Exception.message(error))
  end

  # The row `query/1` reads, from the copy.
  defp copied(:environments, id), do: environment_row(id)

  defp copied(table, id) do
    case SignInCopy.environment_id(table, id) do
      nil -> [[nil, nil]]
      environment_id -> environment_row(environment_id)
    end
  end

  defp environment_row(id) do
    case SignInCopy.environment(id) do
      nil -> []
      %{builtin: builtin} -> [[Ecto.UUID.dump!(id), builtin]]
    end
  end

  defp query(:environments), do: "SELECT id, builtin FROM environments WHERE id = $1"

  defp query(table) do
    "SELECT r.environment_id, e.builtin FROM #{table} r " <>
      "LEFT JOIN environments e ON e.id = r.environment_id WHERE r.id = $1"
  end

  defp unread(table, id, error) do
    Logger.error(
      "Could not read the environment of #{table} #{inspect(id)}; " <>
        "the request runs in none: #{inspect(error)}"
    )

    :unread
  end
end
