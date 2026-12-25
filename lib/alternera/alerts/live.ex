defmodule Alternera.Alerts.Live do
  @moduledoc """
  The node's side of the live call counts (`Alternera.CallCounts`), one
  process on every node:

    * it builds each tenant's index (its systems' endpoints, ranked as
      `Landscape.Matcher` ranks them, its own rules that are on, and the
      APIs it publishes by reverse site) for every tenant when it
      starts, when a tenant's systems change (`Landscape.ChangedNotifier`)
      or its own rules do (`changed/1`), and once an hour as a safety net;
    * once a minute it writes the minutes that are over (all but the last
      two, so a call that finished late in one still lands) to
      `alert_call_minutes`, one row per system (or unnamed host), rule and
      minute with this node's name, and drops minutes older than
      `CallCounts.keep_minutes/0` from memory; on the hour it forgets which
      unnamed hosts were counted (`CallCounts.reset_hosts/0`);
    * once an hour, on the node that leads (`Oban.Peer.leader?/1`), it
      deletes rows older than #{31} days.

  Started with `Alerts.Watcher` (`config :alternera, Alternera.Alerts.Watcher,
  enabled: true`); tests call `refresh/1` and `flush/1` themselves.
  """

  use GenServer
  require Logger
  require Ash.Query

  alias Alternera.Alerts.OwnRule
  alias Alternera.CallCounts
  alias Alternera.Landscape.{ChangedNotifier, Matcher, Systems}
  alias Alternera.Matching
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Repo
  alias Alternera.SystemActor

  @topic "alerts:live"
  @flush_ms 60_000
  @rebuild_ms 3_600_000
  @keep_days 31

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The topic `changed/1` says on: `{:rules_changed, tenant_id}`."
  def topic, do: @topic

  @doc "Says on every node that a tenant's rules (watched or own) changed."
  def changed(tenant_id),
    do: Phoenix.PubSub.broadcast(Alternera.PubSub, @topic, {:rules_changed, tenant_id})

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)
    Phoenix.PubSub.subscribe(Alternera.PubSub, ChangedNotifier.topic())
    send(self(), :rebuild)
    Process.send_after(self(), :flush, @flush_ms)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:rebuild, state) do
    Enum.each(tenants(), &refresh/1)
    Process.send_after(self(), :rebuild, @rebuild_ms)
    {:noreply, state}
  end

  def handle_info({:landscape_changed, tenant_id}, state) do
    refresh(tenant_id)
    {:noreply, state}
  end

  def handle_info({:rules_changed, tenant_id}, state) do
    refresh(tenant_id)
    {:noreply, state}
  end

  def handle_info(:flush, state) do
    flush()
    prune_history()
    if rem(CallCounts.minute_now(), 60) == 0, do: CallCounts.reset_hosts()
    Process.send_after(self(), :flush, @flush_ms)
    {:noreply, state}
  end

  defp tenants do
    case Repo.query("SELECT id FROM tenants") do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)

      {:error, error} ->
        Logger.error("Listing tenants to count calls for failed: #{inspect(error)}")
        []
    end
  end

  @doc """
  Builds the tenant's index from its systems, own rules and published APIs
  and puts it where the proxy reads it. Every tenant has one: watching
  runs on all traffic, named or not.
  """
  def refresh(tenant_id) do
    actor = SystemActor.new()

    with {:ok, systems} <- Systems.list(tenant_id, actor),
         {:ok, rules} <- own_rules(tenant_id, actor),
         {:ok, apis} <- published(tenant_id, actor) do
      CallCounts.put_live(tenant_id, %{
        index: systems |> Systems.matcher_of() |> Matcher.ranked_index(),
        rules: Enum.group_by(rules, &rule_slot/1, &compact/1),
        apis: apis
      })
    else
      {:error, error} ->
        Logger.error("Building the call counts' index of #{tenant_id} failed: #{inspect(error)}")
        :error
    end
  end

  defp own_rules(tenant_id, actor) do
    OwnRule
    |> Ash.Query.filter(enabled == true)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  # Where the proxy looks a rule up: by the subject of the call (a system,
  # an unnamed host), for every call, or checked on each call.
  defp rule_slot(%{scope: :system, system_id: id}), do: id
  defp rule_slot(%{scope: :host, ref: host}), do: {:host, host}
  defp rule_slot(%{scope: :all}), do: :all
  defp rule_slot(_rule), do: :other

  @doc """
  The APIs the tenant publishes at a reverse site, by site, the longest
  base path first: `%{site_id => [{base_path, api_id}]}`, as
  `CallCounts.api_for/3` reads them.
  """
  def published(tenant_id, actor \\ SystemActor.new()) do
    ApiDefinition
    |> Ash.Query.filter(not is_nil(reverse_site_id))
    |> Ash.Query.select([:id, :reverse_site_id, :base_path])
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, apis} ->
        {:ok,
         apis
         |> Enum.group_by(& &1.reverse_site_id, &{&1.base_path || "", &1.id})
         |> Map.new(fn {site, list} ->
           {site, Enum.sort_by(list, &(-String.length(elem(&1, 0))))}
         end)}

      {:error, error} ->
        {:error, error}
    end
  end

  # What the proxy needs of a rule, and nothing else.
  defp compact(rule) do
    %{
      id: rule.id,
      environment_id: rule.environment_id,
      scope: rule.scope,
      ref: rule.ref,
      made_by: rule.made_by,
      conditions: Matching.conditions(rule.conditions),
      answer: rule.answer,
      status: rule.status,
      slower_ms: rule.slower_ms
    }
  end

  @doc """
  Writes this node's minutes that are over to `alert_call_minutes`, up to
  `now_minute - 2`, and drops what is too old to keep in memory. Minutes of
  a tenant that no longer exists are left out. Returns how many rows were
  written.
  """
  def flush(now_minute \\ CallCounts.minute_now()) do
    to = now_minute - 2
    from = (CallCounts.flushed_through() || now_minute - CallCounts.keep_minutes()) + 1

    written =
      if from <= to do
        written = write(CallCounts.minutes(from, to))
        CallCounts.put_flushed_through(to)
        written
      else
        0
      end

    CallCounts.prune(now_minute - CallCounts.keep_minutes())
    written
  rescue
    error ->
      Logger.error(
        "Writing the call counts failed: " <> Exception.format(:error, error, __STACKTRACE__)
      )

      0
  end

  # The table has no foreign key to `tenants`, and a tenant can be deleted
  # while its last minutes are still in memory: writing them would leave rows
  # behind it. The lock is the one a foreign key would take: a delete under
  # way is waited for and its tenant left out, and a later one waits for these
  # rows and purges them. A failure raises, so `flush/1` keeps the minutes.
  defp write([]), do: 0

  defp write(minutes) do
    ids = minutes |> Enum.map(& &1.tenant) |> Enum.uniq() |> Enum.map(&Ecto.UUID.dump!/1)

    {:ok, written} =
      Repo.transaction(fn ->
        %{rows: rows} =
          Repo.query!("SELECT id FROM tenants WHERE id = ANY($1) FOR KEY SHARE", [ids])

        existing = MapSet.new(rows, fn [id] -> Ecto.UUID.load!(id) end)

        minutes
        |> Enum.filter(&(&1.tenant in existing))
        |> Enum.map(&row/1)
        |> Enum.chunk_every(1000)
        |> Enum.reduce(0, fn chunk, acc ->
          {n, _} = Repo.insert_all("alert_call_minutes", chunk)
          acc + n
        end)
      end)

    written
  end

  defp row(m) do
    %{
      id: Ecto.UUID.dump!(Ash.UUIDv7.generate()),
      tenant_id: Ecto.UUID.dump!(m.tenant),
      system_id: place_system(m.system),
      host: place_host(m.system),
      rule_id: m.rule && Ecto.UUID.dump!(m.rule),
      minute: m.minute |> Kernel.*(60) |> DateTime.from_unix!() |> DateTime.to_naive(),
      node: to_string(node()),
      calls: m.calls,
      no_answer: m.no_answer,
      s4xx: m.s4xx,
      s5xx: m.s5xx,
      hits: m.hits,
      latency: m.latency
    }
  end

  defp place_system(id) when is_binary(id), do: Ecto.UUID.dump!(id)
  defp place_system(_host), do: nil

  defp place_host({:host, host}), do: host
  defp place_host(_id), do: nil

  defp prune_history do
    minute = CallCounts.minute_now()

    if rem(minute, 60) == 0 and leader?() do
      cutoff = NaiveDateTime.add(NaiveDateTime.utc_now(), -@keep_days * 86_400, :second)

      case Repo.query("DELETE FROM alert_call_minutes WHERE minute < $1", [cutoff]) do
        {:ok, _} -> :ok
        {:error, error} -> Logger.error("Pruning the call counts failed: #{inspect(error)}")
      end
    end
  end

  @doc "Whether this node leads cluster-wide work (Oban's elected peer)."
  def leader? do
    Oban.Peer.leader?(Oban)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end
end
