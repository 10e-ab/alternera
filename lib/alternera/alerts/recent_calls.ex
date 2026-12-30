defmodule Alternera.Alerts.RecentCalls do
  @moduledoc """
  What one alert's page shows of the calls to the system it is about, read
  from the recorded exchanges (`http_exchanges`), as `Landscape.Calls`
  reads them for a system's page:

    * the calls per minute over the hour up to now, or up to when the alert
      ended (60 minutes, every one present, zero when quiet), refused ones
      apart;
    * the flows (pipelines) those calls went through in that hour, with how
      many of their calls were refused: what the alert touches;
    * how many calls were refused since the alert opened, at most the last
      24 hours;
    * the last refused call in that time: when, the method, the URL without
      its query string, the status, how long it took and the start of a
      text answer.

  A call is **refused** as `Landscape.Calls` counts **failed**: no status
  at all, or a status of 500 or more. A call's host is the host of
  `forwarded_url`, else of `url`, and `Landscape.Matcher` gives it to the
  system, so a call to a port another system owns is not counted.

  The reads are bounded by the UUIDv7 `id`, as `Landscape.Calls`'s are:
  one grouped read per host over the whole window finds the system's hosts,
  and the minutes, the flows and the last refused call are read for those
  hosts alone.
  """

  require Logger

  alias Alternera.DataMasker
  alias Alternera.Landscape.Matcher
  alias Alternera.Partition.UUIDv7
  alias Alternera.Repo

  @minutes 60
  @longest_s 24 * 3600
  @body_chars 300

  @host_sql "substring(coalesce(forwarded_url, url) from '^[A-Za-z]+://(?:[^@/]*@)?([^/:?#]+)')"
  @port_sql "nullif(substring(coalesce(forwarded_url, url) from '^[A-Za-z]+://(?:[^@/]*@)?[^/:?#]+:([0-9]+)'), '')::int"
  @refused_sql "(status_code is null or status_code >= 500)"

  @type minute :: {NaiveDateTime.t(), non_neg_integer(), non_neg_integer()}

  @type t :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          since: DateTime.t(),
          whole_alert?: boolean(),
          hosts: [String.t()],
          minutes: [minute()],
          calls: non_neg_integer(),
          refused: non_neg_integer(),
          refused_since: non_neg_integer(),
          flows: [
            %{pipeline_id: String.t() | nil, calls: non_neg_integer(), refused: non_neg_integer()}
          ],
          last_refused: map() | nil
        }

  @doc "How many minutes the chart covers."
  def minutes, do: @minutes

  @doc """
  Reads the calls to `system_id` (given to it by `matcher`) for an alert
  that opened at `opened_at` and ended at `ended_at` (nil while open), the
  last answer masked for a reader of `scope` (`MaskingAccess.scope/2`).
  """
  @spec read(
          String.t(),
          Matcher.t(),
          String.t(),
          DateTime.t(),
          DateTime.t() | nil,
          DataMasker.scope()
        ) :: {:ok, t()} | {:error, term()}
  def read(tenant_id, %Matcher{} = matcher, system_id, opened_at, ended_at, scope) do
    to = ended_at || DateTime.utc_now()

    from =
      to
      |> DateTime.truncate(:second)
      |> Map.put(:second, 0)
      |> DateTime.add(-(@minutes - 1) * 60)

    longest = DateTime.add(to, -@longest_s, :second)
    whole? = DateTime.compare(opened_at, longest) != :lt
    since = if whole?, do: opened_at, else: longest
    wide = Enum.min([from, since], DateTime)

    with {:ok, tenant} <- Ecto.UUID.dump(tenant_id),
         upper = bound(UUIDv7.upper_bound(to)),
         {:ok, host_rows} <-
           query(per_host_sql(), [
             tenant,
             bound(UUIDv7.from_datetime(wide)),
             upper,
             bound(UUIDv7.from_datetime(since))
           ]) do
      owned =
        host_rows
        |> Enum.filter(fn [host, port | _] ->
          host && Matcher.system_for(matcher, host, port) == system_id
        end)

      places = MapSet.new(owned, fn [host, port | _] -> {host, port} end)
      hosts = owned |> Enum.map(&hd/1) |> Enum.uniq() |> Enum.sort()
      base = %{from: from, to: to, since: since, whole_alert?: whole?, hosts: hosts}

      if hosts == [] do
        {:ok, Map.merge(base, empty(from))}
      else
        hour = [tenant, bound(UUIDv7.from_datetime(from)), upper, hosts]

        with {:ok, minute_rows} <- query(per_minute_sql(), hour),
             {:ok, flow_rows} <- query(per_flow_sql(), hour),
             {:ok, last_rows} <-
               query(last_refused_sql(), [
                 tenant,
                 bound(UUIDv7.from_datetime(since)),
                 upper,
                 hosts
               ]) do
          minute_rows = Enum.filter(minute_rows, &owned?(&1, places))
          series = fill(steps(from), minute_rows)

          {:ok,
           Map.merge(base, %{
             minutes: series,
             calls: series |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
             refused: series |> Enum.map(&elem(&1, 2)) |> Enum.sum(),
             refused_since: owned |> Enum.map(&Enum.at(&1, 2)) |> Enum.sum(),
             flows: flows(Enum.filter(flow_rows, &owned?(&1, places))),
             last_refused: last_rows |> Enum.find(&owned?(&1, places)) |> last_call(scope)
           })}
        end
      end
    end
  end

  defp empty(from),
    do: %{
      minutes: Enum.map(steps(from), &{&1, 0, 0}),
      calls: 0,
      refused: 0,
      refused_since: 0,
      flows: [],
      last_refused: nil
    }

  defp bound(uuid), do: Ecto.UUID.dump!(uuid)

  defp owned?([host, port | _], places), do: MapSet.member?(places, {host, port})

  defp query(sql, params) do
    case Repo.query(sql, params, timeout: 30_000) do
      {:ok, %{rows: rows}} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error("Alerts.RecentCalls: the read of recorded calls failed: #{inspect(error)}")
        {:error, error}
    end
  end

  # A simulation's calls opened no alert (`Streaming.Recording`).
  defp window_where,
    do: "tenant_id = $1 and id >= $2 and id <= $3 and simulation_run_id is null"

  # Every host and port called in the window, with the calls refused since
  # the alert opened ($4): the system's hosts are picked from these.
  defp per_host_sql do
    """
    select #{@host_sql} as host, #{@port_sql} as port,
           count(*) filter (where #{@refused_sql} and id >= $4)
    from http_exchanges where #{window_where()}
    group by 1, 2
    """
  end

  defp per_minute_sql do
    """
    select #{@host_sql} as host, #{@port_sql} as port,
           date_trunc('minute', requested_at), count(*),
           count(*) filter (where #{@refused_sql})
    from http_exchanges where #{window_where()} and #{@host_sql} = any($4)
    group by 1, 2, 3
    """
  end

  defp per_flow_sql do
    """
    select host, port, pipeline_id, count(*), count(*) filter (where refused)
    from (
      select #{@host_sql} as host, #{@port_sql} as port, #{@refused_sql} as refused,
             unnest(case when cardinality(applied_pipeline_ids) > 0
                         then applied_pipeline_ids else array[null::uuid] end) as pipeline_id
      from http_exchanges where #{window_where()} and #{@host_sql} = any($4)
    ) calls
    group by 1, 2, 3
    """
  end

  # The last refused calls to the hosts, newest first; the first one on a
  # port the system owns is the one shown. A few more than one, since a
  # host's other port may belong to another system.
  defp last_refused_sql do
    """
    select #{@host_sql} as host, #{@port_sql} as port, id, requested_at, method,
           coalesce(forwarded_url, url), status_code, response_time_us,
           case when response_storage_type = 'inline_text' then response_text_body end
    from http_exchanges
    where #{window_where()} and #{@refused_sql} and #{@host_sql} = any($4)
    order by id desc
    limit 20
    """
  end

  defp last_call(nil, _scope), do: nil

  defp last_call([_host, _port, id, at, method, url, status, time_us, body], scope) do
    %{
      id: Ecto.UUID.load!(id),
      at: utc(at),
      method: method,
      url: url |> to_string() |> :binary.split("?") |> hd(),
      status: status,
      time_ms: time_us && round(time_us / 1000),
      # Masked whole, then cut: a masked value may straddle the cut.
      body: body && body |> DataMasker.mask_body(scope) |> String.slice(0, @body_chars)
    }
  end

  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp utc(at), do: at

  defp steps(from) do
    first = DateTime.to_naive(from)
    Enum.map(0..(@minutes - 1), &NaiveDateTime.add(first, &1 * 60, :second))
  end

  defp fill(steps, rows) do
    counts =
      Enum.reduce(rows, %{}, fn [_host, _port, at, calls, refused], acc ->
        key = NaiveDateTime.truncate(at, :second)
        Map.update(acc, key, {calls, refused}, fn {c, r} -> {c + calls, r + refused} end)
      end)

    Enum.map(steps, fn step ->
      {calls, refused} = Map.get(counts, NaiveDateTime.truncate(step, :second), {0, 0})
      {step, calls, refused}
    end)
  end

  defp flows(rows) do
    rows
    |> Enum.group_by(fn [_host, _port, pipeline | _] -> pipeline && Ecto.UUID.load!(pipeline) end)
    |> Enum.map(fn {pipeline_id, rows} ->
      %{
        pipeline_id: pipeline_id,
        calls: rows |> Enum.map(&Enum.at(&1, 3)) |> Enum.sum(),
        refused: rows |> Enum.map(&Enum.at(&1, 4)) |> Enum.sum()
      }
    end)
    |> Enum.sort_by(&{is_nil(&1.pipeline_id), -&1.refused, -&1.calls})
  end
end
