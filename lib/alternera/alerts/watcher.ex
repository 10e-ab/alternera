defmodule Alternera.Alerts.Watcher do
  @moduledoc """
  Alternera's own watching: every #{15} seconds, on the node that leads
  (`Alerts.Live.leader?/0`, so a cluster raises an alert once), checks the
  tenant's rules against the live call counts (`Alternera.CallCounts`) and
  raises or ends their alerts.

  ## Where the figures come from

    * The last hour comes from memory: each node's counts, fetched with
      `:erpc.multicall/5` and summed. Nothing is read from the database
      for it.
    * The usual answer time for an hour and whether a system had calls on
      enough days come from the history (`alert_call_minutes`), read once
      an hour and every five minutes per tenant.
    * A tenant's systems and rules are kept until they change
      (`Landscape.ChangedNotifier`, `Alerts.Live.changed/1`); its open
      watched alerts are read only on a tick that has something to decide.

  ## Places

  Watching runs on all traffic, named or not. A place is a system, or a
  host nobody has named that had calls in the last hour (`{:host, host}`
  in the counts); an alert about an unnamed host is about that host, and
  says so. Every tenant is watched, with systems or without.

  ## The rules (`Alerts.Rules`, numbers per rule and place, `Alerts.Settings`)

    * `failing`: at least `min_calls` calls over the last `window` minutes
      and more than `share`% of them fail, `counting` refused and 5xx
      answers, also 4xx, or refused only.
    * `slow`: at least #{5} calls over the last `window` minutes, and their
      typical answer (or slowest 5% or 1%, `measure`) takes more than
      `times` the usual for this hour of the day over the last 7 days, or
      more than `fixed_ms`.
    * `quiet`: no call for `hours` hours (counting weekdays only when
      `weekdays_only`) to a system that had calls on at least
      `active_days` of the 7 days before today. It ends with the next call.
      Systems only: an unnamed host has no history of its own.
    * `unreachable`: calls over the last `minutes` minutes, and none of
      them got an answer. It ends with the next answer.
    * `client_refused`: a client got more than `count` answers of the
      kind `counting` from an API the tenant publishes over the last
      `window` minutes (`CallCounts.refusals/2`). About the client and the
      API.
    * `schedule`: a cron trigger that runs in Live has not started a run
      `minutes` minutes after a time it was due (the next time after its
      last run started, or after it was last changed). About its
      pipeline. It ends when a run starts.
    * `not_inspected`: at least `count` HTTPS tunnels over the last `window`
      minutes were passed through because no certificate could be made for
      the host (`CallCounts.uninspected/2`). One alert for the tenant, about
      up to #{5} of the hosts: what stops a certificate usually stops them
      all, and the client picks the hostname, so an alert per host could be
      made to fill the list.
    * own rules (`Alerts.OwnRule`): their matched calls and hits over
      their window, per place for a system, a host or all traffic, summed
      over every place for an API, a client or a pipeline. An alert is
      also about each pipeline that took part in the calls that met it
      (`CallCounts.rule_pipelines/2`).

  An open alert is found again by its key and the first thing it is
  about (the place, the client, the trigger's pipeline); the one of
  `not_inspected` by its key alone.

  A raised alert is kept current without an event while its condition
  lasts and says "raised again" at most every #{15} minutes. It ends
  after `over_after` minutes without the condition (`last_seen_at`). A rule
  switched off, or a place no longer watched by it, ends its open alerts,
  and an open alert no verdict speaks for (a host that had no call for an
  hour) ends #{60} minutes after it was last seen.

  Started only when `config :alternera, Alternera.Alerts.Watcher,
  enabled: true` (dev and prod); tests call `run_once/2` with `counts:`.
  """

  use GenServer
  require Logger

  alias Alternera.Alerts.{About, Book, Live, Rules, Settings}
  alias Alternera.CallCounts
  alias Alternera.Landscape.{ChangedNotifier, Systems}
  alias Alternera.Pipelines.Triggers.Timing
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures

  @tick_ms 15_000
  @slow_min_calls 5
  @again_every 15 * 60
  @history_every 5 * 60
  @span 60
  # How many hosts the alert about uninspected HTTPS names.
  @max_hosts_named 5

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  def child_spec_if_enabled do
    # Not on a load node, which watches nothing (`Alternera.NodeRole`).
    if Keyword.get(Application.get_env(:alternera, __MODULE__, []), :enabled, false) and
         not Alternera.NodeRole.load?(),
       do: [Live, __MODULE__],
       else: []
  end

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(Alternera.PubSub, Live.topic())
    Phoenix.PubSub.subscribe(Alternera.PubSub, ChangedNotifier.topic())
    Process.send_after(self(), :tick, @tick_ms)
    {:ok, %{cache: %{}, tenants: nil}}
  end

  @impl true
  def handle_info(:tick, state) do
    state =
      if Live.leader?() do
        tenants = state.tenants || tenants()

        # A tenant that does not use Alerts is not watched; its open alerts
        # stay as they are (`Alternera.TenantFeatures`).
        cache =
          tenants
          |> Enum.reject(&TenantFeatures.off?(&1, :alerts))
          |> Enum.reduce(state.cache, fn tenant_id, cache ->
            try do
              {_results, entry} = run_once(tenant_id, cache: Map.get(cache, tenant_id))
              Map.put(cache, tenant_id, entry)
            rescue
              error ->
                Logger.error(
                  "Watching tenant #{tenant_id} failed: " <>
                    Exception.format(:error, error, __STACKTRACE__)
                )

                cache
            end
          end)

        %{state | cache: cache, tenants: tenants}
      else
        state
      end

    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, state}
  end

  def handle_info({:landscape_changed, tenant_id}, state),
    do: {:noreply, %{state | cache: Map.delete(state.cache, tenant_id), tenants: nil}}

  def handle_info({:rules_changed, tenant_id}, state),
    do: {:noreply, %{state | cache: Map.update(state.cache, tenant_id, nil, &drop_rules/1)}}

  # Both the watched rules' settings and the own rules are read again.
  defp drop_rules(nil), do: nil
  defp drop_rules(entry), do: Map.merge(entry, %{rules: nil, own: nil, names: nil})

  defp tenants do
    case Repo.query("SELECT id FROM tenants") do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)

      {:error, error} ->
        Logger.error("Listing tenants to watch failed: #{inspect(error)}")
        []
    end
  end

  @doc """
  Checks one tenant's rules now. Options: `now` (a `DateTime`), `counts`
  (`{counts, histograms}` as `CallCounts.rows/2` gives them, instead of
  asking the nodes), `history` (`%{usual: %{system => histogram}, quiet:
  %{system => {last_call, active_days}}}`, instead of reading it), and
  `refusals` (as `CallCounts.refusals/2` gives them), `uninspected` (as
  `CallCounts.uninspected/2` gives them), `schedules` (as
  `read_schedules/1` gives them), `pipelines` (`%{rule_id => [pipeline_id]}`)
  and `cache` (what the last call returned). Returns `{results, cache}`,
  results `{rule, place_key, :raised | :again | :ended}`, `place_key` a
  system's key, a host, or the ref of what the alert is first about.
  """
  def run_once(tenant_id, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    now_minute = div(DateTime.to_unix(now), 60)
    entry = Keyword.get(opts, :cache) || %{}

    case ensure_setup(tenant_id, entry) do
      {:ok, entry} ->
        {counts, histograms} =
          Keyword.get_lazy(opts, :counts, fn -> gather(tenant_id, now_minute - @span) end)

        {history, entry} = history(tenant_id, entry, now, Keyword.get(opts, :history))

        figures = %{
          counts: counts,
          histograms: histograms,
          history: history,
          refusals:
            Keyword.get_lazy(opts, :refusals, fn ->
              gather_refusals(tenant_id, now_minute - @span)
            end),
          uninspected:
            Keyword.get_lazy(opts, :uninspected, fn ->
              multicall(:uninspected, [tenant_id, now_minute - @span], %{}, fn a, b ->
                Map.merge(a, b, fn _k, x, y -> x + y end)
              end)
            end),
          schedules:
            Keyword.get_lazy(opts, :schedules, fn -> schedules_if_watched(tenant_id, entry) end),
          pipelines: Keyword.get(opts, :pipelines)
        }

        verdicts = verdicts(tenant_id, entry, figures, now, now_minute)
        apply_verdicts(tenant_id, entry, verdicts, now)

      {:error, error} ->
        Logger.error("Watching tenant #{tenant_id} could not read its setup: #{inspect(error)}")
        {[], entry}
    end
  end

  # ── setup: systems and rules, kept until they change ────────────────

  defp ensure_setup(tenant_id, entry) do
    actor = SystemActor.new()

    with {:ok, entry} <- ensure(entry, :systems, fn -> Systems.list(tenant_id, actor) end),
         {:ok, entry} <- ensure(entry, :names, fn -> names(tenant_id) end),
         {:ok, entry} <- ensure(entry, :rules, fn -> Settings.rules(tenant_id, actor) end) do
      ensure(entry, :own, fn ->
        with {:ok, rules} <- Settings.own_rules(tenant_id, actor),
             do: {:ok, Enum.filter(rules, & &1.enabled)}
      end)
    end
  end

  # The names of the tenant's APIs, clients and pipelines, by id, for what
  # an alert is about. Read again with the rules.
  defp names(tenant_id) do
    sql = """
    SELECT 'api', id, name FROM api_definitions WHERE tenant_id = $1
    UNION ALL SELECT 'client', id, display_name FROM clients WHERE tenant_id = $1
    UNION ALL SELECT 'pipeline', id, name FROM pipelines WHERE tenant_id = $1
    """

    case Repo.query(sql, [Ecto.UUID.dump!(tenant_id)]) do
      {:ok, %{rows: rows}} ->
        {:ok, Map.new(rows, fn [kind, id, name] -> {{kind, Ecto.UUID.load!(id)}, name} end)}

      {:error, error} ->
        Logger.error(
          "Reading the names of #{tenant_id}'s APIs, clients and pipelines failed: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp name_of(entry, kind, id),
    do: Map.get(entry.names, {kind, id}) || "#{kind} #{String.slice(id || "", 0, 8)}"

  defp ensure(entry, key, read) do
    case Map.get(entry, key) do
      nil ->
        with {:ok, value} <- read.(), do: {:ok, Map.put(entry, key, value)}

      _value ->
        {:ok, entry}
    end
  end

  # ── the figures ─────────────────────────────────────────────────────

  @doc "Every node's counts for the tenant from `since` on, summed."
  def gather(tenant_id, since) do
    nodes = [node() | Node.list()]

    nodes
    |> :erpc.multicall(CallCounts, :rows, [tenant_id, since], 5_000)
    |> Enum.zip(nodes)
    |> Enum.reduce({%{}, %{}}, fn
      {{:ok, {counts, histograms}}, _node}, {all_counts, all_histograms} ->
        {Map.merge(all_counts, counts, fn _k, a, b -> CallCounts.add(a, b) end),
         Map.merge(all_histograms, histograms, fn _k, a, b -> merge_hist(a, b) end)}

      # A node without Alternera (a remote shell, a tool) counts nothing.
      {{:error, {:exception, :undef, [{CallCounts, :rows, _, _} | _]}}, node}, acc ->
        Logger.debug("Node #{node} runs no call counts; left out")
        acc

      {failure, node}, acc ->
        Logger.error("Reading the call counts of #{node} failed: #{inspect(failure)}")
        acc
    end)
  end

  defp merge_hist(a, b), do: Map.merge(a, b, fn _bucket, x, y -> x + y end)

  defp gather_refusals(tenant_id, since) do
    multicall(:refusals, [tenant_id, since], %{}, fn a, b ->
      Map.merge(a, b, fn _k, {x1, y1, z1}, {x2, y2, z2} -> {x1 + x2, y1 + y2, z1 + z2} end)
    end)
  end

  # The pipelines in calls that met `rule_id`, from every node.
  defp gather_pipelines(tenant_id, rule_id) do
    :rule_pipelines
    |> multicall([tenant_id, rule_id], %{}, &Map.merge(&1, &2, fn _k, a, b -> max(a, b) end))
    |> Map.keys()
  end

  defp multicall(function, args, empty, merge) do
    nodes = [node() | Node.list()]

    nodes
    |> :erpc.multicall(CallCounts, function, args, 5_000)
    |> Enum.zip(nodes)
    |> Enum.reduce(empty, fn
      {{:ok, value}, _node}, acc ->
        merge.(acc, value)

      {{:error, {:exception, :undef, _}}, _node}, acc ->
        acc

      {failure, node}, acc ->
        Logger.error("Reading #{function} of #{node} failed: #{inspect(failure)}")
        acc
    end)
  end

  defp schedules_if_watched(tenant_id, entry) do
    # With Pipelines off no schedule runs, and none is late.
    if Enum.any?(entry.rules, &(&1.id == "schedule" and &1.enabled)) and
         not TenantFeatures.off?(tenant_id, :pipelines),
       do: read_schedules(tenant_id),
       else: []
  end

  @doc """
  The tenant's cron triggers that run in Live, each `%{id, name, pipeline_id,
  pipeline_name, cron, timezone, since}`: `since` is when its last run
  started, or when it was last changed if that is later.
  """
  def read_schedules(tenant_id) do
    sql = """
    SELECT t.id, t.name, t.pipeline_id, p.name, t.cron, t.timezone, t.updated_at,
           (SELECT max((r ->> 'at')::timestamptz) FROM unnest(s.last_runs) r),
           n.pipelines_on_at
    FROM pipeline_triggers t
    JOIN pipelines p ON p.id = t.pipeline_id
    JOIN tenants n ON n.id = t.tenant_id
    LEFT JOIN pipeline_trigger_states s
      ON s.trigger_id = t.id AND s.environment_id = '00000000-0000-0000-0000-000000000000'
    WHERE t.tenant_id = $1 AND t.mode = 'cron' AND t.enabled AND t.runs_in_live
    """

    case Repo.query(sql, [Ecto.UUID.dump!(tenant_id)]) do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [id, name, pipeline, pipeline_name, cron, zone, changed, last, on_at] ->
          # The times that passed while Pipelines was off were not missed.
          since =
            [
              DateTime.from_naive!(changed, "Etc/UTC"),
              last,
              on_at && DateTime.from_naive!(on_at, "Etc/UTC")
            ]
            |> Enum.filter(& &1)
            |> Enum.max(DateTime)

          %{
            id: Ecto.UUID.load!(id),
            name: name,
            pipeline_id: Ecto.UUID.load!(pipeline),
            pipeline_name: pipeline_name,
            cron: cron,
            timezone: zone,
            since: since
          }
        end)

      {:error, error} ->
        Logger.error("Reading the schedules of #{tenant_id} failed: #{inspect(error)}")
        []
    end
  end

  # The history: the usual answers for this hour (read once an hour) and
  # each system's last call and active days (every five minutes).
  defp history(_tenant_id, entry, _now, %{} = given), do: {given, entry}

  defp history(tenant_id, entry, now, nil) do
    hour = {now.year, now.month, now.day, now.hour}

    entry =
      if Map.get(entry, :usual_hour) == hour,
        do: entry,
        else: Map.merge(entry, %{usual_hour: hour, usual: read_usual(tenant_id, now)})

    entry =
      if DateTime.diff(now, Map.get(entry, :quiet_at) || ~U[2000-01-01 00:00:00Z]) >=
           @history_every,
         do: Map.merge(entry, %{quiet_at: now, quiet: read_quiet(tenant_id, now)}),
         else: entry

    {%{usual: entry.usual, quiet: entry.quiet}, entry}
  end

  defp read_usual(tenant_id, now) do
    sql = """
    SELECT system_id, host, latency FROM alert_call_minutes
    WHERE tenant_id = $1 AND rule_id IS NULL AND minute >= $2 AND minute < $3
      AND extract(hour FROM minute) = $4
    """

    params = [
      Ecto.UUID.dump!(tenant_id),
      now |> DateTime.add(-7 * 86_400, :second) |> DateTime.to_naive(),
      now |> DateTime.add(-3600, :second) |> DateTime.to_naive(),
      now.hour
    ]

    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} ->
        Enum.reduce(rows, %{}, fn [system, host, latency], acc ->
          subject = if system, do: Ecto.UUID.load!(system), else: {:host, host}

          Map.update(
            acc,
            subject,
            CallCounts.latency_map(latency),
            &merge_hist(&1, CallCounts.latency_map(latency))
          )
        end)

      {:error, error} ->
        Logger.error("Reading the usual answer times of #{tenant_id} failed: #{inspect(error)}")
        %{}
    end
  end

  defp read_quiet(tenant_id, now) do
    today = now |> DateTime.to_date() |> NaiveDateTime.new!(~T[00:00:00])

    sql = """
    SELECT system_id, max(minute),
           count(DISTINCT minute::date) FILTER (WHERE minute >= $2 AND minute < $3)
    FROM alert_call_minutes
    WHERE tenant_id = $1 AND rule_id IS NULL AND calls > 0 AND minute >= $2
      AND system_id IS NOT NULL
    GROUP BY system_id
    """

    case Repo.query(sql, [
           Ecto.UUID.dump!(tenant_id),
           NaiveDateTime.add(today, -7 * 86_400),
           today
         ]) do
      {:ok, %{rows: rows}} ->
        Map.new(rows, fn [system, last, days] ->
          {Ecto.UUID.load!(system), {DateTime.from_naive!(last, "Etc/UTC"), days}}
        end)

      {:error, error} ->
        Logger.error(
          "Reading when systems were last called for #{tenant_id} failed: #{inspect(error)}"
        )

        %{}
    end
  end

  # ── deciding ────────────────────────────────────────────────────

  # The places: every system, and every host nobody has named that had
  # calls in the counts.
  defp places(entry, counts) do
    systems =
      Enum.map(
        entry.systems,
        &%{subject: &1.id, name: &1.name, key: &1.key, system?: true, about: [About.system(&1)]}
      )

    hosts =
      for {{{:host, host}, _rule, _minute}, _value} <- counts, uniq: true do
        %{
          subject: {:host, host},
          name: host,
          key: host,
          system?: false,
          about: [About.host(host)]
        }
      end

    systems ++ hosts
  end

  # A verdict: `{key, place, rule_setup, :breach, attrs}` or `{key, place,
  # rule_setup, :clear}`; a pair whose rule is off or that the rule does
  # not watch is `{key, place, nil, :off}`. A place is `%{subject, name,
  # key, about}`; its `about` is what an alert raised for it is about.
  defp verdicts(tenant_id, entry, figures, now, now_minute) do
    places = places(entry, figures.counts)

    watched =
      for rule <- entry.rules,
          rule.watched,
          rule.id not in ["client_refused", "schedule", "not_inspected"],
          place <- places do
        key = "watch:" <> rule.id

        case {rule.enabled, Settings.for_system(rule, place.subject)} do
          {true, {:watched, numbers}} ->
            decide(rule, numbers, place, figures, now, now_minute)
            |> with_key(key, place, rule)

          _off ->
            {key, place, nil, :off}
        end
      end

    by_id = Map.new(entry.rules, &{&1.id, &1})

    watched ++
      refused(by_id["client_refused"], entry, figures.refusals, now_minute) ++
      schedules(by_id["schedule"], figures.schedules, now) ++
      not_inspected(by_id["not_inspected"], entry, figures.uninspected, now_minute) ++
      own(tenant_id, entry, places, figures, now_minute)
  end

  defp with_key({:breach, attrs}, key, place, rule), do: {key, place, rule, :breach, attrs}
  defp with_key(:clear, key, place, rule), do: {key, place, rule, :clear}
  defp with_key(:unknown, key, place, _rule), do: {key, place, nil, :unknown}

  # Own rules: per place for a system, a host or all traffic; summed over
  # every place for an API, a client or a pipeline.
  defp own(tenant_id, entry, places, figures, now_minute) do
    Enum.flat_map(entry.own, fn rule ->
      key = own_key(rule)

      verdicts =
        case Map.get(rule, :scope, :all) do
          :all ->
            for place <- places, do: {place, decide_own(rule, place, figures.counts, now_minute)}

          :system ->
            for place <- places,
                place.subject == rule.system_id,
                do: {place, decide_own(rule, place, figures.counts, now_minute)}

          :host ->
            for place <- places,
                place.subject == {:host, rule.ref},
                do: {place, decide_own(rule, place, figures.counts, now_minute)}

          kind ->
            thing =
              About.thing(to_string(kind), rule.ref, name_of(entry, to_string(kind), rule.ref))

            place = %{
              subject: :any,
              name: thing["name"],
              key: About.ref(thing),
              system?: false,
              about: [thing]
            }

            [{place, decide_own(rule, place, figures.counts, now_minute)}]
        end

      Enum.map(verdicts, fn
        {place, {:breach, _} = breach} ->
          place =
            Map.update!(place, :about, &(&1 ++ pipelines_of(tenant_id, entry, rule, figures)))

          with_key(breach, key, place, rule)

        {place, other} ->
          with_key(other, key, place, rule)
      end)
    end)
  end

  defp pipelines_of(tenant_id, entry, rule, figures) do
    ids =
      case figures.pipelines do
        %{} = given -> Map.get(given, rule.id, [])
        nil -> gather_pipelines(tenant_id, rule.id)
      end

    Enum.map(ids, &About.pipeline(&1, name_of(entry, "pipeline", &1)))
  end

  # "A client is refused": per API and client over the window.
  defp refused(%{enabled: true, watched: true} = rule, entry, refusals, now_minute) do
    n = rule.numbers
    from = now_minute - n["window"] + 1
    pick = %{"refused" => 1, "429" => 2, "any_4xx" => 0}[n["counting"]]

    sums =
      Enum.reduce(refusals, %{}, fn
        {{api, client, minute}, value}, acc when minute >= from ->
          Map.update(acc, {api, client}, elem(value, pick), &(&1 + elem(value, pick)))

        _other, acc ->
          acc
      end)

    for {{api, client}, count} <- sums do
      api_thing = About.api(api, name_of(entry, "api", api))

      about =
        if client,
          do: [About.client(client, name_of(entry, "client", client)), api_thing],
          else: [api_thing]

      who = if client, do: hd(about)["name"], else: "Callers no client names"
      place = %{subject: :any, name: who, key: About.ref(hd(about)), system?: false, about: about}

      if count > n["count"] do
        {:breach,
         %{
           "title" => "#{who} is refused by #{api_thing["name"]}",
           "summary" =>
             "#{who} got #{count} answers of #{Rules.choice_label(rule, "counting", n["counting"])} " <>
               "from #{api_thing["name"]} in the last #{n["window"]} minutes.",
           "closes_when" => "Closes by itself after #{n["over_after"]} minutes without it",
           "data" => %{"count" => count},
           "detail" => "#{count} answers",
           "again_text" => "Still refused: #{count} answers in #{n["window"]} minutes."
         }}
        |> with_key("watch:client_refused", place, rule)
      else
        with_key(:clear, "watch:client_refused", place, rule)
      end
    end
  end

  defp refused(_rule, _entry, _refusals, _now_minute), do: []

  # "A schedule did not run": the next time after `since` is more than
  # `minutes` ago.
  defp schedules(%{enabled: true, watched: true} = rule, schedules, now) do
    minutes = rule.numbers["minutes"]

    Enum.map(schedules, fn trigger ->
      thing = About.pipeline(trigger.pipeline_id, trigger.pipeline_name)

      place = %{
        subject: :any,
        name: trigger.pipeline_name,
        key: About.ref(thing),
        system?: false,
        about: [thing]
      }

      with {:ok, expression} <- Timing.parse(trigger.cron),
           {:ok, due} <- Timing.next_cron(expression, trigger.timezone, trigger.since),
           true <- DateTime.diff(now, due) >= minutes * 60 do
        {:breach,
         %{
           "title" => "#{trigger.name} did not run",
           "summary" =>
             "The schedule #{trigger.name} of #{trigger.pipeline_name} was due at " <>
               "#{Calendar.strftime(due, "%H:%M")} UTC and has not started a run #{minutes} minutes later.",
           "closes_when" => "Closes by itself when a run starts",
           "data" => %{"trigger_id" => trigger.id, "due" => DateTime.to_iso8601(due)},
           "detail" => "Due #{Calendar.strftime(due, "%H:%M")} UTC",
           "again_text" => "Still no run."
         }}
        |> with_key("watch:schedule", place, rule)
      else
        _ -> with_key(:clear, "watch:schedule", place, rule)
      end
    end)
  end

  defp schedules(_rule, _schedules, _now), do: []

  # "HTTPS could not be inspected": one verdict for the tenant, about the
  # hosts with the most tunnels. Without any it is about nothing, until
  # `with_first/2` gives it what the open alert is about.
  defp not_inspected(%{watched: true} = rule, entry, uninspected, now_minute) do
    n = rule.numbers
    from = now_minute - n["window"] + 1

    by_subject =
      for {{subject, minute}, count} <- uninspected,
          minute >= from,
          Settings.for_system(rule, subject) != :not_watched,
          reduce: %{} do
        acc -> Map.update(acc, subject, count, &(&1 + count))
      end

    about =
      by_subject
      |> Enum.sort_by(fn {subject, count} -> {-count, subject} end)
      |> Enum.take(@max_hosts_named)
      |> Enum.map(fn {subject, _count} -> subject_thing(entry, subject) end)

    place = %{subject: :any, name: "HTTPS", key: "https", system?: false, about: about}
    count = by_subject |> Map.values() |> Enum.sum()

    cond do
      not rule.enabled ->
        [{"watch:not_inspected", place, nil, :off}]

      count >= n["count"] ->
        connections = if count == 1, do: "1 HTTPS connection", else: "#{count} HTTPS connections"

        [
          {:breach,
           %{
             "title" => "HTTPS could not be inspected",
             "summary" =>
               "#{connections} in the last #{n["window"]} minutes went through unread, because " <>
                 "the proxy could not make a certificate for the host. Hosts: " <>
                 "#{Enum.map_join(about, ", ", & &1["name"])}#{if map_size(by_subject) > length(about), do: " and more"}. No rule, pipeline or recording saw what they carried. The server's " <>
                 "error log says why.",
             "closes_when" => "Closes by itself after #{n["over_after"]} minutes without it",
             "data" => %{"count" => count},
             "detail" => connections,
             "again_text" => "Still not inspected: #{connections} in #{n["window"]} minutes."
           }}
          |> with_key("watch:not_inspected", place, rule)
        ]

      true ->
        [with_key(:clear, "watch:not_inspected", place, rule)]
    end
  end

  defp not_inspected(_rule, _entry, _uninspected, _now_minute), do: []

  defp subject_thing(_entry, {:host, host}), do: About.host(host)

  defp subject_thing(entry, system_id) do
    case Enum.find(entry.systems, &(&1.id == system_id)) do
      nil -> About.thing("system", system_id, nil)
      system -> About.system(system)
    end
  end

  defp own_key(rule), do: "watch:own:" <> rule.id

  # `subject` :any sums every place.
  defp window(counts, :any, rule_id, minutes, now_minute) do
    from = now_minute - minutes + 1

    Enum.reduce(counts, {0, 0, 0, 0, 0}, fn
      {{_subject, ^rule_id, minute}, value}, acc when minute >= from -> CallCounts.add(acc, value)
      _other, acc -> acc
    end)
  end

  defp window(counts, system, rule_id, minutes, now_minute) do
    from = now_minute - minutes + 1

    Enum.reduce(counts, {0, 0, 0, 0, 0}, fn
      {{^system, ^rule_id, minute}, value}, acc when minute >= from -> CallCounts.add(acc, value)
      _other, acc -> acc
    end)
  end

  defp window_hist(histograms, system, minutes, now_minute) do
    from = now_minute - minutes + 1

    Enum.reduce(histograms, %{}, fn
      {{^system, minute}, hist}, acc when minute >= from -> merge_hist(acc, hist)
      _other, acc -> acc
    end)
  end

  defp decide(%{id: "failing"} = rule, n, place, figures, _now, now_minute) do
    {calls, no_answer, s4xx, s5xx, _} =
      window(figures.counts, place.subject, nil, n["window"], now_minute)

    failing =
      case n["counting"] do
        "refused" -> no_answer
        "any_error" -> no_answer + s4xx + s5xx
        _failed -> no_answer + s5xx
      end

    if calls >= n["min_calls"] and failing * 100 > n["share"] * calls do
      {:breach,
       %{
         "title" => "Calls to #{place.name} fail",
         "summary" =>
           "#{failing} of #{calls} calls in the last #{n["window"]} minutes failed (#{div(failing * 100, calls)}%, " <>
             "#{Rules.choice_label(rule, "counting", n["counting"])}).",
         "closes_when" =>
           "Closes by itself after #{n["over_after"]} minutes without failing calls",
         "data" => %{"calls" => calls, "failed" => failing},
         "detail" => "#{failing} of #{calls} calls failed",
         "again_text" => "Still failing: #{failing} of #{calls} calls in #{n["window"]} minutes."
       }}
    else
      :clear
    end
  end

  defp decide(%{id: "slow"} = rule, n, place, figures, _now, now_minute) do
    {calls, _, _, _, _} = window(figures.counts, place.subject, nil, n["window"], now_minute)
    hist = window_hist(figures.histograms, place.subject, n["window"], now_minute)
    share = %{"typical" => 0.5, "p95" => 0.95, "p99" => 0.99}[n["measure"]]
    value = CallCounts.percentile(hist, share)
    measure = Rules.choice_label(rule, "measure", n["measure"])

    limit = slow_limit(n, Map.get(figures.history.usual, place.subject, %{}), share)

    cond do
      calls < @slow_min_calls ->
        :clear

      is_nil(value) or is_nil(limit) ->
        :unknown

      value > elem(limit, 0) ->
        {:breach,
         %{
           "title" => "#{place.name} answers slowly",
           "summary" =>
             "The #{measure} in the last #{n["window"]} minutes took #{round(value)} ms (#{elem(limit, 1)}).",
           "closes_when" =>
             "Closes by itself #{n["over_after"]} minutes after answers are back to usual",
           "data" => %{
             "ms" => round(value),
             "limit_ms" => round(elem(limit, 0)),
             "calls" => calls
           },
           "detail" => "#{round(value)} ms, #{elem(limit, 1)}",
           "again_text" => "Still slow: #{round(value)} ms."
         }}

      true ->
        :clear
    end
  end

  defp decide(%{id: "quiet"}, _n, %{system?: false}, _figures, _now, _now_minute), do: :unknown

  defp decide(%{id: "quiet"}, n, system, figures, now, now_minute) do
    {recent, _, _, _, _} = window(figures.counts, system.subject, nil, @span, now_minute)

    {last, active_days} =
      case Map.get(figures.history.quiet, system.subject) do
        nil -> {nil, 0}
        found -> found
      end

    last = if recent > 0, do: now, else: last
    hours = if last, do: quiet_hours(last, now, n["weekdays_only"] == "yes"), else: 0

    cond do
      recent > 0 or is_nil(last) ->
        :clear

      hours >= n["hours"] and active_days >= n["active_days"] ->
        {:breach,
         %{
           "title" => "#{system.name} has gone quiet",
           "summary" =>
             "No calls to #{system.name} for #{hours} hours; it had calls on #{active_days} of the 7 days before.",
           "closes_when" => "Closes by itself with the next call",
           "data" => %{"active_days" => active_days, "hours" => hours},
           "again_text" => "Still no calls."
         }}

      true ->
        :clear
    end
  end

  defp decide(%{id: "unreachable"}, n, place, figures, _now, now_minute) do
    {calls, no_answer, _, _, _} =
      window(figures.counts, place.subject, nil, n["minutes"], now_minute)

    cond do
      calls == 0 ->
        :unknown

      no_answer == calls ->
        {:breach,
         %{
           "title" => "#{place.name} cannot be reached",
           "summary" =>
             "None of the #{calls} calls to #{place.name} in the last #{n["minutes"]} minutes got an answer.",
           "closes_when" => "Closes by itself with the next answer",
           "data" => %{"calls" => calls},
           "detail" => "#{calls} calls, no answer",
           "again_text" => "Still no answer: #{calls} calls in #{n["minutes"]} minutes."
         }}

      true ->
        :clear
    end
  end

  defp decide(_rule, _n, _place, _figures, _now, _now_minute), do: :unknown

  # The time a slow answer is over, with words for it, or nil without a
  # usual answer for the hour.
  defp slow_limit(%{"against" => "fixed"} = n, _usual, _share),
    do: {n["fixed_ms"], "#{n["fixed_ms"]} ms"}

  defp slow_limit(n, usual, share) do
    case CallCounts.percentile(usual, share) do
      nil -> nil
      usual -> {usual * n["times"], "usually #{round(usual)} ms"}
    end
  end

  # Whole hours from `last` to `now`, leaving out Saturdays and Sundays
  # when `weekdays_only`.
  @doc false
  def quiet_hours(last, now, false), do: max(div(DateTime.diff(now, last), 3600), 0)

  def quiet_hours(last, now, true) do
    total = max(div(DateTime.diff(now, last), 3600), 0)

    Enum.count(0..(total - 1)//1, fn h ->
      Date.day_of_week(DateTime.add(last, h * 3600, :second)) <= 5
    end)
  end

  defp decide_own(rule, place, counts, now_minute) do
    {matched, _, _, _, hits} = window(counts, place.subject, rule.id, rule.window, now_minute)

    value =
      case rule.unit do
        :percent when matched == 0 -> nil
        :percent -> hits * 100 / matched
        :calls -> hits
      end

    breach? =
      case {value, rule.compare} do
        {nil, _} -> false
        {v, :more} -> v > rule.amount
        {v, :fewer} -> v < rule.amount
      end

    if breach? do
      text = own_text(rule, place, hits, matched)

      {:breach,
       %{
         "title" => rule.name,
         "summary" => text,
         "closes_when" => "Closes by itself after #{rule.over_after} minutes without it",
         "data" => %{"calls" => matched, "count" => hits},
         "detail" => text,
         "again_text" => "Still: " <> text
       }}
    else
      :clear
    end
  end

  @doc "An own rule's alert text, with its `{count}`, `{calls}`, `{minutes}` and `{system}` (the place) filled in."
  def own_text(rule, place, hits, matched) do
    template =
      rule.text ||
        "{count} of {calls} calls to {system} in {minutes} minutes met the rule \"#{rule.name}\"."

    template
    |> String.replace("{count}", to_string(hits))
    |> String.replace("{calls}", to_string(matched))
    |> String.replace("{minutes}", to_string(rule.window))
    |> String.replace("{system}", place.name)
  end

  # ── acting ──────────────────────────────────────────────────────────

  # The open alerts are read only when a rule breaches, or when the last
  # tick left some open (they may end now).
  defp apply_verdicts(tenant_id, entry, verdicts, now) do
    if Enum.any?(verdicts, &match?({_, _, _, :breach, _}, &1)) or Map.get(entry, :open?, true) do
      case Book.open_watched(tenant_id) do
        {:ok, open} ->
          verdicts = Enum.flat_map(verdicts, &with_first(&1, open))
          open = Map.new(open, &{{&1.key, first_ref(&1)}, &1})

          {results, spoken} =
            Enum.flat_map_reduce(verdicts, MapSet.new(), fn verdict, spoken ->
              key = elem(verdict, 0)
              place = elem(verdict, 1)
              at = {key, About.ref(hd(place.about))}

              {verdict |> act_one(tenant_id, Map.get(open, at), now) |> List.wrap(),
               MapSet.put(spoken, at)}
            end)

          # An alert no verdict speaks for any more (a host without calls
          # for an hour, a trigger that is gone).
          orphans =
            for {at, alert} <- open,
                not MapSet.member?(spoken, at),
                DateTime.diff(now, alert.last_seen_at || alert.opened_at) >= @span * 60,
                result =
                  finish(alert, "nothing was seen of it for #{@span} minutes", place_key(alert)),
                do: result

          results = results ++ orphans
          ended = Enum.count(results, &match?({_, _, :ended}, &1))
          raised = Enum.count(results, &match?({_, _, :raised}, &1))
          {results, Map.put(entry, :open?, map_size(open) - ended + raised > 0)}

        {:error, _error} ->
          {[], entry}
      end
    else
      {[], entry}
    end
  end

  # The tenant's one `not_inspected` alert is the open one, whichever hosts it
  # is about now: the verdict takes over what that is about, and with none
  # open and nothing to be about there is no verdict.
  defp with_first(verdict, open) when elem(verdict, 0) == "watch:not_inspected" do
    place = elem(verdict, 1)

    about =
      case Enum.find(open, &(&1.key == "watch:not_inspected")) do
        nil -> place.about
        alert -> Enum.take(About.distinct(alert.about ++ place.about), @max_hosts_named)
      end

    if about == [], do: [], else: [put_elem(verdict, 1, %{place | about: about})]
  end

  defp with_first(verdict, _open), do: [verdict]

  defp first_ref(%{about: [first | _]}), do: About.ref(first)
  defp first_ref(_alert), do: nil

  defp place_key(%{about: [%{"kind" => "system", "ref" => id} | _]} = alert),
    do: Map.get(alert.data || %{}, "place_key") || id

  defp place_key(%{about: [%{"ref" => ref} | _]}), do: ref
  defp place_key(_alert), do: nil

  defp act_one({key, place, rule, :breach, attrs}, tenant_id, nil, now) do
    raise_new(tenant_id, place, key, rule, attrs, now)
  end

  defp act_one({_key, place, _rule, :breach, attrs}, tenant_id, alert, now) do
    again_at = get_in(alert.data, ["again_at"])
    due? = is_nil(again_at) or DateTime.diff(now, parse_time(again_at)) >= @again_every

    data =
      Map.put(attrs["data"], "again_at", if(due?, do: DateTime.to_iso8601(now), else: again_at))

    if due? do
      attrs = Map.merge(attrs, %{"key" => alert.key, "data" => data})

      case Book.raise_alert(tenant_id, place.about, SystemActor.new(), attrs) do
        {:ok, _alert, _how} -> {rule_of(alert.key), place.key, :again}
        {:error, _error} -> nil
      end
    else
      Book.seen(alert, %{"summary" => attrs["summary"], "data" => data})
      nil
    end
  end

  defp act_one({_key, place, _rule, :off}, _tenant_id, %{} = alert, _now),
    do: finish(alert, "the rule does not watch it now", place.key)

  defp act_one({_key, place, rule, :clear}, _tenant_id, %{} = alert, now) do
    over_after = over_after(rule)

    case rule_of(alert.key) do
      "quiet" ->
        finish(alert, "calls came again", place.key)

      "unreachable" ->
        finish(alert, "it answered again", place.key)

      "schedule" ->
        finish(alert, "a run started", place.key)

      _rule ->
        if DateTime.diff(now, alert.last_seen_at || now) >= over_after * 60,
          do: finish(alert, "it has not happened for #{over_after} minutes", place.key)
    end
  end

  defp act_one(_verdict, _tenant_id, _alert, _now), do: nil

  defp raise_new(tenant_id, place, key, rule, attrs, now) do
    attrs =
      Map.merge(attrs, %{
        "key" => key,
        "rule" => String.replace_prefix(key, "watch:", ""),
        "raised_by_kind" => :watch,
        "raised_by" => "Alternera",
        "urgency" => rule.urgency,
        "tell" => rule.tell,
        "quiet" => Settings.quiet?(rule.quiet_from, rule.quiet_to, now),
        "data" =>
          Map.merge(attrs["data"], %{
            "again_at" => DateTime.to_iso8601(now),
            "place_key" => place.key
          })
      })

    case Book.raise_alert(tenant_id, place.about, SystemActor.new(), attrs) do
      {:ok, _alert, how} -> {rule_of(key), place.key, if(how == :new, do: :raised, else: :again)}
      {:error, _error} -> nil
    end
  end

  defp finish(alert, how, place_key) do
    case Book.end_alert(alert, SystemActor.new(), "Closed by itself: " <> how) do
      {:ok, _alert} -> {rule_of(alert.key), place_key, :ended}
      {:error, _error} -> nil
    end
  end

  defp over_after(%{numbers: %{"over_after" => n}}), do: n
  defp over_after(%{over_after: n}) when is_integer(n), do: n
  defp over_after(_rule), do: 10

  defp rule_of("watch:own:" <> id), do: "own:" <> id
  defp rule_of("watch:" <> rule), do: rule
  defp rule_of(key), do: key

  defp parse_time(text) do
    case DateTime.from_iso8601(text) do
      {:ok, time, _} -> time
      _ -> ~U[2000-01-01 00:00:00Z]
    end
  end
end
