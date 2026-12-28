defmodule Alternera.Alerts.Preview do
  @moduledoc """
  How often a rule would have raised in the last 30 days, as its numbers
  are being changed: per day, with the first few times.

    * A watched rule reads the history of the live counts
      (`alert_call_minutes`, `Alerts.CallMinute`), the nodes' rows summed
      per system and minute.
    * An own rule reads the recorded calls (`http_exchanges`), since a new
      rule has no counts of its own yet: newest first, in batches of
      1,000 and at most `max_rows/0` (100,000) of them, each given to its
      system with `Landscape.Matcher` and tested with
      `CallCounts.matches_call?/2`, the rule's conditions evaluated by
      `Alternera.Matching` as the live count evaluates them. Only a literal
      path a `path` condition starts with, and its methods, narrow the read
      in SQL. A recorded head has its redacted values redacted, so a
      condition on such a value matches fewer recorded calls than live ones.
      When there were more calls, the summary says `cut_short`.

  Both are replayed minute by minute with the rule's window: a breach
  that starts more than `over_after` minutes after the last one is a new
  alert, as the watcher would raise it. The page asks in a task
  (`start_async`), so typing never waits on it.
  """

  require Logger

  alias Alternera.Alerts.{Live, Rules, Settings, Watcher}
  alias Alternera.CallCounts
  alias Alternera.HeaderUtils
  alias Alternera.Landscape.{Matcher, Systems}
  alias Alternera.Matching
  alias Alternera.Matching.{Conditions, PathTemplate}
  alias Alternera.Partition.UUIDv7
  alias Alternera.Repo

  @days 30
  @batch 1_000
  @max_rows 100_000

  @doc "The most recorded calls an own rule's preview reads."
  def max_rows, do: @max_rows

  @typedoc "`days` per day oldest first, `total`, and the first few `times` as `{date, system name, text}`."
  @type t :: %{
          days: [non_neg_integer()],
          total: non_neg_integer(),
          times: [tuple()],
          cut_short: boolean()
        }

  @doc """
  A watched rule with `numbers` (its effective numbers) and the systems
  that differ (`systems`, as `Settings.rules/2` gives them), over
  `systems_list` (the tenant's systems).
  """
  def watched(tenant_id, rule, numbers, differ, systems_list, now \\ DateTime.utc_now()) do
    with {:ok, rows} <- minutes(tenant_id, now) do
      names = Map.new(systems_list, &{&1.id, &1.name})

      rows
      |> Enum.group_by(& &1.system, &Map.delete(&1, :system))
      |> Enum.flat_map(fn {system, minutes} ->
        case {rule.id, system, Settings.for_system(%{numbers: numbers, systems: differ}, system)} do
          # An unnamed host has no history to go quiet against.
          {"quiet", {:host, _host}, _} ->
            []

          {_rule, _system, :not_watched} ->
            []

          {_rule, _system, {:watched, n}} ->
            replay(rule.id, n, minutes)
            |> Enum.map(&Tuple.insert_at(&1, 1, subject_name(system, names, %{})))
        end
      end)
      |> summary(now)
    end
  end

  @doc """
  An own rule's fields (a map with the `OwnRule` keys, atoms) over the
  recorded calls of the last 30 days.
  """
  def own(tenant_id, rule, systems_list, now \\ DateTime.utc_now()) do
    matcher = Systems.matcher_of(systems_list)
    names = Map.new(systems_list, &{&1.id, &1.name})

    rule =
      rule
      |> Map.update(:conditions, [], &Matching.conditions(&1 || []))
      |> Map.put_new(:scope, if(rule[:system_id], do: :system, else: :all))

    apis =
      if rule.scope == :api do
        case Live.published(tenant_id) do
          {:ok, apis} -> apis
          {:error, _error} -> %{}
        end
      else
        %{}
      end

    with {:ok, counts, cut_short?} <- recorded(tenant_id, rule, {matcher, apis}, now) do
      counts
      |> Enum.group_by(fn {{system, _minute}, _pair} -> system end)
      |> Enum.flat_map(fn {system, rows} ->
        rows
        |> Enum.map(fn {{_system, minute}, {m, h}} -> %{minute: minute, calls: m, hits: h} end)
        |> Enum.sort_by(& &1.minute)
        |> replay_own(rule)
        |> Enum.map(&Tuple.insert_at(&1, 1, subject_name(system, names, rule)))
      end)
      |> summary(now)
      |> Map.put(:cut_short, cut_short?)
    end
  end

  defp subject_name({:host, host}, _names, _rule), do: host
  defp subject_name(:any, _names, rule), do: rule[:ref_name] || "its calls"
  defp subject_name(system, names, _rule), do: Map.get(names, system, "?")

  # ── reading ─────────────────────────────────────────────────────────

  # One row per system and minute over the nodes: sums cast back from
  # numeric, and the nodes' latency lists as JSON (`array_agg` refuses
  # arrays of different lengths).
  defp minutes(tenant_id, now) do
    sql = """
    SELECT system_id, host, minute, sum(calls)::bigint, sum(no_answer)::bigint, sum(s4xx)::bigint,
           sum(s5xx)::bigint, jsonb_agg(to_jsonb(latency))
    FROM alert_call_minutes
    WHERE tenant_id = $1 AND rule_id IS NULL AND minute >= $2
    GROUP BY system_id, host, minute
    ORDER BY system_id, host, minute
    """

    from = now |> DateTime.add(-@days * 86_400, :second) |> DateTime.to_naive()

    case Repo.query(sql, [Ecto.UUID.dump!(tenant_id), from], timeout: 30_000) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.map(rows, fn [system, host, minute, calls, no_answer, s4xx, s5xx, latencies] ->
           %{
             system: if(system, do: Ecto.UUID.load!(system), else: {:host, host}),
             minute: minute |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix() |> div(60),
             calls: calls,
             no_answer: no_answer,
             s4xx: s4xx,
             s5xx: s5xx,
             latency:
               Enum.reduce(latencies, %{}, fn list, acc ->
                 Map.merge(acc, CallCounts.latency_map(list), fn _b, a, b -> a + b end)
               end)
           }
         end)}

      {:error, error} ->
        Logger.error(
          "Reading the call history of #{tenant_id} for a preview failed: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # Reads newest first, a batch at a time, without a simulation's calls (no
  # alert counts them, `Streaming.Recording`), counting each call into
  # `%{{system, minute} => {calls, hits}}`.
  defp recorded(tenant_id, rule, matcher, now) do
    {narrow, params} = narrowing(rule.conditions, rule[:environment_id])
    lower = Ecto.UUID.dump!(UUIDv7.from_datetime(DateTime.add(now, -@days * 86_400, :second)))
    upper = Ecto.UUID.dump!(UUIDv7.upper_bound(now))

    sql = """
    SELECT e.id, coalesce(e.forwarded_url, e.url), e.url, e.method, e.request_headers, e.client_ip,
           e.client_id, e.status_code, e.response_time_us,
           e.applied_pipeline_ids || coalesce((SELECT p.applied_pipeline_ids FROM http_exchanges p
             WHERE p.tenant_id = $1 AND p.id >= $2 AND p.id = e.parent_exchange_id), '{}'),
           e.reverse_site_id, (extract(epoch FROM date_trunc('minute', e.requested_at)) / 60)::bigint
    FROM http_exchanges e
    WHERE e.tenant_id = $1 AND e.id >= $2 AND e.id < $3 AND e.simulation_run_id IS NULL#{narrow}
      AND (e.metadata -> 'draft' ->> 'ran') IS NULL
    ORDER BY e.id DESC
    LIMIT #{@batch}
    """

    read_batches(sql, [Ecto.UUID.dump!(tenant_id), lower], params, upper, rule, matcher, %{}, 0)
  end

  defp read_batches(sql, [tenant, lower], params, upper, rule, matcher, counts, read) do
    case Repo.query(sql, [tenant, lower, upper | params], timeout: 30_000) do
      {:ok, %{rows: rows}} ->
        counts = Enum.reduce(rows, counts, &count_row(&1, &2, rule, matcher))
        read = read + length(rows)

        cond do
          length(rows) < @batch ->
            {:ok, counts, false}

          read >= @max_rows ->
            {:ok, counts, true}

          true ->
            read_batches(
              sql,
              [tenant, lower],
              params,
              rows |> List.last() |> hd(),
              rule,
              matcher,
              counts,
              read
            )
        end

      {:error, error} ->
        Logger.error("Reading recorded calls for an own rule's preview failed: #{inspect(error)}")
        {:error, error}
    end
  end

  defp count_row(
         [
           _id,
           target,
           url,
           method,
           headers,
           client_ip,
           client_id,
           status,
           time_us,
           pipelines,
           site,
           minute
         ],
         counts,
         rule,
         {matcher, apis}
       ) do
    target = URI.parse(target)
    host = target.host && String.downcase(target.host)
    request = request_of(url, method, headers, client_ip, client_id)

    # The pipelines applied, with the one whose Request step made the call
    # (its parent exchange's), as the live count has them.
    pipelines = Enum.map(pipelines || [], &Ecto.UUID.load!/1)

    with subject when not is_nil(subject) <-
           subject(rule, matcher, host, target.port, request, pipelines, site, apis),
         true <- CallCounts.made_by?(rule, %{pipeline_ids: pipelines}),
         true <- CallCounts.matches_call?(rule, request) do
      ms = if is_integer(time_us), do: div(time_us, 1000)
      hit = if CallCounts.hit?(rule, status, ms), do: 1, else: 0
      Map.update(counts, {subject, minute}, {1, hit}, fn {m, h} -> {m + 1, h + hit} end)
    else
      _other -> counts
    end
  end

  # What a call is counted under for the rule's scope, or nil when the
  # rule does not count it: as the live count does (`CallCounts`).
  defp subject(%{scope: :system} = rule, matcher, host, port, _request, _pipelines, _site, _apis) do
    if Matcher.system_for(matcher, host, port) == rule.system_id, do: rule.system_id
  end

  defp subject(%{scope: :host, ref: ref}, matcher, host, port, _request, _pipelines, _site, _apis) do
    if host == ref and is_nil(Matcher.system_for(matcher, host, port)), do: {:host, host}
  end

  defp subject(%{scope: :all}, _matcher, nil, _port, _request, _pipelines, _site, _apis), do: nil

  defp subject(%{scope: :all}, matcher, host, port, _request, _pipelines, _site, _apis),
    do: Matcher.system_for(matcher, host, port) || {:host, host}

  defp subject(
         %{scope: :client, ref: ref},
         _matcher,
         _host,
         _port,
         request,
         _pipelines,
         _site,
         _apis
       ),
       do: if(request.auth_info.client_id == ref, do: :any)

  defp subject(
         %{scope: :pipeline, ref: ref},
         _matcher,
         _host,
         _port,
         _request,
         pipelines,
         _site,
         _apis
       ),
       do: if(ref in pipelines, do: :any)

  defp subject(%{scope: :api, ref: ref}, _matcher, _host, _port, request, _pipelines, site, apis),
    do: if(site && CallCounts.api_for(apis, Ecto.UUID.load!(site), request.path) == ref, do: :any)

  defp subject(_rule, _matcher, _host, _port, _request, _pipelines, _site, _apis), do: nil

  # A recorded call as `Alternera.Matching` reads a request, as the live
  # count builds it (`Streaming.Recording`).
  defp request_of(url, method, headers, client_ip, client_id) do
    uri = URI.parse(url)

    %{
      method: method,
      scheme: uri.scheme,
      url: url,
      path: uri.path || "/",
      query_string: uri.query || "",
      headers:
        Map.new(headers || %{}, fn {name, value} -> {HeaderUtils.downcase(name), value} end),
      client_ip: client_ip,
      auth_info: %{client_id: client_id && Ecto.UUID.load!(client_id)}
    }
  end

  @path_sql "coalesce(substring(e.url from '^[A-Za-z]+://[^/?#]*(/[^?#]*)'), '/')"

  # What SQL can leave out before the conditions are evaluated: a method
  # condition's methods, and the literal start of a path condition. A
  # negated condition narrows nothing.
  # The rule's environment first (Live: the calls that ran in none), then
  # what its conditions let the database rule out.
  defp narrowing(conditions, environment_id) do
    {live, environment} =
      case environment_id do
        nil -> {" AND e.environment_id IS NULL", []}
        id -> {"", [{"e.environment_id = $N", Ecto.UUID.dump!(id)}]}
      end

    conditions
    |> Enum.reject(&Conditions.negated?/1)
    |> Enum.flat_map(&narrow/1)
    |> then(&(environment ++ &1))
    |> Enum.with_index(4)
    |> Enum.map_reduce([], fn {{sql, param}, n}, params ->
      {String.replace(sql, "$N", "$#{n}"), params ++ [param]}
    end)
    |> then(fn {sqls, params} -> {live <> Enum.map_join(sqls, &(" AND " <> &1)), params} end)
  end

  defp narrow(%{"type" => "method", "value" => value}) do
    methods = value |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.map(&String.upcase/1)
    if methods == [], do: [], else: [{"upper(e.method) = ANY($N)", methods}]
  end

  defp narrow(%{"type" => "path"} = condition) do
    pattern = condition["pattern"] || condition["value"]

    prefix =
      case Conditions.canonical_operator("path", condition["operator"] || condition["comparison"]) do
        op when op in ["equals", "starts_with", "equals_with_query"] ->
          pattern

        "template" ->
          with(p when is_binary(p) <- PathTemplate.literal_prefix(pattern), do: "/" <> p)

        _other ->
          nil
      end

    case prefix do
      "/" <> _ = prefix ->
        [{"starts_with(#{@path_sql}, $N)", prefix |> String.split("?") |> hd()}]

      _other ->
        []
    end
  end

  defp narrow(_condition), do: []

  # ── replaying ───────────────────────────────────────────────────────

  # Each raise is `{minute, text}`.
  defp replay("failing", n, minutes) do
    failing = fn m ->
      case n["counting"] do
        "refused" -> m.no_answer
        "any_error" -> m.no_answer + m.s4xx + m.s5xx
        _ -> m.no_answer + m.s5xx
      end
    end

    sweep(minutes, n["window"], n["over_after"], fn window ->
      calls = Enum.sum_by(window, & &1.calls)
      bad = Enum.sum_by(window, failing)

      if calls >= n["min_calls"] and bad * 100 > n["share"] * calls,
        do: "#{bad} of #{calls} calls failed"
    end)
  end

  defp replay("slow", n, minutes) do
    share = %{"typical" => 0.5, "p95" => 0.95, "p99" => 0.99}[n["measure"]]
    usual = usual_by_hour(minutes)

    sweep(minutes, n["window"], n["over_after"], fn window ->
      calls = Enum.sum_by(window, & &1.calls)
      hist = Enum.reduce(window, %{}, &Map.merge(&2, &1.latency, fn _b, a, b -> a + b end))
      value = CallCounts.percentile(hist, share)
      hour = window |> List.last() |> Map.get(:minute) |> div(60) |> rem(24)

      limit =
        if n["against"] == "fixed",
          do: n["fixed_ms"],
          else: (u = CallCounts.percentile(Map.get(usual, hour, %{}), share)) && u * n["times"]

      if (calls >= 5 and value) && limit && value > limit, do: "#{round(value)} ms"
    end)
  end

  defp replay("quiet", n, minutes) do
    limit = n["hours"]

    minutes
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn [a, b] ->
      last = DateTime.from_unix!(a.minute * 60)
      next = DateTime.from_unix!(b.minute * 60)
      hours = Watcher.quiet_hours(last, next, n["weekdays_only"] == "yes")

      if hours >= limit,
        do: [{a.minute + limit * 60, "no calls for #{hours} hours"}],
        else: []
    end)
  end

  # Calls in the window and none answered; it is over with the next answer.
  defp replay("unreachable", n, minutes) do
    sweep(minutes, n["minutes"], 1, fn window ->
      calls = Enum.sum_by(window, & &1.calls)
      none = Enum.sum_by(window, & &1.no_answer)
      if calls > 0 and none == calls, do: "#{calls} calls, no answer"
    end)
  end

  defp replay(_rule, _n, _minutes), do: []

  defp replay_own(minutes, rule) do
    sweep(minutes, rule.window, rule.over_after, fn window ->
      matched = Enum.sum_by(window, & &1.calls)
      hits = Enum.sum_by(window, & &1.hits)

      value =
        case rule.unit do
          :percent when matched == 0 -> nil
          :percent -> hits * 100 / matched
          _calls -> hits
        end

      breach? =
        case {value, rule.compare} do
          {nil, _} -> false
          {v, :fewer} -> v < rule.amount
          {v, _more} -> v > rule.amount
        end

      if breach?, do: "#{hits} of #{matched} calls"
    end)
  end

  # Walks the minutes that had calls, each with the window of minutes
  # before it; a breach more than `over_after` minutes after the last
  # breach is a new raise. (A rule that raises on too few calls is checked
  # only on minutes that had some: the preview cannot see the silence
  # between them minute by minute.)
  defp sweep(minutes, window, over_after, check) do
    {raises, _last, _queue} =
      Enum.reduce(minutes, {[], nil, :queue.new()}, fn m, {raises, last, queue} ->
        queue = drop_old(:queue.in(m, queue), m.minute - window + 1)

        case check.(:queue.to_list(queue)) do
          nil ->
            {raises, last, queue}

          text ->
            if is_nil(last) or m.minute - last > over_after,
              do: {[{m.minute, text} | raises], m.minute, queue},
              else: {raises, m.minute, queue}
        end
      end)

    Enum.reverse(raises)
  end

  defp drop_old(queue, from) do
    case :queue.peek(queue) do
      {:value, %{minute: minute}} when minute < from -> drop_old(:queue.drop(queue), from)
      _ -> queue
    end
  end

  defp usual_by_hour(minutes) do
    Enum.reduce(minutes, %{}, fn m, acc ->
      hour = m.minute |> div(60) |> rem(24)
      Map.update(acc, hour, m.latency, &Map.merge(&1, m.latency, fn _b, a, b -> a + b end))
    end)
  end

  defp summary(raises, now) do
    today = DateTime.to_date(now)
    first = Date.add(today, -(@days - 1))

    by_day =
      Enum.frequencies_by(raises, fn {minute, _name, _text} ->
        minute |> Kernel.*(60) |> DateTime.from_unix!() |> DateTime.to_date()
      end)

    %{
      days: Enum.map(0..(@days - 1), &Map.get(by_day, Date.add(first, &1), 0)),
      first_day: first,
      total: length(raises),
      times:
        raises
        |> Enum.sort_by(&elem(&1, 0), :desc)
        |> Enum.take(3)
        |> Enum.map(fn {minute, name, text} ->
          {minute |> Kernel.*(60) |> DateTime.from_unix!(), name, text}
        end)
    }
  end

  @doc "The rule ids a preview is offered for."
  def previewable?(rule_id),
    do: rule_id in ["failing", "slow", "quiet"] and Rules.watched?(rule_id)
end
