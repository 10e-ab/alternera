defmodule Alternera.Resources.Cache do
  @moduledoc """
  Pipeline and Lua lookups of resource records by lookup key (spec 069,
  FR-032, research R11).

  `lookup/3` answers `{:ok, record}` (the record's public attributes as a
  JSON-ready map with string keys), `:not_found`, or `{:error, reason}`.

  **Caching is the resource's choice.** A resource with `cache` on keeps
  this node's copy in ETS, keyed `{tenant, resource, key}`, for the
  resource's `ttl_ms`; a key with no record is remembered as `:not_found`
  too. A resource without it reads the database on every lookup. When the
  read fails, a copy that has expired but is still here is answered (and the
  failure logged): a rate from before an outage is better than none. While the
  database is offline (`Repo.waits_for_connection?/0`) such a copy is answered
  without a read, and without one the lookup fails at once, unless the resources
  have a database of their own.

  **Invalidation.** Every committed write of a cached resource reaches
  `changed/3` (through `Alternera.Resources.Host`), which drops the key
  here at once and on every other node through PubSub (topic
  `"resources:changes"`); `:all` drops every key of the resource for the
  tenant, which a bulk write sends once. The TTL bounds how stale a copy can
  be when a broadcast is lost.

  **Stale loads.** A lookup takes the resource's generation (per tenant)
  before it reads the database and keeps what it read only while no drop
  has bumped it since, so a read that started before a write cannot put the
  old record back after the write's drop.

  Lookups run as the system: the step and Lua check the licence themselves.
  The copy holds at most #{50_000} entries; when it is full the expired go
  first, then the whole copy. Every load error is logged.
  """

  use GenServer

  require Logger

  alias Alternera.Repo
  alias Alternera.Resource.Repo, as: ResourceRepo
  alias Alternera.Resources.Records
  alias Alternera.Resources.Registry
  alias Alternera.StepWait

  @entries :alternera_resource_cache
  @generations :alternera_resource_cache_generations
  @topic "resources:changes"
  @max_entries 50_000
  @system %{system: true}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The PubSub topic of the drops."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc """
  The record of resource `name` (`"<package>.<resource>"`) whose lookup key
  is `key`, in `tenant_id`.
  """
  @spec lookup(String.t(), String.t(), term()) :: {:ok, map()} | :not_found | {:error, term()}
  def lookup(tenant_id, name, key) do
    with {:ok, entry} <- entry(name) do
      key = to_string(key)

      case entry.cache do
        nil -> read(entry, tenant_id, key)
        %{ttl_ms: ttl} -> cached(entry, tenant_id, key, ttl)
      end
    end
  end

  @doc """
  A record of `name` changed in `tenant_id`: drops `key` (or, for `:all`,
  every key of the resource in the tenant) here and on every other node.
  """
  @spec changed(String.t(), String.t(), term()) :: :ok
  def changed(tenant_id, name, key) do
    what = what(tenant_id, name, key)
    drop_here(what)
    broadcast(what)
  end

  # -- lookups ------------------------------------------------------------------

  defp entry(name) do
    case Registry.get(name) do
      nil -> {:error, :unknown_resource}
      %{lookup_key: nil} -> {:error, :no_lookup_key}
      entry -> {:ok, entry}
    end
  end

  defp cached(entry, tenant_id, key, ttl) do
    cache_key = {tenant_id, entry.name, key}
    now = now_ms()

    case lookup_table(@entries, cache_key) do
      [{^cache_key, value, expires}] when expires > now ->
        value

      none_or_expired ->
        if Repo.waits_for_connection?(),
          do: read_and_keep(entry, cache_key, ttl, none_or_expired),
          else: offline(entry, cache_key, ttl, none_or_expired)
    end
  end

  defp offline(entry, {tenant_id, name, key} = cache_key, ttl, none_or_expired) do
    case {own_database?(), none_or_expired} do
      {true, _none_or_expired} ->
        read_and_keep(entry, cache_key, ttl, none_or_expired)

      {false, [{_key, value, _expires}]} ->
        value

      {false, []} ->
        Logger.error(
          "Resource lookup of #{name} #{inspect(key)} in tenant #{tenant_id} failed: the database is offline"
        )

        {:error, :database_offline}
    end
  end

  defp own_database? do
    place = &(&1.config() |> Keyword.take([:hostname, :port, :database]) |> Enum.sort())
    ResourceRepo.get_dynamic_repo() == ResourceRepo and place.(ResourceRepo) != place.(Repo)
  end

  defp read_and_keep(entry, {tenant_id, _name, key} = cache_key, ttl, none_or_expired) do
    token = generation({tenant_id, entry.name})
    value = read(entry, tenant_id, key)
    if value_to_keep?(value), do: put(cache_key, value, now_ms() + ttl, token)
    value_or_expired(value, none_or_expired)
  end

  defp value_or_expired({:error, _reason}, [{_key, value, _expires}]), do: value
  defp value_or_expired(value, _none), do: value

  # A load error is not remembered: the next lookup tries again.
  defp value_to_keep?({:error, _}), do: false
  defp value_to_keep?(_value), do: true

  defp read(entry, tenant_id, key), do: StepWait.run(fn -> load(entry, tenant_id, key) end)

  defp load(entry, tenant_id, key) do
    case Records.get(entry, %{tenant_id: tenant_id, actor: @system}, {:key, key}) do
      {:ok, record} ->
        {:ok, to_map(entry, record)}

      {:error, :not_found} ->
        :not_found

      {:error, reason} ->
        Logger.error(
          "Resource lookup of #{entry.name} #{inspect(key)} in tenant #{tenant_id} failed: " <>
            inspect(reason)
        )

        {:error, reason}
    end
  end

  # The external fields (a reference by its key, not its id) as JSON reads
  # them: string keys, decimals and dates as strings.
  defp to_map(entry, record) do
    entry
    |> Records.external_fields()
    |> Map.new(&{to_string(&1.name), Map.get(record, &1.name)})
    |> Jason.encode!()
    |> Jason.decode!()
  end

  defp put(cache_key, value, expires, token) do
    {tenant_id, name, _key} = cache_key

    if table?(@entries) and generation({tenant_id, name}) == token do
      make_room(now_ms())
      :ets.insert(@entries, {cache_key, value, expires})
      # A drop between the check and the insert bumped the generation
      # before deleting; whichever came first, the stale copy goes.
      if generation({tenant_id, name}) != token, do: :ets.delete(@entries, cache_key)
    end

    :ok
  end

  # -- drops ----------------------------------------------------------------------

  defp what(tenant_id, name, :all), do: {:resource, tenant_id, name}
  defp what(tenant_id, name, key), do: {:key, {tenant_id, name, to_string(key)}}

  defp drop_here(what) do
    # Bumped before the delete: see `put/4`.
    case what do
      {:key, {tenant_id, name, _key}} -> bump({tenant_id, name})
      {:resource, tenant_id, name} -> bump({tenant_id, name})
    end

    if table?(@entries) do
      case what do
        {:key, cache_key} ->
          :ets.delete(@entries, cache_key)

        {:resource, tenant_id, name} ->
          :ets.match_delete(@entries, {{tenant_id, name, :_}, :_, :_})
      end
    end

    :ok
  end

  defp broadcast(what) do
    Phoenix.PubSub.broadcast_from(
      Alternera.PubSub,
      self(),
      @topic,
      {:resource_cache_drop, node(), what}
    )

    :ok
  rescue
    error in ArgumentError ->
      Logger.warning("Resource cache: could not broadcast a drop: #{Exception.message(error)}")
      :ok
  end

  # -- server -------------------------------------------------------------------

  @impl true
  def init(_opts) do
    for table <- [@entries, @generations], not table?(table) do
      :ets.new(table, [:set, :public, :named_table, read_concurrency: true])
    end

    Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)
    {:ok, %{}}
  end

  @impl true
  # This node dropped its own copy before broadcasting; a second drop here
  # would bump the generation again and fail a load that began after.
  def handle_info({:resource_cache_drop, from, _what}, state) when from == node(),
    do: {:noreply, state}

  def handle_info({:resource_cache_drop, _from, what}, state) do
    drop_here(what)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # -- helpers --------------------------------------------------------------------

  defp make_room(now) do
    if :ets.info(@entries, :size) >= @max_entries do
      :ets.select_delete(@entries, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
      if :ets.info(@entries, :size) >= @max_entries, do: :ets.delete_all_objects(@entries)
    end
  end

  defp generation(of) do
    case lookup_table(@generations, of) do
      [{^of, n}] -> n
      [] -> 0
    end
  end

  defp bump(of) do
    if table?(@generations), do: :ets.update_counter(@generations, of, 1, {of, 0})
  end

  defp lookup_table(table, key), do: if(table?(table), do: :ets.lookup(table, key), else: [])

  defp table?(table), do: :ets.whereis(table) != :undefined

  defp now_ms, do: System.monotonic_time(:millisecond)
end
