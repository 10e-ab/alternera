defmodule Alternera.Landscape.Calls do
  @moduledoc """
  The calls Alternera made to each system over a window, read from the
  recorded exchanges (`http_exchanges`): how many, how many failed, the
  typical answer time, the calls per hour or day, the last call, and which
  pipelines (flows) and which clients the calls came through.

  `Landscape.Traffic` counts connections and bytes on the wire; this module
  counts HTTP calls, which is what a person means by "calls" and "failed".
  Only recorded exchanges are counted: traffic a tenant does not record is
  not here.

  ## How a call finds its system and its flow

  A call's host is the host of the URL it was sent to: `forwarded_url`
  when the proxy rewrote it (a reverse site's upstream), else `url`.
  `Landscape.Matcher` gives that host and port to a system, as it does for
  connections. The flows are the pipelines that ran on the call
  (`applied_pipeline_ids`); a call no pipeline touched counts under `nil`.
  The client is the recorded client (`client_name`, and `client_ref`,
  `client:<id>` for a known client) or, for a call through a reverse site,
  the site (`reverse_site_id`). A system that owns that client or site
  (`ExternalSystem`'s `callers`) is the one calling.

  A call a pipeline's Request step made (`parent_exchange_id`, the request
  whose pipeline made it) is told from the request that set it off: its
  client is that request's client or site, not the stand-in client the
  call goes out as, and its flow is that request's last applied pipeline,
  the one that serves the route (the pipelines before it, a request context
  or an error mapping, run on every request). Which pipeline made the call
  is not recorded on the row (`ForwardCall`'s `made_by` reaches only the
  call counts), so the last applied one stands for it. The call's own
  first pipeline, the forward-side one that signed it, is kept as
  `signer_id`, and `made_by_pipeline?` marks the row. One level is
  followed: a call made by a call is told from its direct parent.

  ## Figures

    * **failed**: no status at all, or a status of 500 or more. A 4xx is the
      system's answer to a bad request, not a failure of the system.
    * **typical answer**: the median of `response_time_us`. Per host it is
      exact; a system with several hosts takes the median of its hosts'
      medians weighted by their calls, which is close enough for a page and
      avoids reading every call.

  The read is three grouped queries over the tenant's partition, bounded by
  the UUIDv7 `id` (the primary key leads with the tenant and the id), so a
  window costs a range scan of the tenant's calls in it.
  """

  require Logger

  alias Alternera.Landscape.Matcher
  alias Alternera.Partition.UUIDv7
  alias Alternera.Repo

  @host_sql "substring(coalesce(forwarded_url, url) from '^[A-Za-z]+://(?:[^@/]*@)?([^/:?#]+)')"
  @port_sql "nullif(substring(coalesce(forwarded_url, url) from '^[A-Za-z]+://(?:[^@/]*@)?[^/:?#]+:([0-9]+)'), '')::int"
  @failed_sql "(status_code is null or status_code >= 500)"

  @type summary :: %{
          calls: non_neg_integer(),
          failed: non_neg_integer(),
          typical_ms: number() | nil,
          last_at: NaiveDateTime.t() | nil,
          series: [{NaiveDateTime.t(), non_neg_integer(), non_neg_integer()}],
          flows: [
            %{pipeline_id: String.t() | nil, calls: non_neg_integer(), failed: non_neg_integer()}
          ],
          clients: [
            %{
              pipeline_id: String.t() | nil,
              client_name: String.t() | nil,
              client_ref: String.t() | nil,
              reverse_site_id: String.t() | nil,
              made_by_pipeline?: boolean(),
              signer_id: String.t() | nil,
              calls: non_neg_integer(),
              failed: non_neg_integer()
            }
          ]
        }

  @type t :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          bucket: :hour | :day,
          systems: %{String.t() => summary()},
          hosts: %{{String.t(), pos_integer() | nil} => map()},
          host_flows: %{String.t() => [String.t()]}
        }

  @doc """
  Reads the tenant's calls over `from..to` and gives them to the systems of
  `matcher`. `bucket` is `:hour` or `:day`, the step of each summary's
  `series` (every step of the window is present, zero when quiet).
  """
  @spec read(String.t(), Matcher.t(), DateTime.t(), DateTime.t(), :hour | :day) ::
          {:ok, t()} | {:error, term()}
  def read(tenant_id, %Matcher{} = matcher, from, to, bucket \\ :day)
      when bucket in [:hour, :day] do
    with {:ok, tenant} <- Ecto.UUID.dump(tenant_id),
         lower = Ecto.UUID.dump!(UUIDv7.from_datetime(from)),
         upper = Ecto.UUID.dump!(UUIDv7.upper_bound(to)),
         {:ok, hosts} <- query(per_host_sql(), [tenant, lower, upper]),
         {:ok, buckets} <- query(per_bucket_sql(bucket), [tenant, lower, upper]),
         {:ok, flows} <- query(per_flow_sql(), [tenant, lower, upper]) do
      {:ok, assemble(matcher, from, to, bucket, hosts, buckets, flows)}
    end
  end

  @doc "The summary of `system_id`, or an empty one."
  @spec for_system(t(), String.t()) :: summary()
  def for_system(%{systems: systems} = calls, system_id),
    do: Map.get(systems, system_id) || empty(calls)

  @doc "The calls to `host` on any port: `{calls, failed}`."
  @spec host_calls(t(), String.t()) :: {non_neg_integer(), non_neg_integer()}
  def host_calls(%{hosts: hosts}, host) do
    hosts
    |> Map.values()
    |> Enum.filter(&(&1.host == host))
    |> Enum.reduce({0, 0}, fn row, {calls, failed} -> {calls + row.calls, failed + row.failed} end)
  end

  @doc "The failure rate of a summary, a float from 0 to 1, or `nil` with no calls."
  @spec failure_rate(summary()) :: float() | nil
  def failure_rate(%{calls: 0}), do: nil
  def failure_rate(%{calls: calls, failed: failed}), do: failed / calls

  defp query(sql, params) do
    case Repo.query(sql, params, timeout: 30_000) do
      {:ok, %{rows: rows}} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error("Landscape.Calls: the read of recorded calls failed: #{inspect(error)}")
        {:error, error}
    end
  end

  # The systems' real traffic: a simulation's calls are left out.
  defp window_where,
    do: "tenant_id = $1 and id >= $2 and id <= $3 and simulation_run_id is null"

  defp per_host_sql do
    """
    select #{@host_sql} as host, #{@port_sql} as port, count(*),
           count(*) filter (where #{@failed_sql}),
           percentile_cont(0.5) within group (order by response_time_us),
           max(requested_at)
    from http_exchanges where #{window_where()}
    group by 1, 2
    """
  end

  defp per_bucket_sql(bucket) do
    """
    select #{@host_sql} as host, #{@port_sql} as port,
           date_trunc('#{bucket}', requested_at), count(*),
           count(*) filter (where #{@failed_sql})
    from http_exchanges where #{window_where()}
    group by 1, 2, 3
    """
  end

  # A call with a parent is told from the parent's client and its last
  # applied pipeline (see the moduledoc); the parent is read whatever the
  # window, by the tenant and its id (the primary key).
  defp per_flow_sql do
    """
    select host, port, pipeline_id, client_name, reverse_site_id, count(*),
           count(*) filter (where failed), client_ref, made, signer_id
    from (
      select calls.host, calls.port, calls.failed,
             case when p.id is null then calls.client_name else p.client_name end as client_name,
             case when p.id is null then calls.reverse_site_id else p.reverse_site_id end
               as reverse_site_id,
             case when p.id is null then calls.client_ref else p.client_ref end as client_ref,
             p.id is not null as made,
             case when p.id is not null then calls.applied_pipeline_ids[1] end as signer_id,
             unnest(case
                      when p.id is not null
                        then array[p.applied_pipeline_ids[cardinality(p.applied_pipeline_ids)]]
                      when cardinality(calls.applied_pipeline_ids) > 0
                        then calls.applied_pipeline_ids
                      else array[null::uuid] end) as pipeline_id
      from (
        select #{@host_sql} as host, #{@port_sql} as port, client_name, reverse_site_id,
               client_ref, #{@failed_sql} as failed, applied_pipeline_ids, parent_exchange_id
        from http_exchanges where #{window_where()}
      ) calls
      left join http_exchanges p on p.tenant_id = $1 and p.id = calls.parent_exchange_id
    ) flows
    group by 1, 2, 3, 4, 5, 8, 9, 10
    """
  end

  defp assemble(matcher, from, to, bucket, host_rows, bucket_rows, flow_rows) do
    owner = fn host, port -> host && Matcher.system_for(matcher, host, port) end
    steps = steps(from, to, bucket)

    hosts =
      host_rows
      |> Enum.reject(fn [host | _] -> is_nil(host) end)
      |> Enum.map(fn [host, port, calls, failed, median_us, last] ->
        %{
          host: host,
          port: port,
          system_id: owner.(host, port),
          calls: calls,
          failed: failed,
          median_us: median_us,
          last_at: last
        }
      end)

    by_system = Enum.group_by(hosts, & &1.system_id)

    series =
      bucket_rows
      |> Enum.group_by(fn [host, port | _] -> owner.(host, port) end)

    flows = Enum.group_by(flow_rows, fn [host, port | _] -> owner.(host, port) end)

    systems =
      by_system
      |> Map.delete(nil)
      |> Map.new(fn {system_id, rows} ->
        {system_id,
         %{
           calls: sum(rows, :calls),
           failed: sum(rows, :failed),
           typical_ms: typical_ms(rows),
           last_at: rows |> Enum.map(& &1.last_at) |> Enum.reject(&is_nil/1) |> max_or_nil(),
           series: fill(steps, Map.get(series, system_id, [])),
           flows: flows_of(Map.get(flows, system_id, [])),
           clients: clients_of(Map.get(flows, system_id, []))
         }}
      end)

    host_flows =
      flow_rows
      |> Enum.filter(fn [host, _port, pipeline | _] -> host && pipeline end)
      |> Enum.group_by(fn [host | _] -> host end, fn [_host, _port, pipeline | _] ->
        uuid(pipeline)
      end)
      |> Map.new(fn {host, ids} -> {host, Enum.uniq(ids)} end)

    %{
      from: from,
      to: to,
      bucket: bucket,
      steps: steps,
      systems: systems,
      hosts: Map.new(hosts, &{{&1.host, &1.port}, &1}),
      host_flows: host_flows
    }
  end

  defp empty(%{steps: steps}),
    do: %{
      calls: 0,
      failed: 0,
      typical_ms: nil,
      last_at: nil,
      series: Enum.map(steps, &{&1, 0, 0}),
      flows: [],
      clients: []
    }

  defp sum(rows, key), do: rows |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum()

  defp max_or_nil([]), do: nil
  defp max_or_nil(list), do: Enum.max(list, NaiveDateTime)

  # The median of the hosts' medians weighted by their calls.
  defp typical_ms(rows) do
    weighted =
      rows
      |> Enum.reject(&is_nil(&1.median_us))
      |> Enum.sort_by(& &1.median_us)

    total = sum(weighted, :calls)

    if total == 0 do
      nil
    else
      half = total / 2

      Enum.reduce_while(weighted, 0, fn row, seen ->
        seen = seen + row.calls
        if seen >= half, do: {:halt, {:found, row.median_us}}, else: {:cont, seen}
      end)
      |> case do
        {:found, us} -> Float.round(us / 1000, 1)
        _ -> nil
      end
    end
  end

  defp steps(from, to, bucket) do
    unit = if bucket == :hour, do: 3600, else: 86_400
    first = truncate(DateTime.to_naive(from), bucket)
    last = truncate(DateTime.to_naive(to), bucket)

    first
    |> Stream.iterate(&NaiveDateTime.add(&1, unit, :second))
    |> Enum.take_while(&(NaiveDateTime.compare(&1, last) != :gt))
  end

  defp truncate(%NaiveDateTime{} = at, :hour),
    do: %{at | minute: 0, second: 0, microsecond: {0, 0}}

  defp truncate(%NaiveDateTime{} = at, :day),
    do: %{at | hour: 0, minute: 0, second: 0, microsecond: {0, 0}}

  defp fill(steps, rows) do
    counts =
      Enum.reduce(rows, %{}, fn [_host, _port, at, calls, failed], acc ->
        key = NaiveDateTime.truncate(at, :second)
        Map.update(acc, key, {calls, failed}, fn {c, f} -> {c + calls, f + failed} end)
      end)

    Enum.map(steps, fn step ->
      {calls, failed} = Map.get(counts, NaiveDateTime.truncate(step, :second), {0, 0})
      {step, calls, failed}
    end)
  end

  defp flows_of(rows) do
    rows
    |> Enum.group_by(fn [_host, _port, pipeline | _] -> uuid(pipeline) end)
    |> Enum.map(fn {pipeline_id, rows} ->
      %{
        pipeline_id: pipeline_id,
        calls: rows |> Enum.map(&Enum.at(&1, 5)) |> Enum.sum(),
        failed: rows |> Enum.map(&Enum.at(&1, 6)) |> Enum.sum()
      }
    end)
    |> Enum.sort_by(&{is_nil(&1.pipeline_id), -&1.calls})
  end

  defp clients_of(rows) do
    rows
    |> Enum.group_by(fn [_host, _port, pipeline, client, site, _calls, _failed, ref, made, signer] ->
      {uuid(pipeline), client, uuid(site), ref, made, uuid(signer)}
    end)
    |> Enum.map(fn {{pipeline_id, client, site_id, ref, made, signer_id}, rows} ->
      %{
        pipeline_id: pipeline_id,
        client_name: client,
        client_ref: ref,
        reverse_site_id: site_id,
        made_by_pipeline?: made == true,
        signer_id: signer_id,
        calls: rows |> Enum.map(&Enum.at(&1, 5)) |> Enum.sum(),
        failed: rows |> Enum.map(&Enum.at(&1, 6)) |> Enum.sum()
      }
    end)
    |> Enum.sort_by(&(-&1.calls))
  end

  defp uuid(nil), do: nil
  defp uuid(<<_::128>> = raw), do: Ecto.UUID.load!(raw)
  defp uuid(text) when is_binary(text), do: text
end
