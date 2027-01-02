defmodule Alternera.Proxy.ClientLimits.Plans do
  @moduledoc """
  Which usage plan applies to a client, from a per-node copy of every
  tenant's plans and assignments in ETS, so a request reads two rows and
  never the database.

  Rows:

    * `{{tenant_id, :tenant}, true}` for a tenant that has a plan assigned
      anywhere; a tenant without that row costs one lookup and has no plan;
    * `{{tenant_id, :user, client_id}, plan}`,
      `{{tenant_id, :issuer, trusted_issuer_id}, plan}` (its unmapped
      clients), `{{tenant_id, :site_default, site_id}, plan}` and
      `{{tenant_id, :site_anonymous, site_id}, plan}`.

  A plan is `%{id, rate, quota}`, `rate` and `quota` in the shapes of
  `ClientLimits.Rate` and `ClientLimits.Quota`, or nil.

  This process loads every tenant at start, reloads one on
  `{:client_limits_changed, tenant_id}` (`Accounts.Changes.BroadcastClientLimitsChanged`,
  broadcast on every node), and reloads all every 30 seconds in case a
  broadcast was missed. A reload writes the new rows before it deletes the
  ones that went, so a request never sees a tenant half loaded. A failed
  load is logged and keeps the rows it had.

  With `:client_limits, :plans_autoload` false (the test config) it neither
  loads nor subscribes; `reload/1` loads on demand.
  """

  use GenServer

  require Logger

  alias Alternera.Accounts.Changes.BroadcastClientLimitsChanged
  alias Alternera.KeptReads
  alias Alternera.Proxy.ClientLimits
  alias Alternera.Repo

  @table :client_limit_plans
  @reload_ms 30_000

  @typedoc "A usage plan as the counters read it."
  @type plan :: %{
          id: String.t(),
          rate: Alternera.Proxy.ClientLimits.Rate.limit() | nil,
          quota: Alternera.Proxy.ClientLimits.Quota.limit() | nil
        }

  @doc false
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The table the plans are read from."
  @spec table() :: atom()
  def table, do: @table

  @doc """
  Loads `tenant_id`'s plans (or every tenant's, with `:all`) into the table
  now, and waits. For tests, which load without the broadcast.
  """
  @spec reload(String.t() | :all, GenServer.server()) :: :ok | {:error, term()}
  def reload(tenant_id \\ :all, server \\ __MODULE__),
    do: GenServer.call(server, {:reload, tenant_id}, 30_000)

  @doc """
  The plan of the client `auth_info` names at `scope` in `tenant_id`, in
  `table`:

    1. the client's own plan;
    2. for a token subject mapped to no client, its issuer's plan for unmapped
       clients;
    3. at a reverse site, for a client that signed in, the site's default;
    4. at a reverse site whose sign-in is optional, for a client that did
       not, the site's anonymous plan;

  else nil. `scope` is the codec's `reverse` context (`site_id`,
  `sign_in`) or `:forward`, where only 1 applies. A site that does not sign
  clients in (`sign_in: :open`) limits no one.
  """
  @spec plan_for(:ets.table(), String.t() | nil, map() | :forward, map() | nil) :: plan() | nil
  def plan_for(table \\ @table, tenant_id, scope, auth_info)

  def plan_for(_table, nil, _scope, _auth_info), do: nil

  def plan_for(table, tenant_id, scope, auth_info) do
    if :ets.member(table, {tenant_id, :tenant}), do: resolve(table, tenant_id, scope, auth_info)
  end

  defp resolve(_table, _tenant_id, %{sign_in: sign_in}, _auth_info)
       when sign_in not in [:optional, :required],
       do: nil

  defp resolve(table, tenant_id, scope, auth_info) do
    case caller(auth_info) do
      {:user, id} ->
        get(table, {tenant_id, :user, id}) || site_plan(table, tenant_id, scope, :site_default)

      {:issuer, id} ->
        get(table, {tenant_id, :issuer, id}) || site_plan(table, tenant_id, scope, :site_default)

      :anonymous ->
        if match?(%{sign_in: :optional}, scope),
          do: site_plan(table, tenant_id, scope, :site_anonymous)
    end
  end

  defp caller(%{client_id: id}) when is_binary(id) and id != "", do: {:user, id}

  defp caller(%{method: :jwt, trusted_issuer_id: id, subject: subject})
       when is_binary(id) and is_binary(subject) and subject != "",
       do: {:issuer, id}

  defp caller(_auth_info), do: :anonymous

  defp site_plan(_table, _tenant_id, :forward, _kind), do: nil

  defp site_plan(table, tenant_id, %{site_id: site_id}, kind) when is_binary(site_id),
    do: get(table, {tenant_id, kind, site_id})

  defp site_plan(_table, _tenant_id, _scope, _kind), do: nil

  defp get(table, key) do
    case :ets.lookup(table, key) do
      [{^key, plan}] -> plan
      [] -> nil
    end
  end

  # -- loading ---------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    table = Keyword.get(opts, :table, @table)

    if Keyword.get(opts, :own_table, true) do
      :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
    end

    autoload? = Keyword.get(opts, :autoload, config(:plans_autoload, true))

    if autoload? do
      Phoenix.PubSub.subscribe(Alternera.PubSub, BroadcastClientLimitsChanged.topic())
      send(self(), :reload_all)
    end

    {:ok, %{table: table, autoload?: autoload?}}
  end

  @impl GenServer
  def handle_call({:reload, scope}, _from, state), do: {:reply, load(state.table, scope), state}

  @impl GenServer
  def handle_info(:reload_all, state) do
    load(state.table, :all)
    Process.send_after(self(), :reload_all, @reload_ms)
    {:noreply, state}
  end

  def handle_info({:client_limits_changed, tenant_id}, state) do
    load(state.table, tenant_id)
    {:noreply, state}
  end

  # A client reset on another node (`ClientLimits.reset/3`): this node's
  # counts of it go too. The node that reset it forgot its own already.
  def handle_info({:client_limits_reset, _tenant_id, _client_ref, origin}, state)
      when origin == node(),
      do: {:noreply, state}

  def handle_info({:client_limits_reset, tenant_id, client_ref, _origin}, state) do
    ClientLimits.forget(tenant_id, client_ref)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc false
  @spec load(:ets.table(), String.t() | :all) :: :ok | {:error, term()}
  def load(table, scope) do
    case rows(scope) do
      {:ok, rows} ->
        replace(table, scope, rows)

      {:error, error} ->
        Logger.error(
          "[ClientLimits.Plans] could not load the usage plans of #{inspect(scope)}, " <>
            "keeping the ones loaded: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp replace(table, scope, rows) do
    :ets.insert(table, rows)
    keep = MapSet.new(rows, &elem(&1, 0))

    stale =
      for {key, _value} <- :ets.tab2list(table),
          in_scope?(key, scope),
          not MapSet.member?(keep, key),
          do: key

    Enum.each(stale, &:ets.delete(table, &1))
    :ok
  end

  defp in_scope?(_key, :all), do: true
  defp in_scope?(key, tenant_id), do: elem(key, 0) == tenant_id

  defp rows(:all), do: KeptReads.read({:usage_plans}, fn -> read_rows(:all) end)
  defp rows(tenant_id), do: read_rows(tenant_id)

  defp read_rows(scope) do
    {where, params} = tenant_filter(scope)

    with {:ok, plans} <-
           query(
             "SELECT id, tenant_id, rate_requests, rate_per_seconds, rate_burst, quota_requests, quota_period FROM usage_plans" <>
               where.("WHERE"),
             params
           ),
         {:ok, users} <-
           query(
             "SELECT tenant_id, id, usage_plan_id FROM clients WHERE usage_plan_id IS NOT NULL" <>
               where.("AND"),
             params
           ),
         {:ok, issuers} <-
           query(
             "SELECT tenant_id, id, unmapped_usage_plan_id FROM trusted_issuers WHERE unmapped_usage_plan_id IS NOT NULL" <>
               where.("AND"),
             params
           ),
         {:ok, sites} <-
           query(
             "SELECT tenant_id, id, default_usage_plan_id, anonymous_usage_plan_id FROM reverse_sites WHERE (default_usage_plan_id IS NOT NULL OR anonymous_usage_plan_id IS NOT NULL)" <>
               where.("AND"),
             params
           ) do
      plans = Map.new(plans, fn [id | _] = row -> {uuid(id), plan(row)} end)

      assigned =
        Enum.flat_map(users, fn [tenant, id, plan] ->
          row(plans, {uuid(tenant), :user, uuid(id)}, plan)
        end) ++
          Enum.flat_map(issuers, fn [tenant, id, plan] ->
            row(plans, {uuid(tenant), :issuer, uuid(id)}, plan)
          end) ++
          Enum.flat_map(sites, fn [tenant, id, default, anonymous] ->
            row(plans, {uuid(tenant), :site_default, uuid(id)}, default) ++
              row(plans, {uuid(tenant), :site_anonymous, uuid(id)}, anonymous)
          end)

      tenants =
        assigned
        |> Enum.map(fn {{tenant, _kind, _id}, _plan} -> {{tenant, :tenant}, true} end)
        |> Enum.uniq()

      {:ok, tenants ++ assigned}
    end
  end

  defp tenant_filter(:all), do: {fn _ -> "" end, []}

  defp tenant_filter(tenant_id),
    do: {fn joiner -> " #{joiner} tenant_id = $1" end, [Ecto.UUID.dump!(tenant_id)]}

  defp row(_plans, _key, nil), do: []

  defp row(plans, key, plan_id) do
    case Map.fetch(plans, uuid(plan_id)) do
      {:ok, plan} -> [{key, plan}]
      :error -> []
    end
  end

  defp plan([id, _tenant, rate_requests, per_seconds, burst, quota_requests, period]) do
    %{
      id: uuid(id),
      rate:
        rate_requests &&
          %{requests: rate_requests, per_seconds: per_seconds, burst: burst || rate_requests},
      quota:
        quota_requests && %{requests: quota_requests, period: String.to_existing_atom(period)}
    }
  end

  defp query(sql, params) do
    case Repo.read_sql(sql, params) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, error} -> {:error, error}
    end
  rescue
    error -> {:error, error}
  end

  defp uuid(<<_::128>> = raw), do: Ecto.UUID.load!(raw)
  defp uuid(text) when is_binary(text), do: text

  defp config(key, default),
    do: Application.get_env(:alternera, :client_limits, []) |> Keyword.get(key, default)
end
