defmodule Alternera.CallCounts do
  @moduledoc """
  Every call, counted live as it finishes, for alerts (`Alerts.Watcher`).
  The proxy calls `count/5` from `Proxy.Streaming.Recording.emit/2`, which
  every exchange ends in, before the recording decision: a call the
  tenant does not record still counts. A draft's run and the calls its steps
  make are not counted (`Proxy.DraftCall.runs_draft?/1`).

  A call is counted on its subject: the system its host belongs to (the
  system's id), or, for a host no system names, `{:host, host}`. Watching
  runs on all traffic, named or not; a tenant counts at most
  1,000 distinct unnamed hosts an hour (`@max_hosts`), and a call to one
  more is not counted on a host of its own.

  ## What a call costs

  A tenant the proxy has no index for yet costs one `:persistent_term`
  read. Otherwise the call's host goes to its system through
  `HostPattern.Index` (map lookups, the index `Alerts.Live` builds from the
  systems' endpoints with `Landscape.Matcher`'s ranking), an unnamed host
  costs one `:ets.member/2` (its admission), and the call is a few
  `:ets.update_counter/4` on rows of its own scheduler (the
  `Telemetry.MetricsAccumulator` pattern: no process, no message, no shared
  lock). The request is built for `Alternera.Matching` only when an own
  rule may count the call, or when a published API refused it.

  ## Rows

    * `{{tenant, subject, nil, minute, shard}, calls, no_answer, s4xx, s5xx, 0}`
      for the subject; `no_answer` is a call that got no status (refused,
      failed to connect, cut off).
    * `{{tenant, subject, rule, minute, shard}, matched, 0, 0, 0, hits}` for
      an own rule: the calls it counts, by the subject they went to, and the
      ones that met its condition.
    * `{{:h, tenant, subject, minute, bucket, shard}, n}`: the answers by
      time, two buckets to a doubling of milliseconds (`bucket/1`).
    * `{{:c, tenant, api, client, minute, shard}, s4xx, refused, s429}`: the
      4xx answers an API the tenant publishes gave a client (`refused` is
      401, 403 and 429), for the rule "A client is refused". Kept in memory
      only.
    * `{{:u, tenant, minute, shard, slot}, n, subject}`: the HTTPS tunnels passed
      through because the proxy could not make a certificate for the host
      (`count_uninspected/3`), with the subject of the last one, for the rule
      "HTTPS could not be inspected". The client picks the hostname, so the
      rows are bounded: a subject falls in one of 16 slots (`@slots`), and a
      few hosts each have a row of their own while many share. Kept in
      memory only.
    * `{{:p, tenant, rule, pipeline}, minute}`: the last minute a pipeline
      took part in a call that met an own rule, so its alert is about it.

  `minute` is Unix seconds div 60 of when the call finished. A node keeps
  90 of them (`keep_minutes/0`); `Alerts.Live` writes finished minutes of
  the first two kinds to `alert_call_minutes` and prunes. Every node
  counts its own calls; the watcher sums the nodes' rows (`rows/2` over
  `:erpc`). A connected node that does not run Alternera has no table, and
  answers the watcher's reads with nothing.
  """

  require Logger

  alias Alternera.HeaderUtils
  alias Alternera.HostPattern.Index
  alias Alternera.Matching

  @table :alternera_call_counts
  @keep_minutes 90
  @max_bucket 47
  @max_hosts 1_000
  @refused [401, 403, 429]
  @slots 16

  @typedoc """
  A tenant's index: the host index; the own rules by system id, by
  `{:host, host}`, `:all` (all traffic) and `:other` (a client, a pipeline
  or an API, checked on each call); and the APIs it publishes by reverse
  site, `[{base_path, api_id}]`, longest base path first.
  """
  @type live :: %{
          index: Index.t(),
          rules: %{optional(term()) => [map()]},
          apis: %{optional(String.t()) => [{String.t(), String.t()}]}
        }

  @doc "Creates the table. Idempotent; called from `Application.start/2`."
  def init do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [
        :named_table,
        :set,
        :public,
        {:write_concurrency, true},
        {:decentralized_counters, true}
      ])
    end

    :ok
  end

  @doc "How many minutes a node keeps in memory."
  def keep_minutes, do: @keep_minutes

  @doc "The tenant's index, or nil before `Alerts.Live` has built it."
  @spec live(String.t() | nil) :: live() | nil
  def live(nil), do: nil
  def live(tenant_id), do: :persistent_term.get({__MODULE__, tenant_id}, nil)

  @doc "Puts the tenant's index (nil removes it). Rare: on a change of systems or own rules."
  def put_live(tenant_id, nil) do
    :persistent_term.erase({__MODULE__, tenant_id})
    :ok
  end

  def put_live(tenant_id, live), do: :persistent_term.put({__MODULE__, tenant_id}, live)

  @doc "The minute now, as rows key it."
  def minute_now, do: div(System.os_time(:second), 60)

  @doc """
  Counts one finished call: `target` is the URL it was sent to (or the
  authority), `request` a zero-arity function returning the call as
  `Alternera.Matching` reads a request, with `:client_id`,
  `:reverse_site_id`, `:pipeline_ids` and `:environment_id` (nil for Live)
  beside (called only when an own
  rule may count the call, or a published API refused it), `status` the
  answer's or nil, `duration_us` how long it took. Never raises.
  """
  def count(tenant_id, target, request, status, duration_us) do
    case live(tenant_id) do
      nil -> :ok
      live -> count_live(live, tenant_id, target, request, status, duration_us)
    end
  rescue
    # A fault here is a bug in the counting, never the exchange's.
    error ->
      Logger.error(
        "Counting a call of tenant #{tenant_id} failed: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      :ok
  end

  @doc """
  Counts one `CONNECT` tunnel to `host` and `port` that should have been
  inspected and was passed through, since no certificate could be made. Not
  for a tenant without a CA, whose traffic is not meant to be inspected.
  Never raises.
  """
  def count_uninspected(tenant_id, host, port) when is_binary(tenant_id) and is_binary(host) do
    live = live(tenant_id)
    host = HeaderUtils.lower_value(host)
    subject = (live && system_for(live.index, host, port)) || {:host, host}
    slot = :erlang.phash2(subject, @slots)
    key = {:u, tenant_id, minute_now(), :erlang.system_info(:scheduler_id), slot}
    :ets.update_counter(@table, key, {2, 1}, {key, 0, subject})
    :ets.update_element(@table, key, {3, subject})
    :ok
  rescue
    error ->
      Logger.error(
        "Counting an uninspected tunnel of tenant #{tenant_id} failed: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      :ok
  end

  defp count_live(live, tenant_id, target, request, status, duration_us) do
    {host, port} = host_port(target)

    case subject(live, tenant_id, host, port) do
      nil ->
        :ok

      subject ->
        minute = minute_now()
        shard = :erlang.system_info(:scheduler_id)
        ms = if is_integer(duration_us), do: div(duration_us, 1000), else: nil
        bump(tenant_id, subject, nil, minute, shard, system_ops(status))

        if ms do
          key = {:h, tenant_id, subject, minute, bucket(ms), shard}
          :ets.update_counter(@table, key, 1, {key, 0})
        end

        request = memo(request, live.apis)

        try do
          count_rules(live.rules, tenant_id, subject, minute, shard, request, status, ms)
          count_refused(live.apis, tenant_id, minute, shard, request, status)
        after
          Process.delete(:alternera_call_counts_request)
        end
    end
  end

  # The system of the host, or the host itself while the tenant counts
  # fewer than `@max_hosts` unnamed ones.
  defp subject(_live, _tenant_id, nil, _port), do: nil

  defp subject(live, tenant_id, host, port) do
    case system_for(live.index, host, port) do
      nil -> if admitted?(tenant_id, host), do: {:host, host}
      system -> system
    end
  end

  defp admitted?(tenant_id, host) do
    key = {:hosts, tenant_id, host}

    cond do
      :ets.member(@table, key) ->
        true

      :ets.update_counter(@table, {:host_count, tenant_id}, 1, {{:host_count, tenant_id}, 0}) <=
          @max_hosts ->
        :ets.insert(@table, {key})
        true

      true ->
        false
    end
  end

  # A zero-arity function that builds the request once, with the API it
  # was a call to.
  defp memo(request, apis) do
    fn ->
      case Process.get(:alternera_call_counts_request) do
        {^request, built} ->
          built

        _other ->
          built = request.()
          built = Map.put(built, :api_id, api_for(apis, built[:reverse_site_id], built[:path]))
          Process.put(:alternera_call_counts_request, {request, built})
          built
      end
    end
  end

  defp system_ops(nil), do: [{2, 1}, {3, 1}]
  defp system_ops(status) when status >= 500, do: [{2, 1}, {5, 1}]
  defp system_ops(status) when status >= 400, do: [{2, 1}, {4, 1}]
  defp system_ops(_status), do: [{2, 1}]

  defp bump(tenant_id, system, rule, minute, shard, ops) do
    key = {tenant_id, system, rule, minute, shard}
    :ets.update_counter(@table, key, ops, {key, 0, 0, 0, 0, 0})
  end

  defp count_rules(rules, _tenant_id, _subject, _minute, _shard, _request, _status, _ms)
       when map_size(rules) == 0,
       do: :ok

  defp count_rules(rules, tenant_id, subject, minute, shard, request, status, ms) do
    candidates =
      Map.get(rules, subject, []) ++
        Map.get(rules, :all, []) ++ other_rules(Map.get(rules, :other, []), request)

    for rule <- candidates,
        in_environment?(rule, request.()),
        made_by?(rule, request.()),
        matches_call?(rule, request.()) do
      if hit?(rule, status, ms) do
        bump(tenant_id, subject, rule.id, minute, shard, [{2, 1}, {6, 1}])

        for pipeline <- request.()[:pipeline_ids] || [],
            do: :ets.insert(@table, {{:p, tenant_id, rule.id, pipeline}, minute})
      else
        bump(tenant_id, subject, rule.id, minute, shard, [{2, 1}])
      end
    end

    :ok
  end

  # The own rules about a client, a pipeline or an API whose calls this is.
  defp other_rules([], _request), do: []

  defp other_rules(rules, request) do
    call = request.()

    Enum.filter(rules, fn
      %{scope: :client, ref: id} -> call[:client_id] == id
      %{scope: :pipeline, ref: id} -> id in (call[:pipeline_ids] || [])
      %{scope: :api, ref: id} -> call[:api_id] == id
      _rule -> false
    end)
  end

  # A 4xx answer from an API the tenant publishes, by the client it gave it
  # to (nil for a caller no client names).
  defp count_refused(apis, tenant_id, minute, shard, request, status)
       when is_integer(status) and status >= 400 and status < 500 and map_size(apis) > 0 do
    call = request.()

    case call[:api_id] do
      nil ->
        :ok

      api ->
        key = {:c, tenant_id, api, call[:client_id], minute, shard}
        refused = if status in @refused, do: 1, else: 0
        s429 = if status == 429, do: 1, else: 0
        :ets.update_counter(@table, key, [{2, 1}, {3, refused}, {4, s429}], {key, 0, 0, 0})
        :ok
    end
  end

  defp count_refused(_apis, _tenant_id, _minute, _shard, _request, _status), do: :ok

  @doc """
  The API of a call to a reverse site: the API published at `site_id`
  whose base path the call's `path` starts with, longest first, or nil.
  """
  def api_for(apis, site_id, path) when is_binary(site_id) and is_binary(path) do
    Enum.find_value(Map.get(apis, site_id, []), fn {base, api} ->
      if base in ["", "/"] or path == base or
           String.starts_with?(path, String.trim_trailing(base, "/") <> "/"),
         do: api
    end)
  end

  def api_for(_apis, _site_id, _path), do: nil

  @doc """
  Whether a call (a request map, as `Alternera.Matching` reads one) is one
  of `rule`'s calls: every one of its conditions holds.
  """
  def matches_call?(%{conditions: []}, _request), do: true
  def matches_call?(%{conditions: conditions}, request), do: Matching.all?(conditions, request)

  @doc """
  Whether a call ran in the environment a rule watches: nil on both for
  Live, the requests that run in none.
  """
  def in_environment?(rule, call), do: Map.get(rule, :environment_id) == call[:environment_id]

  @doc "Whether a call is one the rule's pipeline made, when it names one (`made_by`)."
  def made_by?(%{made_by: id}, call) when is_binary(id), do: id in (call[:pipeline_ids] || [])
  def made_by?(_rule, _call), do: true

  @doc "Whether a call answered `status` after `ms` met `rule`'s condition."
  def hit?(%{answer: :any}, _status, _ms), do: true
  def hit?(%{answer: :refused}, status, _ms), do: is_nil(status)
  def hit?(%{answer: :"4xx"}, status, _ms), do: is_integer(status) and status in 400..499
  def hit?(%{answer: :"5xx"}, status, _ms), do: is_integer(status) and status >= 500
  def hit?(%{answer: :status, status: want}, status, _ms), do: status == want

  def hit?(%{answer: :slower, slower_ms: limit}, _status, ms),
    do: is_integer(ms) and is_integer(limit) and ms > limit

  @doc "The system of `host` on `port` in a tenant's index, or nil."
  def system_for(_index, nil, _port), do: nil

  def system_for(index, host, port) do
    case Index.lookup(index, host, port) do
      [] -> nil
      [{_rank, system}] -> system
      candidates -> candidates |> Enum.min() |> elem(1)
    end
  end

  @doc """
  The host and port of a URL (`http://user@host:8080/path`) or an authority
  (`host:8080`), lower case; `{nil, nil}` when there is none. A URL without
  a port has its scheme's (80 or 443), so that an endpoint written with a
  port matches it.
  """
  def host_port(nil), do: {nil, nil}

  def host_port(target) when is_binary(target) do
    {scheme, rest} =
      case :binary.match(target, HeaderUtils.pattern(:scheme_end, "://")) do
        {at, 3} ->
          {HeaderUtils.lower_value(binary_part(target, 0, at)),
           binary_part(target, at + 3, byte_size(target) - at - 3)}

        :nomatch ->
          {nil, target}
      end

    authority =
      case :binary.match(rest, HeaderUtils.pattern(:authority_end, ["/", "?", "#"])) do
        {at, _} -> binary_part(rest, 0, at)
        :nomatch -> rest
      end

    authority =
      case :binary.split(authority, HeaderUtils.at_sign()) do
        [_user, host] -> host
        [host] -> host
      end

    case split_port(authority) do
      {host, nil} when host != nil -> {host, default_port(scheme)}
      host_port -> host_port
    end
  end

  def host_port(_target), do: {nil, nil}

  defp default_port(scheme) when scheme in ["http", "ws"], do: 80
  defp default_port(scheme) when scheme in ["https", "wss"], do: 443
  defp default_port(_scheme), do: nil

  defp split_port(""), do: {nil, nil}

  # An IPv6 literal without its brackets, as `HostPattern` keeps it.
  defp split_port("[" <> rest) do
    case :binary.split(rest, "]") do
      [host, ":" <> port] -> {HeaderUtils.lower_value(host), to_port(port)}
      [host, _] -> {HeaderUtils.lower_value(host), nil}
      [_unclosed] -> {nil, nil}
    end
  end

  defp split_port(authority) do
    case :binary.split(authority, HeaderUtils.colon()) do
      [host, port] -> {HeaderUtils.lower_value(host), to_port(port)}
      [host] -> {HeaderUtils.lower_value(host), nil}
    end
  end

  defp to_port(text) do
    case Integer.parse(text) do
      {n, ""} when n > 0 and n < 65_536 -> n
      _ -> nil
    end
  end

  @doc """
  The bucket of an answer that took `ms` milliseconds: 0 under 1 ms, else
  two to a doubling, `floor(2 * log2(ms)) + 1`, at most #{@max_bucket}.
  """
  def bucket(ms) when ms < 1, do: 0
  def bucket(ms), do: min(floor(2 * :math.log2(ms)) + 1, @max_bucket)

  @doc "The time a bucket stands for, in milliseconds: the middle of its range."
  def bucket_ms(0), do: 0.5
  def bucket_ms(bucket), do: :math.pow(2, (2 * bucket - 1) / 4)

  @doc """
  The `share` (0..1) percentile of a histogram `%{bucket => n}`, in
  milliseconds, or nil when it is empty.
  """
  def percentile(histogram, share) when map_size(histogram) == 0 and is_number(share), do: nil

  def percentile(histogram, share) do
    total = histogram |> Map.values() |> Enum.sum()
    want = max(1, ceil(total * share))

    histogram
    |> Enum.sort()
    |> Enum.reduce_while(0, fn {bucket, n}, seen ->
      if seen + n >= want, do: {:halt, {:at, bucket}}, else: {:cont, seen + n}
    end)
    |> case do
      {:at, bucket} -> bucket_ms(bucket)
      _ -> nil
    end
  end

  @doc """
  This node's counts for `tenant_id` from `since` (a minute) on, summed over
  the shards: `{counts, histograms}`, `counts` `%{{system, rule | nil,
  minute} => {calls, no_answer, s4xx, s5xx, hits}}` and `histograms`
  `%{{system, minute} => %{bucket => n}}`. Called on every node by the
  watcher through `:erpc`.
  """
  def rows(tenant_id, since) do
    counts =
      select([
        {{{tenant_id, :"$1", :"$2", :"$3", :_}, :"$4", :"$5", :"$6", :"$7", :"$8"},
         [{:>=, :"$3", since}],
         [{{{{:"$1", :"$2", :"$3"}}, {{:"$4", :"$5", :"$6", :"$7", :"$8"}}}}]}
      ])
      |> Enum.reduce(%{}, fn {key, value}, acc -> Map.update(acc, key, value, &add(&1, value)) end)

    histograms =
      select([
        {{{:h, tenant_id, :"$1", :"$2", :"$3", :_}, :"$4"}, [{:>=, :"$2", since}],
         [{{:"$1", :"$2", :"$3", :"$4"}}]}
      ])
      |> Enum.reduce(%{}, fn {system, minute, bucket, n}, acc ->
        Map.update(
          acc,
          {system, minute},
          %{bucket => n},
          &Map.update(&1, bucket, n, fn m -> m + n end)
        )
      end)

    {counts, histograms}
  end

  # A read for the watcher, which asks every connected node. One that loaded
  # the code but does not run Alternera (a system test, a script) has no
  # table and counts nothing. Where Alternera runs, a missing table is a
  # fault, and the read raises.
  defp select(spec) do
    if :ets.whereis(@table) == :undefined and Process.whereis(Alternera.Supervisor) == nil,
      do: [],
      else: :ets.select(@table, spec)
  end

  @doc "Adds two count tuples."
  def add({a1, b1, c1, d1, e1}, {a2, b2, c2, d2, e2}),
    do: {a1 + a2, b1 + b2, c1 + c2, d1 + d2, e1 + e2}

  @doc """
  This node's finished minutes `from..to` for every tenant, for writing:
  `[%{tenant, system, rule, minute, calls, no_answer, s4xx, s5xx, hits,
  latency}]`, latency a list indexed by bucket.
  """
  def minutes(from, to) do
    counts =
      :ets.select(@table, [
        {{{:"$1", :"$2", :"$3", :"$4", :_}, :"$5", :"$6", :"$7", :"$8", :"$9"},
         [{:is_binary, :"$1"}, {:>=, :"$4", from}, {:"=<", :"$4", to}],
         [{{{{:"$1", :"$2", :"$3", :"$4"}}, {{:"$5", :"$6", :"$7", :"$8", :"$9"}}}}]}
      ])
      |> Enum.reduce(%{}, fn {key, value}, acc -> Map.update(acc, key, value, &add(&1, value)) end)

    latency =
      :ets.select(@table, [
        {{{:h, :"$1", :"$2", :"$3", :"$4", :_}, :"$5"}, [{:>=, :"$3", from}, {:"=<", :"$3", to}],
         [{{:"$1", :"$2", :"$3", :"$4", :"$5"}}]}
      ])
      |> Enum.reduce(%{}, fn {tenant, system, minute, bucket, n}, acc ->
        Map.update(
          acc,
          {tenant, system, minute},
          %{bucket => n},
          &Map.update(&1, bucket, n, fn m -> m + n end)
        )
      end)

    Enum.map(counts, fn {{tenant, system, rule, minute}, {calls, no_answer, s4xx, s5xx, hits}} ->
      histogram = if rule, do: %{}, else: Map.get(latency, {tenant, system, minute}, %{})

      %{
        tenant: tenant,
        system: system,
        rule: rule,
        minute: minute,
        calls: calls,
        no_answer: no_answer,
        s4xx: s4xx,
        s5xx: s5xx,
        hits: hits,
        latency: latency_list(histogram)
      }
    end)
  end

  @doc "A histogram as a list indexed by bucket, without trailing zeros."
  def latency_list(histogram) when map_size(histogram) == 0, do: []

  def latency_list(histogram) do
    top = histogram |> Map.keys() |> Enum.max()
    Enum.map(0..top, &Map.get(histogram, &1, 0))
  end

  @doc "A latency list back to `%{bucket => n}`."
  def latency_map(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reject(fn {n, _} -> n == 0 end)
    |> Map.new(fn {n, b} -> {b, n} end)
  end

  @doc "The last minute written to the database by this node, or nil."
  def flushed_through do
    case :ets.lookup(@table, :flushed_through) do
      [{_, minute}] -> minute
      [] -> nil
    end
  end

  @doc "Records the last minute written."
  def put_flushed_through(minute), do: :ets.insert(@table, {:flushed_through, minute})

  @doc "Drops the rows of minutes before `minute`."
  def prune(minute) do
    :ets.select_delete(@table, [
      {{{:"$1", :_, :_, :"$2", :_}, :_, :_, :_, :_, :_},
       [{:is_binary, :"$1"}, {:<, :"$2", minute}], [true]},
      {{{:h, :_, :_, :"$1", :_, :_}, :_}, [{:<, :"$1", minute}], [true]},
      {{{:c, :_, :_, :_, :"$1", :_}, :_, :_, :_}, [{:<, :"$1", minute}], [true]},
      {{{:u, :_, :"$1", :_, :_}, :_, :_}, [{:<, :"$1", minute}], [true]},
      {{{:p, :_, :_, :_}, :"$1"}, [{:<, :"$1", minute}], [true]}
    ])
  end

  @doc """
  Forgets which unnamed hosts each tenant counts, so that the next hour
  admits up to the limit again. `Alerts.Live` calls it hourly.
  """
  def reset_hosts do
    :ets.select_delete(@table, [
      {{{:hosts, :_, :_}}, [], [true]},
      {{{:host_count, :_}, :_}, [], [true]}
    ])
  end

  @doc """
  This node's 4xx answers by API and client from `since` (a minute) on,
  summed over the shards: `%{{api, client, minute} => {s4xx, refused, s429}}`.
  """
  def refusals(tenant_id, since) do
    select([
      {{{:c, tenant_id, :"$1", :"$2", :"$3", :_}, :"$4", :"$5", :"$6"}, [{:>=, :"$3", since}],
       [{{{{:"$1", :"$2", :"$3"}}, {{:"$4", :"$5", :"$6"}}}}]}
    ])
    |> Enum.reduce(%{}, fn {key, {a, b, c}}, acc ->
      Map.update(acc, key, {a, b, c}, fn {x, y, z} -> {x + a, y + b, z + c} end)
    end)
  end

  @doc """
  This node's tunnels passed through for want of a certificate from `since`
  (a minute) on: `%{{subject, minute} => n}`. A row counts all its tunnels
  on the last one's subject.
  """
  def uninspected(tenant_id, since) do
    select([
      {{{:u, tenant_id, :"$1", :_, :_}, :"$2", :"$3"}, [{:>=, :"$1", since}],
       [{{:"$3", :"$1", :"$2"}}]}
    ])
    |> Enum.reduce(%{}, fn {subject, minute, n}, acc ->
      Map.update(acc, {subject, minute}, n, &(&1 + n))
    end)
  end

  @doc "This node's pipelines in calls that met own rule `rule_id`, with the last minute: `%{pipeline => minute}`."
  def rule_pipelines(tenant_id, rule_id) do
    select([{{{:p, tenant_id, rule_id, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Map.new()
  end

  @doc "Drops every row (tests)."
  def reset do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end
end
