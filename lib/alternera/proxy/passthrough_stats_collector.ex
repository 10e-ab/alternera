defmodule Alternera.Proxy.PassthroughStatsCollector do
  @moduledoc """
  GenServer that collects and aggregates passthrough traffic statistics.

  Uses ETS for real-time statistics with tenant isolation.
  Periodically flushes aggregated data to the database.
  """

  use GenServer
  require Logger

  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.QueryFilters
  alias Alternera.Settings.Defaults
  alias Alternera.TrafficRepo

  @ets_table :passthrough_stats
  # Removed broadcast interval - now broadcasting immediately

  defp default_flush_interval,
    do: Defaults.monitoring(:stats_flush_interval_ms, 60_000)

  defp default_cleanup_interval,
    do: Defaults.monitoring(:stats_cleanup_interval_ms, 300_000)

  # Client API

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  # The host of a record is the one the client asked for, and is counted
  # before any upstream answers, so a client sending a new name per request
  # could grow one minute's term without bound: every record copied the
  # whole term out of ETS and back, and the minute's flush wrote one row per
  # host. A tenant keeps at most @max_hosts_per_minute hosts per type and
  # minute; the rest are counted under @other_host.
  @max_hosts_per_minute 1_000
  @other_host "(other hosts)"

  # Records are casts to this one process; past this many waiting a record
  # is dropped (and counted in telemetry) rather than queued without end.
  @max_queued_records 10_000

  @doc false
  def max_hosts_per_minute, do: @max_hosts_per_minute

  @doc false
  def other_host, do: @other_host

  @doc """
  Records a passthrough request for a specific tenant. Dropped, with a
  `[:alternera, :passthrough_stats, :dropped]` telemetry event, while the
  collector has more than #{@max_queued_records} records waiting.
  """
  def record_passthrough_request(tenant_id, metrics) do
    case Process.whereis(__MODULE__) do
      nil ->
        :ok

      pid ->
        case Process.info(pid, :message_queue_len) do
          {:message_queue_len, queued} when queued > @max_queued_records ->
            :telemetry.execute([:alternera, :passthrough_stats, :dropped], %{count: 1}, %{
              tenant_id: tenant_id
            })

            :ok

          _ ->
            GenServer.cast(pid, {:record, tenant_id, metrics})
        end
    end
  end

  @doc """
  Gets current statistics for a specific tenant.
  """
  def get_current_stats(tenant_id) do
    GenServer.call(__MODULE__, {:get_stats, tenant_id})
  end

  @doc """
  Aggregated stats for a tenant over the last `time_range_minutes`.

  `:until` pins the end of the window to a given instant instead of "now", which
  is what a frozen (paused) view needs so the summary cards and the host list
  below them describe the same window.
  """
  def get_stats_for_time_range(tenant_id, time_range_minutes, opts \\ []) do
    GenServer.call(
      __MODULE__,
      {:get_stats_for_time_range, tenant_id, time_range_minutes, Keyword.get(opts, :until)}
    )
  end

  @doc """
  Gets historical statistics for a specific tenant.
  """
  def get_historical_stats(tenant_id, hours \\ 1) do
    GenServer.call(__MODULE__, {:get_historical, tenant_id, hours})
  end

  @doc """
  Forces a flush to the database.
  """
  def flush_to_database do
    GenServer.call(__MODULE__, :flush)
  end

  @doc """
  Gets all hosts with passthrough traffic for a tenant.
  Combines current ETS data with historical database data.

  Options:
    - page: Page number (default: 1)
    - per_page: Items per page (default: 20)
    - sort_by: :last_accessed | :total_traffic | :name (default: :last_accessed)
    - sort_order: :asc | :desc (default: :desc)
    - search: String to filter host names
  """
  def get_all_hosts(tenant_id, opts \\ []) do
    GenServer.call(__MODULE__, {:get_all_hosts, tenant_id, opts})
  end

  # Server Callbacks

  @impl true
  def init(opts) do
    # Create ETS table for stats (or use existing one if it exists)
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [:named_table, :public, :set, {:write_concurrency, true}])

      _tid ->
        # Table already exists, use it
        :ok
    end

    # Get intervals from opts or use defaults
    flush_interval = Keyword.get(opts, :flush_interval, default_flush_interval())
    cleanup_interval = Keyword.get(opts, :cleanup_interval, default_cleanup_interval())

    # Schedule periodic tasks
    schedule_flush(flush_interval)
    schedule_cleanup(cleanup_interval)

    state = %{
      flush_interval: flush_interval,
      cleanup_interval: cleanup_interval
    }

    {:ok, state}
  end

  @impl true
  def handle_cast({:record, tenant_id, metrics}, state) do
    # Validate tenant_id
    if is_binary(tenant_id) and tenant_id != "" do
      record_metrics(tenant_id, metrics)
    else
      Logger.warning("Invalid tenant_id received: #{inspect(tenant_id)}")
    end

    {:noreply, state}
  end

  @impl true
  def handle_call({:get_stats, tenant_id}, _from, state) do
    # Get stats for the last minute only (current behavior)
    stats = get_tenant_stats(tenant_id)
    {:reply, stats, state}
  end

  @impl true
  def handle_call({:get_stats_for_time_range, tenant_id, minutes, until}, _from, state) do
    stats = get_aggregated_stats_for_time_range(tenant_id, minutes, until)
    {:reply, stats, state}
  end

  @impl true
  def handle_call({:get_historical, tenant_id, hours}, _from, state) do
    # For now, return stats from database
    # In a real implementation, we might cache recent data in ETS
    historical = fetch_historical_stats(tenant_id, hours)
    {:reply, historical, state}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    result = perform_flush()
    {:reply, result, state}
  end

  @impl true
  def handle_call(:cleanup, _from, state) do
    perform_cleanup()
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:get_all_hosts, tenant_id, opts}, _from, state) do
    hosts_data = get_aggregated_hosts(tenant_id, opts)
    {:reply, hosts_data, state}
  end

  @impl true
  def handle_info(:flush, state) do
    perform_flush()
    schedule_flush(state.flush_interval)
    {:noreply, state}
  end

  # Removed periodic broadcast - now broadcasting immediately on each update

  @impl true
  def handle_info(:cleanup, state) do
    perform_cleanup()
    schedule_cleanup(state.cleanup_interval)
    {:noreply, state}
  end

  # Private Functions

  defp record_metrics(tenant_id, metrics) do
    # Get current minute as key
    period_minute = get_current_minute()
    key = {tenant_id, period_minute}

    # Get or initialize stats for this tenant/period
    stats =
      case :ets.lookup(@ets_table, key) do
        [{^key, existing}] -> existing
        [] -> initialize_stats(tenant_id, period_minute)
      end

    # Update stats based on metric type
    updated_stats = update_stats(stats, metrics)

    # Store back in ETS
    :ets.insert(@ets_table, {key, updated_stats})

    # Broadcast the update immediately, to a page that watches: the stats
    # message copies the minute's term out of ETS once more.
    tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(tenant_id)

    if Alternera.StreamBuffer.watched?(Alternera.StreamTypes.passthrough_stats(tenant_id_str)) do
      broadcast_host_update(tenant_id, metrics)
      broadcast_stats_update(tenant_id)
    end
  end

  defp initialize_stats(tenant_id, period_start) do
    %{
      tenant_id: tenant_id,
      period_start: period_start,
      intentional: %{
        connections: 0,
        bytes_sent: 0,
        bytes_received: 0,
        hosts: %{}
      },
      fallback: %{
        count: 0,
        reasons: %{},
        hosts: %{}
      },
      http: %{
        requests: 0,
        bytes_sent: 0,
        bytes_received: 0,
        total_response_time: 0,
        min_response_time: nil,
        max_response_time: nil,
        status_codes: %{},
        hosts: %{},
        reasons: %{}
      },
      last_updated: DateTime.utc_now()
    }
  end

  # A tunnel is counted when it opens (`Connect.handle_passthrough_connect/6`'s
  # connection event) and its bytes when it closes (`Connect.tunnel_data/5`,
  # `connection_count: 0`); a record that names no count is one connection.
  defp update_stats(stats, %{type: :https_passthrough} = metrics) do
    intentional = stats.intentional
    reason = Map.get(metrics, :reason)
    connections = Map.get(metrics, :connection_count, 1)

    updated_intentional = %{
      connections: intentional.connections + connections,
      bytes_sent: intentional.bytes_sent + Map.get(metrics, :bytes_sent, 0),
      bytes_received: intentional.bytes_received + Map.get(metrics, :bytes_received, 0),
      hosts: update_host_count(intentional, Map.get(metrics, :host), reason, metrics, connections)
    }

    %{stats | intentional: updated_intentional, last_updated: DateTime.utc_now()}
  end

  defp update_stats(stats, %{type: :https_fallback} = metrics) do
    fallback = stats.fallback
    reason = Map.get(metrics, :reason, :unknown)

    updated_fallback = %{
      count: fallback.count + 1,
      reasons: Map.update(fallback.reasons, reason, 1, &(&1 + 1)),
      hosts: update_host_count(fallback, Map.get(metrics, :host), reason, %{}, 1)
    }

    %{stats | fallback: updated_fallback, last_updated: DateTime.utc_now()}
  end

  defp update_stats(stats, %{type: :http_passthrough} = metrics) do
    http = stats.http
    response_time = Map.get(metrics, :response_time_us, 0)
    status_code = Map.get(metrics, :status_code, 0)
    reason = Map.get(metrics, :reason)

    requests = Map.get(metrics, :request_count, 1)

    updated_http = %{
      requests: http.requests + requests,
      bytes_sent: http.bytes_sent + Map.get(metrics, :bytes_sent, 0),
      bytes_received: http.bytes_received + Map.get(metrics, :bytes_received, 0),
      total_response_time: http.total_response_time + response_time,
      min_response_time: min_value(http.min_response_time, response_time),
      max_response_time: max_value(http.max_response_time, response_time),
      status_codes: Map.update(http.status_codes, status_code, 1, &(&1 + 1)),
      hosts: update_host_count(http, Map.get(metrics, :host), reason, metrics, requests),
      # Keep global reasons for stats box aggregation
      reasons:
        if(reason,
          do: Map.update(Map.get(http, :reasons, %{}), reason, 1, &(&1 + 1)),
          else: Map.get(http, :reasons, %{})
        )
    }

    %{stats | http: updated_http, last_updated: DateTime.utc_now()}
  end

  defp update_stats(stats, _metrics) do
    # Unknown type, just return unchanged
    stats
  end

  # Bytes are counted per host, not only per type: the hosts table shows each
  # host's own traffic, and a split of the type's total by connection count
  # gives a host the bytes of every other host that shared the minute.
  # A fallback passes no metrics — its rows carry no bytes.
  # `count` is what the record adds to the host's connections or requests,
  # the same as it adds to the type's.
  defp update_host_count(type_stats, host_or_nil, reason, metrics, count)

  defp update_host_count(type_stats, nil, _reason, _metrics, _count), do: type_stats.hosts

  defp update_host_count(type_stats, host, reason, metrics, count)
       when map_size(type_stats.hosts) >= @max_hosts_per_minute and
              not is_map_key(type_stats.hosts, host) do
    do_update_host_count(type_stats, @other_host, reason, metrics, count)
  end

  defp update_host_count(type_stats, host, reason, metrics, count),
    do: do_update_host_count(type_stats, host, reason, metrics, count)

  defp do_update_host_count(type_stats, host, reason, metrics, count) do
    bytes_sent = Map.get(metrics, :bytes_sent, 0)
    bytes_received = Map.get(metrics, :bytes_received, 0)

    Map.update(
      type_stats.hosts,
      host,
      %{
        count: count,
        reasons: if(reason, do: %{reason => 1}, else: %{}),
        bytes_sent: bytes_sent,
        bytes_received: bytes_received
      },
      fn existing ->
        # Handle both old format (integer) and new format (map)
        current_count = if is_integer(existing), do: existing, else: Map.get(existing, :count, 0)
        current_reasons = if is_map(existing), do: Map.get(existing, :reasons, %{}), else: %{}

        new_reasons =
          if reason do
            Map.update(current_reasons, reason, 1, &(&1 + 1))
          else
            current_reasons
          end

        {current_sent, current_received} = host_bytes(existing, type_stats, current_count)

        %{
          count: current_count + count,
          reasons: new_reasons,
          bytes_sent: current_sent + bytes_sent,
          bytes_received: current_received + bytes_received
        }
      end
    )
  end

  # A host's bytes, given its entry, the type's stats it sits in and its count.
  # Integer and count-only entries were written before bytes were counted per
  # host (still in ETS across a code reload); they get the type's bytes split
  # by count, which is what was stored for them then.
  defp host_bytes(%{bytes_sent: sent, bytes_received: received}, _type_stats, _count),
    do: {sent, received}

  defp host_bytes(_host_data, type_stats, count) do
    total = Map.get(type_stats, :connections) || Map.get(type_stats, :requests) || 0

    if total > 0 do
      {div(Map.get(type_stats, :bytes_sent, 0) * count, total),
       div(Map.get(type_stats, :bytes_received, 0) * count, total)}
    else
      {0, 0}
    end
  end

  defp get_aggregated_stats_for_time_range(tenant_id, time_range_minutes, until) do
    # End of the window: the caller's instant when frozen, otherwise now
    now = until || DateTime.utc_now()
    start_time = DateTime.add(now, -time_range_minutes * 60, :second)

    # Get stats from ETS for recent minutes
    ets_stats = get_ets_stats_for_range(tenant_id, start_time, now)

    # Always get stats from database for historical data
    db_stats = get_db_stats_for_range(tenant_id, start_time, now)

    # Combine and aggregate all stats
    all_stats = ets_stats ++ db_stats
    aggregated = aggregate_stats_list(all_stats)

    # Add time range info for proper calculations
    aggregated_with_time =
      Map.merge(aggregated, %{
        time_range_start: start_time,
        time_range_end: now
      })

    # Format the aggregated stats for response (adds fallback_rate, avg_response_time_us, etc.)
    format_stats_for_response(aggregated_with_time)
  end

  defp get_ets_stats_for_range(tenant_id, start_time, end_time) do
    # Use match_object to filter by tenant_id in ETS (avoids loading all tenants' data)
    # Pattern: {{tenant_id, period_minute}, stats} where we match on tenant_id
    :ets.match_object(@ets_table, {{tenant_id, :_}, :_})
    |> Enum.filter(fn {{_tid, period_minute}, _stats} ->
      DateTime.compare(period_minute, start_time) != :lt &&
        DateTime.compare(period_minute, end_time) != :gt
    end)
    |> Enum.map(fn {_key, stats} -> stats end)
  end

  defp get_db_stats_for_range(tenant_id, start_time, end_time) do
    import Ash.Query

    # Determine which aggregation levels to query based on time range
    now = DateTime.utc_now()
    hours_ago = DateTime.diff(now, start_time, :second) / 3600

    # Build query based on time range and aggregation levels
    # - Last 24 hours: minute-level data
    # - 24h-7d: hourly aggregates
    # - 7d-30d: daily aggregates
    # Note: passthrough_stats aggregate records have IDs encoding creation time,
    # not their period_start. Use period_start to select the rows, and an id
    # FLOOR to prune partitions (sub-partitions are `RANGE (id)`, so nothing
    # else prunes). Floor only: an aggregate is written at or after the period
    # it covers, so a ceiling would hide the historical rows this reads.
    base_query =
      Alternera.Proxy.PassthroughStats
      |> filter(tenant_id == ^tenant_id)
      |> filter(id >= ^UUIDv7.from_datetime(start_time))
      |> filter(period_start >= ^start_time)
      |> filter(period_start <= ^end_time)

    query =
      cond do
        hours_ago <= 24 ->
          # Only minute-level data for last 24 hours
          base_query |> filter(aggregation_level == :minute)

        hours_ago <= 24 * 7 ->
          # Minute-level for last 24h + hourly for older
          base_query |> filter(aggregation_level in [:minute, :hour])

        true ->
          # All aggregation levels
          base_query |> filter(aggregation_level in [:minute, :hour, :day])
      end

    case Ash.read(query, tenant: tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, stats} ->
        # Convert database stats to the same format as ETS stats
        Enum.map(stats, &convert_db_stat_to_ets_format/1)

      {:error, error} ->
        Logger.error("Failed to fetch stats from database: #{inspect(error)}")
        []
    end
  end

  defp convert_db_stat_to_ets_format(db_stat) do
    base_stats = build_base_stats(db_stat.last_request_at || db_stat.updated_at)
    apply_stats_type(base_stats, db_stat)
  end

  defp build_base_stats(last_updated) do
    %{
      intentional: %{connections: 0, bytes_sent: 0, bytes_received: 0, hosts: %{}},
      fallback: %{count: 0, reasons: %{}, hosts: %{}},
      http: %{
        requests: 0,
        total_response_time: 0,
        min_response_time: nil,
        max_response_time: nil,
        status_codes: %{},
        hosts: %{}
      },
      last_updated: last_updated
    }
  end

  defp apply_stats_type(base, %{stats_type: :https_passthrough} = db_stat) do
    host = db_stat.host

    %{
      base
      | intentional: %{
          connections: db_stat.connection_count || 0,
          bytes_sent: db_stat.bytes_sent || 0,
          bytes_received: db_stat.bytes_received || 0,
          hosts: %{host => db_stat.connection_count || 0}
        }
    }
  end

  defp apply_stats_type(base, %{stats_type: :https_fallback} = db_stat) do
    host = db_stat.host

    %{
      base
      | fallback: %{
          count: db_stat.connection_count || 0,
          reasons: db_stat.fallback_reasons || %{},
          hosts: %{host => db_stat.connection_count || 0}
        }
    }
  end

  defp apply_stats_type(base, %{stats_type: :http_passthrough} = db_stat) do
    host = db_stat.host

    %{
      base
      | http: %{
          requests: db_stat.request_count || 0,
          total_response_time: db_stat.total_response_time_us || 0,
          min_response_time: db_stat.min_response_time_us,
          max_response_time: db_stat.max_response_time_us,
          status_codes: db_stat.status_codes || %{},
          hosts: %{host => db_stat.request_count || 0},
          reasons: db_stat.fallback_reasons || %{}
        }
    }
  end

  defp empty_stats do
    %{
      intentional: %{connections: 0, bytes_sent: 0, bytes_received: 0, hosts: %{}},
      fallback: %{count: 0, reasons: %{}, hosts: %{}},
      http: %{
        requests: 0,
        total_response_time: 0,
        min_response_time: nil,
        max_response_time: nil,
        status_codes: %{},
        hosts: %{},
        reasons: %{}
      },
      last_updated: DateTime.utc_now()
    }
  end

  defp aggregate_stats_list(stats_list) when stats_list == [], do: empty_stats()

  defp aggregate_stats_list(stats_list) do
    Enum.reduce(stats_list, empty_stats(), fn stat, acc ->
      %{
        intentional: merge_intentional(acc.intentional, stat.intentional),
        fallback: merge_fallback(acc.fallback, stat.fallback),
        http: merge_http(acc.http, stat.http),
        last_updated:
          max_datetime(
            Map.get(acc, :last_updated, DateTime.utc_now()),
            Map.get(stat, :last_updated, DateTime.utc_now())
          )
      }
    end)
  end

  defp merge_intentional(acc, new) do
    %{
      connections: acc.connections + new.connections,
      bytes_sent: acc.bytes_sent + new.bytes_sent,
      bytes_received: acc.bytes_received + new.bytes_received,
      hosts: merge_hosts(acc.hosts, new.hosts)
    }
  end

  defp merge_fallback(acc, new) do
    %{
      count: acc.count + new.count,
      reasons: merge_reasons(acc.reasons, new.reasons),
      hosts: merge_hosts(acc.hosts, new.hosts)
    }
  end

  defp merge_http(acc, new) do
    %{
      requests: acc.requests + new.requests,
      total_response_time: acc.total_response_time + new.total_response_time,
      min_response_time: min_value(acc.min_response_time, new.min_response_time),
      max_response_time: max_value(acc.max_response_time, new.max_response_time),
      status_codes: merge_status_codes(acc.status_codes, new.status_codes),
      hosts: merge_hosts(acc.hosts, new.hosts),
      reasons: merge_reasons(Map.get(acc, :reasons, %{}), Map.get(new, :reasons, %{}))
    }
  end

  defp merge_hosts(hosts1, hosts2) do
    Map.merge(hosts1, hosts2, fn _k, v1, v2 ->
      # Handle both old format (integer) and new format (map with count and reasons)
      count1 = if is_integer(v1), do: v1, else: Map.get(v1, :count, 0)
      count2 = if is_integer(v2), do: v2, else: Map.get(v2, :count, 0)
      reasons1 = if is_map(v1), do: Map.get(v1, :reasons, %{}), else: %{}
      reasons2 = if is_map(v2), do: Map.get(v2, :reasons, %{}), else: %{}

      %{
        count: count1 + count2,
        reasons: merge_reasons(reasons1, reasons2)
      }
    end)
  end

  defp merge_reasons(reasons1, reasons2) do
    Map.merge(reasons1, reasons2, fn _k, v1, v2 -> v1 + v2 end)
  end

  defp merge_status_codes(codes1, codes2) do
    Map.merge(codes1, codes2, fn _k, v1, v2 -> v1 + v2 end)
  end

  defp min_value(nil, nil), do: nil
  defp min_value(nil, v), do: v
  defp min_value(v, nil), do: v
  defp min_value(v1, v2), do: min(v1, v2)

  defp max_value(nil, nil), do: nil
  defp max_value(nil, v), do: v
  defp max_value(v, nil), do: v
  defp max_value(v1, v2), do: max(v1, v2)

  defp get_tenant_stats(tenant_id) do
    # Get stats for just the current minute
    period_minute = get_current_minute()
    key = {tenant_id, period_minute}

    case :ets.lookup(@ets_table, key) do
      [{^key, stats}] -> format_stats_for_response(stats)
      [] -> format_stats_for_response(initialize_stats(tenant_id, period_minute))
    end
  end

  defp format_stats_for_response(stats) do
    %{
      intentional: stats.intentional,
      fallback:
        Map.merge(stats.fallback, %{
          fallback_rate: calculate_fallback_rate(stats)
        }),
      http:
        Map.merge(stats.http, %{
          avg_response_time_us: calculate_avg_response_time(stats.http),
          requests_per_second:
            calculate_requests_per_second(
              stats.http,
              Map.get(stats, :period_start),
              Map.get(stats, :time_range_start),
              Map.get(stats, :time_range_end)
            )
        })
    }
  end

  defp calculate_fallback_rate(_stats) do
    # This would need to track total MITM attempts
    # For now, return a placeholder
    0.0
  end

  defp calculate_avg_response_time(%{requests: 0}), do: 0

  defp calculate_avg_response_time(%{requests: requests, total_response_time: total}) do
    div(total, requests)
  end

  defp calculate_requests_per_second(
         %{requests: requests},
         period_start,
         time_range_start,
         time_range_end
       ) do
    cond do
      # Single period with period_start
      not is_nil(period_start) ->
        elapsed_seconds = DateTime.diff(DateTime.utc_now(), period_start, :second)

        if elapsed_seconds > 0 do
          Float.round(requests / elapsed_seconds, 2)
        else
          0.0
        end

      # Aggregated stats with time range
      not is_nil(time_range_start) and not is_nil(time_range_end) ->
        elapsed_seconds = DateTime.diff(time_range_end, time_range_start, :second)

        if elapsed_seconds > 0 do
          Float.round(requests / elapsed_seconds, 2)
        else
          0.0
        end

      # No time information available
      true ->
        0.0
    end
  end

  defp perform_flush do
    # Get current minute - we only flush COMPLETED minutes (older than current)
    cutoff_time = get_current_minute()

    # Use ets.foldl to iterate without loading all entries into memory at once
    # Collect entries older than current minute
    completed_stats =
      :ets.foldl(
        fn {{_tenant_id, period_minute} = key, stats}, acc ->
          if DateTime.compare(period_minute, cutoff_time) == :lt do
            [{key, stats} | acc]
          else
            acc
          end
        end,
        [],
        @ets_table
      )

    # Group by tenant and flush each
    completed_stats
    |> Enum.group_by(fn {{tenant_id, _}, _} -> tenant_id end)
    |> Enum.each(fn {tenant_id, tenant_stats} ->
      flush_tenant_stats(tenant_id, tenant_stats)
    end)

    # Delete the entries we just flushed (batch delete)
    Enum.each(completed_stats, fn {key, _stats} ->
      :ets.delete(@ets_table, key)
    end)

    :ok
  rescue
    e ->
      Logger.error("Error flushing stats to database: #{inspect(e)}")
      {:error, e}
  end

  defp flush_tenant_stats(tenant_id, stats_list) do
    Enum.each(stats_list, fn {{_tenant_id, period_start}, stats} ->
      # Prepare stats for each type
      flush_stats_type(tenant_id, period_start, :https_passthrough, stats.intentional)
      flush_stats_type(tenant_id, period_start, :https_fallback, stats.fallback)
      flush_stats_type(tenant_id, period_start, :http_passthrough, stats.http)
    end)
  end

  defp flush_stats_type(tenant_id, period_start, :https_passthrough, data) do
    tenant_id
    |> https_passthrough_rows(period_start, data)
    |> Enum.each(&create_stats_record/1)
  end

  defp flush_stats_type(tenant_id, period_start, :https_fallback, data) when data.count > 0 do
    # Create one record per host for fallback
    Enum.each(data.hosts, fn {host, host_data} ->
      {count, host_reasons} = normalize_host_data(host_data)

      create_stats_record(%{
        tenant_id: tenant_id,
        host: host,
        period_start: period_start,
        period_end: DateTime.add(period_start, 60, :second),
        stats_type: :https_fallback,
        aggregation_level: :minute,
        connection_count: count,
        fallback_reasons: host_reasons,
        last_request_at: DateTime.utc_now()
      })
    end)
  end

  defp flush_stats_type(tenant_id, period_start, :http_passthrough, data)
       when data.requests > 0 do
    # Create one record per host for HTTP passthrough
    Enum.each(data.hosts, fn {host, host_data} ->
      {count, host_reasons} = normalize_host_data(host_data)

      # Calculate proportional stats for this host
      proportion = count / data.requests
      host_total_time = round(data.total_response_time * proportion)
      host_avg = if count > 0, do: div(host_total_time, count), else: 0

      {host_bytes_sent, host_bytes_received} = host_bytes(host_data, data, count)

      create_stats_record(%{
        tenant_id: tenant_id,
        host: host,
        period_start: period_start,
        period_end: DateTime.add(period_start, 60, :second),
        stats_type: :http_passthrough,
        aggregation_level: :minute,
        request_count: count,
        bytes_sent: host_bytes_sent,
        bytes_received: host_bytes_received,
        total_response_time_us: host_total_time,
        # Use global min/max for now
        min_response_time_us: data.min_response_time,
        max_response_time_us: data.max_response_time,
        avg_response_time_us: host_avg,
        # Could be refined to per-host
        status_codes: data.status_codes,
        # Use per-host reasons instead of global reasons
        fallback_reasons: host_reasons,
        last_request_at: DateTime.utc_now()
      })
    end)
  end

  defp flush_stats_type(_tenant_id, _period_start, _type, _data), do: :ok

  @doc false
  # One minute's intentional passthrough as rows, one per host. A tunnel's
  # bytes are recorded when it closes, which can be a minute after the one
  # that counted its connection, so a minute with bytes and no connections
  # still has rows: each host's connections, possibly 0, and its bytes.
  @spec https_passthrough_rows(String.t(), DateTime.t(), map()) :: [map()]
  def https_passthrough_rows(_tenant_id, _period_start, %{
        connections: 0,
        bytes_sent: 0,
        bytes_received: 0
      }),
      do: []

  def https_passthrough_rows(tenant_id, period_start, data) do
    for {host, host_data} <- data.hosts do
      {count, host_reasons} = normalize_host_data(host_data)
      {bytes_sent, bytes_received} = host_bytes(host_data, data, count)

      %{
        tenant_id: tenant_id,
        host: host,
        period_start: period_start,
        period_end: DateTime.add(period_start, 60, :second),
        stats_type: :https_passthrough,
        aggregation_level: :minute,
        connection_count: count,
        bytes_sent: bytes_sent,
        bytes_received: bytes_received,
        fallback_reasons: host_reasons,
        last_request_at: DateTime.utc_now()
      }
    end
  end

  defp create_stats_record(attrs) when is_map(attrs) do
    # Generate ID and timestamp
    record_id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    # Handle both structs and plain maps
    base_map = if is_struct(attrs), do: Map.from_struct(attrs), else: attrs

    # Build database record with proper UUID encoding
    db_record =
      base_map
      |> Map.put(:id, Ecto.UUID.dump!(record_id))
      |> Map.put(:inserted_at, now)
      |> Map.put(:updated_at, now)
      |> Map.update(:tenant_id, nil, &dump_uuid/1)
      |> Map.update(:stats_type, nil, &atom_to_string/1)
      |> Map.update(:aggregation_level, nil, &atom_to_string/1)

    TrafficRepo.insert_all("passthrough_stats", [db_record])
    :ok
  rescue
    error ->
      Logger.warning("Failed to create passthrough stats record: #{inspect(error)}")
      :ok
  end

  defp dump_uuid(nil), do: nil
  defp dump_uuid(uuid) when is_binary(uuid), do: Ecto.UUID.dump!(uuid)

  defp atom_to_string(nil), do: nil
  defp atom_to_string(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp atom_to_string(str) when is_binary(str), do: str

  defp broadcast_stats_update(tenant_id) do
    # Broadcast aggregated stats for a specific tenant via StreamBuffer
    stats = get_tenant_stats(tenant_id)
    tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = Alternera.StreamTypes.passthrough_stats(tenant_id_str)

    Alternera.StreamBuffer.add_message(
      stream_type,
      {:passthrough_stats_update,
       %{
         current: stats,
         timestamp: DateTime.utc_now()
       }},
      %{tenant_id: tenant_id_str}
    )
  end

  defp broadcast_host_update(tenant_id, metrics) do
    # Broadcast individual host update for real-time streaming
    host = Map.get(metrics, :host)

    if host do
      tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(tenant_id)
      stream_type = Alternera.StreamTypes.passthrough_stats(tenant_id_str)

      Alternera.StreamBuffer.add_message(
        stream_type,
        {:passthrough_host_update,
         %{
           host: host,
           stats_type: Map.get(metrics, :type),
           metrics: metrics,
           timestamp: DateTime.utc_now()
         }},
        %{tenant_id: tenant_id}
      )
    end
  end

  defp perform_cleanup do
    # Remove entries older than 2 hours
    cutoff = DateTime.add(DateTime.utc_now(), -2, :hour)

    # Use ets.foldl to iterate and delete in one pass without loading all entries
    # This is memory-efficient as we process entries one at a time
    deleted_count =
      :ets.foldl(
        fn {{_tenant_id, period_minute} = key, _stats}, count ->
          if DateTime.compare(period_minute, cutoff) == :lt do
            :ets.delete(@ets_table, key)
            count + 1
          else
            count
          end
        end,
        0,
        @ets_table
      )

    if deleted_count > 0 do
      Logger.debug("Cleaned up #{deleted_count} old passthrough stats entries")
    end
  end

  defp fetch_historical_stats(_tenant_id, _hours) do
    # Query database for historical stats
    # This is a placeholder - actual implementation would use Ash query
    []
  end

  defp get_current_minute do
    now = DateTime.utc_now()
    # Truncate to minute
    %{now | second: 0, microsecond: {0, 0}}
  end

  defp schedule_flush(interval) do
    Process.send_after(self(), :flush, interval)
  end

  # Removed schedule_broadcast - now broadcasting immediately

  defp schedule_cleanup(interval) do
    Process.send_after(self(), :cleanup, interval)
  end

  defp get_aggregated_hosts(tenant_id, opts) do
    # Get options with defaults
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 20)
    sort_by = Keyword.get(opts, :sort_by, :last_accessed)
    sort_order = Keyword.get(opts, :sort_order, :desc)
    host_filter = Keyword.get(opts, :host_filter, "")
    protocol_filter = Keyword.get(opts, :protocol_filter, "")
    reason_filter = Keyword.get(opts, :reason_filter, "")

    # Check if custom date range is provided
    from_date = Keyword.get(opts, :from_date)
    to_date = Keyword.get(opts, :to_date)

    # Calculate time boundaries
    {start_time, end_time} =
      if from_date && to_date do
        # Use custom date range
        {from_date, to_date}
      else
        # Use time_range in minutes (default 5 minutes)
        time_range = Keyword.get(opts, :time_range, 5)
        now = DateTime.utc_now()
        {DateTime.add(now, -time_range * 60, :second), now}
      end

    # Get current hosts from ETS within time range
    current_hosts = get_current_hosts_from_ets_with_time_range(tenant_id, start_time, end_time)

    # Get historical hosts from database within time range
    historical_hosts =
      get_historical_hosts_from_db_with_time_range(tenant_id, start_time, end_time, reason_filter)

    # Merge current and historical data
    all_hosts = merge_host_data(current_hosts, historical_hosts)

    # Apply filters if provided
    filtered_hosts = apply_host_filters(all_hosts, host_filter, protocol_filter, reason_filter)

    # Sort hosts
    sorted_hosts = sort_hosts(filtered_hosts, sort_by, sort_order)

    # Apply pagination
    paginated_hosts = paginate_hosts(sorted_hosts, page, per_page)

    %{
      hosts: paginated_hosts,
      total_count: length(sorted_hosts),
      page: page,
      per_page: per_page,
      total_pages: max(1, ceil(length(sorted_hosts) / per_page)),
      host_filter: host_filter,
      protocol_filter: protocol_filter,
      reason_filter: reason_filter
    }
  end

  defp get_current_hosts_from_ets_with_time_range(tenant_id, start_time, end_time) do
    # Use match_object to filter by tenant_id in ETS (avoids loading all tenants' data)
    :ets.match_object(@ets_table, {{tenant_id, :_}, :_})
    |> Enum.filter(fn {{_tid, period_minute}, _stats} ->
      DateTime.compare(period_minute, start_time) != :lt &&
        DateTime.compare(period_minute, end_time) != :gt
    end)
    |> Enum.reduce(%{}, fn {_key, stats}, acc ->
      period_hosts = extract_hosts_from_stats(stats)
      merge_ets_hosts_data(acc, period_hosts)
    end)
  end

  defp get_historical_hosts_from_db_with_time_range(
         tenant_id,
         start_time,
         end_time,
         _reason_filter
       ) do
    import Ash.Query

    # Note: passthrough_stats aggregate records have IDs encoding creation time,
    # not their period_start. Use period_start to select the rows, and an id
    # FLOOR to prune partitions (sub-partitions are `RANGE (id)`, so nothing
    # else prunes). Floor only: an aggregate is written at or after the period
    # it covers, so a ceiling would hide the historical rows this reads.
    base_query =
      Alternera.Proxy.PassthroughStats
      |> filter(tenant_id == ^tenant_id)
      |> filter(id >= ^UUIDv7.from_datetime(start_time))
      |> filter(period_start >= ^start_time)
      |> filter(period_start <= ^end_time)

    case Ash.read(base_query, tenant: tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, stats_list} ->
        aggregate_db_stats_by_host(stats_list)

      {:error, error} ->
        Logger.error("Failed to query passthrough stats from database: #{inspect(error)}")
        %{}
    end
  end

  defp aggregate_db_stats_by_host(stats_list) do
    Enum.reduce(stats_list, %{}, fn stat, acc ->
      Map.update(acc, stat.host, build_initial_host_stats(stat), &merge_host_stats(&1, stat))
    end)
  end

  defp build_initial_host_stats(stat) do
    connection_count = stat.connection_count || 0
    request_count = stat.request_count || 0
    is_fallback = stat.stats_type == :https_fallback

    %{
      count: connection_count + request_count,
      connection_count: connection_count,
      request_count: request_count,
      types: [stat.stats_type],
      last_seen: stat.last_request_at || stat.updated_at,
      bytes_sent: stat.bytes_sent || 0,
      bytes_received: stat.bytes_received || 0,
      fallback_count: if(is_fallback, do: connection_count, else: 0),
      fallback_rate: if(is_fallback, do: 100.0, else: 0.0),
      reasons: stat.fallback_reasons || %{}
    }
  end

  defp merge_host_stats(existing, stat) do
    connection_count = stat.connection_count || 0
    request_count = stat.request_count || 0
    new_connection_count = existing.connection_count + connection_count
    new_request_count = existing.request_count + request_count
    total_count = new_connection_count + new_request_count
    is_fallback = stat.stats_type == :https_fallback
    fallback_count = existing.fallback_count + if(is_fallback, do: connection_count, else: 0)
    merged_reasons = merge_reason_counts(existing.reasons, stat.fallback_reasons)

    %{
      existing
      | count: total_count,
        connection_count: new_connection_count,
        request_count: new_request_count,
        types: Enum.uniq([stat.stats_type | existing.types]),
        last_seen: max_datetime(existing.last_seen, stat.last_request_at || stat.updated_at),
        bytes_sent: existing.bytes_sent + (stat.bytes_sent || 0),
        bytes_received: existing.bytes_received + (stat.bytes_received || 0),
        fallback_count: fallback_count,
        fallback_rate: calculate_fallback_rate(fallback_count, total_count),
        reasons: merged_reasons
    }
  end

  defp merge_reason_counts(existing_reasons, new_reasons) do
    Map.merge(existing_reasons || %{}, new_reasons || %{}, fn _k, v1, v2 -> v1 + v2 end)
  end

  defp extract_hosts_from_stats(stats) do
    %{}
    |> extract_stats_type_hosts(stats.intentional, :https_passthrough, stats.last_updated)
    |> extract_stats_type_hosts(stats.fallback, :https_fallback, stats.last_updated)
    |> extract_stats_type_hosts(stats.http, :http_passthrough, stats.last_updated)
  end

  defp extract_stats_type_hosts(acc, type_stats, stats_type, last_updated) do
    Enum.reduce(type_stats.hosts, acc, fn {host, host_data}, hosts_acc ->
      {count, host_reasons} = normalize_host_data(host_data)
      bytes = host_bytes(host_data, type_stats, count)
      initial = build_initial_host_entry(count, bytes, host_reasons, stats_type, last_updated)

      Map.update(hosts_acc, host, initial, fn existing ->
        merge_host_entry(existing, count, bytes, host_reasons, stats_type)
      end)
    end)
  end

  defp normalize_host_data(n) when is_integer(n), do: {n, %{}}
  defp normalize_host_data(%{count: c, reasons: r}), do: {c, r}
  defp normalize_host_data(%{count: c}), do: {c, %{}}
  defp normalize_host_data(_), do: {1, %{}}

  defp build_initial_host_entry(
         count,
         {bytes_sent, bytes_received},
         host_reasons,
         stats_type,
         last_updated
       ) do
    {connection_count, request_count, fallback_count, fallback_rate} =
      case stats_type do
        :https_passthrough -> {count, 0, 0, 0.0}
        :https_fallback -> {count, 0, count, 100.0}
        :http_passthrough -> {0, count, 0, 0.0}
      end

    %{
      count: count,
      connection_count: connection_count,
      request_count: request_count,
      types: [stats_type],
      last_seen: last_updated,
      bytes_sent: bytes_sent,
      bytes_received: bytes_received,
      fallback_count: fallback_count,
      fallback_rate: fallback_rate,
      reasons: host_reasons
    }
  end

  defp merge_host_entry(existing, count, {bytes_sent, bytes_received}, host_reasons, stats_type) do
    {conn_delta, req_delta, fb_delta} =
      case stats_type do
        :https_passthrough -> {count, 0, 0}
        :https_fallback -> {count, 0, count}
        :http_passthrough -> {0, count, 0}
      end

    fallback_count = Map.get(existing, :fallback_count, 0) + fb_delta
    new_connection_count = Map.get(existing, :connection_count, 0) + conn_delta
    new_request_count = Map.get(existing, :request_count, 0) + req_delta
    total = new_connection_count + new_request_count

    existing_reasons = Map.get(existing, :reasons, %{})
    merged_reasons = Map.merge(existing_reasons, host_reasons, fn _k, v1, v2 -> v1 + v2 end)

    %{
      existing
      | count: total,
        connection_count: new_connection_count,
        request_count: new_request_count,
        types: Enum.uniq([stats_type | existing.types]),
        bytes_sent: existing.bytes_sent + bytes_sent,
        bytes_received: existing.bytes_received + bytes_received,
        fallback_count: fallback_count,
        fallback_rate: calculate_fallback_rate(fallback_count, total),
        reasons: merged_reasons
    }
  end

  defp merge_ets_hosts_data(acc, new_hosts) do
    Map.merge(acc, new_hosts, fn _host, existing, new_data ->
      connection_count =
        Map.get(existing, :connection_count, 0) + Map.get(new_data, :connection_count, 0)

      request_count =
        Map.get(existing, :request_count, 0) + Map.get(new_data, :request_count, 0)

      fallback_count =
        Map.get(existing, :fallback_count, 0) + Map.get(new_data, :fallback_count, 0)

      total_count = connection_count + request_count

      # Merge reasons
      existing_reasons = Map.get(existing, :reasons, %{})
      new_reasons = Map.get(new_data, :reasons, %{})
      merged_reasons = Map.merge(existing_reasons, new_reasons, fn _k, v1, v2 -> v1 + v2 end)

      %{
        count: total_count,
        connection_count: connection_count,
        request_count: request_count,
        types: Enum.uniq(existing.types ++ new_data.types),
        last_seen: max_datetime(existing.last_seen, new_data.last_seen),
        bytes_sent: existing.bytes_sent + new_data.bytes_sent,
        bytes_received: existing.bytes_received + new_data.bytes_received,
        fallback_count: fallback_count,
        fallback_rate: calculate_fallback_rate(fallback_count, total_count),
        reasons: merged_reasons
      }
    end)
  end

  defp merge_host_data(current, historical) do
    merged =
      Map.merge(historical, current, fn _host, hist, curr ->
        connection_count =
          Map.get(hist, :connection_count, 0) + Map.get(curr, :connection_count, 0)

        request_count = Map.get(hist, :request_count, 0) + Map.get(curr, :request_count, 0)
        total_count = connection_count + request_count
        fallback_count = Map.get(hist, :fallback_count, 0) + Map.get(curr, :fallback_count, 0)

        # Merge reasons
        hist_reasons = Map.get(hist, :reasons, %{})
        curr_reasons = Map.get(curr, :reasons, %{})
        merged_reasons = Map.merge(hist_reasons, curr_reasons, fn _k, v1, v2 -> v1 + v2 end)

        %{
          count: total_count,
          connection_count: connection_count,
          request_count: request_count,
          types: Enum.uniq(hist.types ++ curr.types),
          last_seen: max_datetime(hist.last_seen, curr.last_seen),
          bytes_sent: hist.bytes_sent + curr.bytes_sent,
          bytes_received: hist.bytes_received + curr.bytes_received,
          fallback_count: fallback_count,
          fallback_rate: calculate_fallback_rate(fallback_count, total_count),
          reasons: merged_reasons
        }
      end)

    result =
      merged
      |> Enum.map(fn {host, data} ->
        data
        |> Map.put(:host, host)
        |> Map.put(:id, "host-#{host}")
      end)

    result
  end

  defp calculate_fallback_rate(0, _total), do: 0.0
  defp calculate_fallback_rate(_fallback, 0), do: 0.0

  defp calculate_fallback_rate(fallback_count, total_count) do
    Float.round(fallback_count / total_count * 100, 2)
  end

  defp max_datetime(nil, dt), do: dt
  defp max_datetime(dt, nil), do: dt

  defp max_datetime(dt1, dt2) do
    if DateTime.compare(dt1, dt2) == :gt, do: dt1, else: dt2
  end

  defp apply_host_filters(hosts, host_filter, protocol_filter, reason_filter) do
    Logger.debug(
      "Applying filters - host: #{inspect(host_filter)}, protocol: #{inspect(protocol_filter)}, reason: #{inspect(reason_filter)}"
    )

    Logger.debug("Total hosts before filtering: #{length(hosts)}")

    filtered =
      hosts
      |> apply_host_name_filter(host_filter)
      |> apply_protocol_filter(protocol_filter)
      |> apply_reason_filter(reason_filter)

    Logger.debug("Total hosts after filtering: #{length(filtered)}")
    filtered
  end

  defp apply_host_name_filter(hosts, ""), do: hosts
  defp apply_host_name_filter(hosts, nil), do: hosts

  defp apply_host_name_filter(hosts, host_filter) do
    terms = QueryFilters.parse_or_terms(host_filter)
    Logger.debug("Filtering by host name: #{inspect(terms)}")

    Enum.filter(hosts, fn host_data ->
      host_lower = String.downcase(host_data.host)

      matches =
        Enum.any?(terms, fn term -> String.contains?(host_lower, String.downcase(term)) end)

      if matches do
        Logger.debug("Host name matched: #{host_data.host}")
      end

      matches
    end)
  end

  defp apply_protocol_filter(hosts, ""), do: hosts
  defp apply_protocol_filter(hosts, nil), do: hosts

  defp apply_protocol_filter(hosts, protocol_filter) do
    filter_term = String.downcase(protocol_filter)

    # Only filter for known passthrough protocol values
    # Unknown values (like "http2" from HTTP exchanges) should be ignored
    if filter_term in ["http", "https", "fallback"] do
      Logger.debug("Filtering by protocol: #{inspect(filter_term)}")

      Enum.filter(hosts, fn host_data ->
        matches =
          Enum.any?(host_data.types, fn type ->
            match =
              case {filter_term, type} do
                {"http", :http_passthrough} -> true
                {"https", :https_passthrough} -> true
                {"https", :https_fallback} -> true
                {"fallback", :https_fallback} -> true
                _ -> false
              end

            if match do
              Logger.debug(
                "Protocol match found: filter=#{filter_term}, type=#{type}, host=#{host_data.host}"
              )
            end

            match
          end)

        matches
      end)
    else
      # Unknown protocol filter value - skip filtering
      Logger.debug("Ignoring unknown protocol filter: #{inspect(filter_term)}")
      hosts
    end
  end

  defp apply_reason_filter(hosts, ""), do: hosts
  defp apply_reason_filter(hosts, nil), do: hosts

  defp apply_reason_filter(hosts, reason_filter) do
    Logger.debug("Filtering by reason: #{inspect(reason_filter)}")

    Enum.filter(hosts, fn host_data ->
      reasons = Map.get(host_data, :reasons, %{})

      match =
        case reason_filter do
          "rate_limited_http" ->
            # Host must have rate_limited_http reason with count > 0
            Map.get(reasons, "rate_limited_http", 0) > 0

          "normal" ->
            # Host must NOT have rate_limited_http or have it with count 0
            Map.get(reasons, "rate_limited_http", 0) == 0

          _ ->
            true
        end

      if match do
        Logger.debug("Reason match found: filter=#{reason_filter}, host=#{host_data.host}")
      end

      match
    end)
  end

  defp sort_hosts(hosts, sort_by, sort_order) do
    sorter =
      case sort_by do
        :last_accessed -> & &1.last_seen
        :total_traffic -> & &1.count
        :connection_count -> & &1.connection_count
        :name -> & &1.host
        _ -> & &1.last_seen
      end

    # For datetime fields, use DateTime comparison
    sort_opts =
      if sort_by in [:last_accessed, nil] do
        {sort_order, DateTime}
      else
        sort_order
      end

    Enum.sort_by(hosts, sorter, sort_opts)
  end

  defp paginate_hosts(hosts, page, per_page) do
    offset = (page - 1) * per_page

    hosts
    |> Enum.drop(offset)
    |> Enum.take(per_page)
  end
end
