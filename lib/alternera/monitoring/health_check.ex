defmodule Alternera.Monitoring.HealthCheck do
  @moduledoc """
  The node's self-assessment: one deep pass over every dependency the service
  needs, reduced to a three-state verdict per dependency and overall.

  Two callers share this, which is the point of it being a module rather than
  controller-private code:

  * `AlterneraWeb.HealthController` renders it at `GET /health` for an
    external monitor to read.
  * `Alternera.Workers.HealthCheckWorker` runs it every 5 minutes and
    turns failures into operator notifications, so a problem surfaces in the
    UI without anyone polling the endpoint.

  The worker calls this module directly rather than requesting its own
  endpoint: `/health` is bearer-token gated and fails closed when no token is
  configured, so a self-request would silently 401 on most installations, and
  it would stop working in exactly the situation worth reporting — a degraded
  web endpoint.

  Three states, per dependency and overall:

  - `UP` (aggregate: `OK`) — healthy.
  - `DEGRADED` — resource pressure. The service still works but something
    needs attention (CPU load, low memory, full disk, BEAM limits nearing,
    Oban backlog, recording-buffer backlog).
  - `DOWN` — a hard failure of something the service cannot work without
    (a database unreachable, the proxy listener dead, a recording-buffer
    table missing).

  Dependencies checked:

  - **Database** — `SELECT 1` against each of the four repos (main, traffic,
    oban, search) in parallel with a per-check timeout; any failure is DOWN.
  - **OS** — CPU load per core, available memory (+ swap), disk usage via
    `os_mon`; threshold breaches are DEGRADED.
  - **BEAM** — process/port/ETS/atom counts against their limits, binary
    memory, run queue; threshold breaches are DEGRADED.
  - **Oban** — oldest `available` job age per configured queue; a backlog is
    DEGRADED, a failed stats query (DB trouble) is DOWN.
  - **Proxy Listener** — listener process, bound port, accept workers, active
    connections, drain flag; failure is DOWN.
  - **Recording Buffers** — queued-row depth of the never-drop recording
    buffer ETS tables; a deep backlog is DEGRADED, a missing table is DOWN.

  All alert thresholds are config-tunable via `:alternera,
  :health_check_*` keys; defaults are inline below.

  The rest of `Monitoring` is in the Kernel, which Kernel modules call. This
  module is a boundary of its own above `Proxy`, because it reads the listener
  and only `Workers` and the web layer call it.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.Proxy],
    exports: :all

  alias Alternera.Proxy.AcceptWorkerSupervisor
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.HttpProxyServer
  alias Alternera.Proxy.ProxyHelpers
  alias Ecto.Adapters.SQL

  require Logger

  # 2.0 matches Prometheus node_exporter's `systemSaturationPerCoreThreshold`
  # default. 1.0 is "exactly saturated" and trips on routine bursts; a node
  # started without the release's `+sbwt none` also busy-waits, inflating
  # OS-reported load.
  @default_cpu_alert_load_per_core 2.0
  @default_memory_alert_available_percent 5
  @default_memory_alert_free_swap_percent 10
  @default_disk_alert_used_percent 90
  @default_beam_alert_process_percent 80
  @default_beam_alert_port_percent 80
  @default_beam_alert_ets_percent 80
  # Atoms aren't garbage collected — by 80% the leak source is usually
  # unfindable before the node crashes (Klarna: Monitoring Erlang Atoms).
  @default_beam_alert_atom_percent 50
  # Binary leaks are the #1 BEAM memory pathology (Erlang in Anger).
  @default_beam_alert_binary_mb 500
  # 5 minutes — workers should be picking up jobs much faster than this.
  @default_oban_alert_oldest_waiting_seconds 300
  # A recording buffer holds queued-but-unflushed rows; the flushers drain
  # ~1000 rows/100ms pass, so 50k rows is a sustained multi-second backlog —
  # the DB is not keeping up and the never-drop policy will soon block traffic.
  @default_recording_buffer_alert_depth 50_000
  @db_query_timeout_ms 2_000
  # Kill budget for one repo check: query timeout + connect/queue headroom.
  @db_check_task_timeout_ms 5_000

  @repos [
    {Alternera.Repo, "main"},
    {Alternera.TrafficRepo, "traffic"},
    {Alternera.ObanRepo, "oban"},
    {Alternera.SearchRepo, "search"}
  ]

  # The never-drop recording buffer tables (owned by RecordingBufferTables).
  @recording_buffer_tables [
    :exchange_buffer,
    :connection_buffer,
    :connection_buffer_changes,
    :websocket_message_buffer,
    :websocket_session_buffer,
    :test_execution_buffer
  ]

  @type status :: String.t()
  @type dependency :: map()
  @type result :: %{status: status(), dependencies: [{atom(), dependency()}]}

  @doc """
  Run every dependency check.

  Dependencies come back as an ordered keyword-style list so the endpoint can
  render them in a stable order while the worker addresses them by key
  (the key is also what names the worker's notification references).
  """
  @spec check() :: result()
  def check(now \\ DateTime.utc_now()) do
    dependencies = [
      database: db_dependency(),
      os: os_dependency(),
      beam: beam_dependency(),
      oban: oban_dependency(now),
      proxy_listener: proxy_dependency(),
      recording_buffers: recording_buffers_dependency()
    ]

    overall =
      case worst_status(Enum.map(dependencies, fn {_key, dep} -> dep.status end)) do
        "UP" -> "OK"
        other -> other
      end

    %{status: overall, dependencies: dependencies}
  end

  @doc "Severity aggregation: DOWN beats DEGRADED beats UP."
  @spec worst_status([status()]) :: status()
  def worst_status(statuses) do
    cond do
      "DOWN" in statuses -> "DOWN"
      "DEGRADED" in statuses -> "DEGRADED"
      true -> "UP"
    end
  end

  defp db_dependency do
    repo_statuses =
      @repos
      |> Task.async_stream(
        fn {repo, name} -> repo_status(repo, name) end,
        max_concurrency: length(@repos),
        timeout: @db_check_task_timeout_ms,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.zip(@repos)
      |> Enum.map(fn
        {{:ok, status}, _} ->
          status

        {{:exit, reason}, {_repo, name}} ->
          Logger.error("[health] #{name} repo check timed out: #{inspect(reason)}")
          %{name: name, status: "DOWN", error: "check timed out: #{describe(reason)}"}
      end)

    %{
      name: "Database",
      status: worst_status(Enum.map(repo_statuses, & &1.status)),
      repos: repo_statuses
    }
  rescue
    e ->
      Logger.error("[health] database dependency check raised: #{Exception.message(e)}")
      %{name: "Database", status: "DOWN", repos: [], error: describe(Exception.message(e))}
  catch
    :exit, reason ->
      Logger.error("[health] database dependency check exited: #{inspect(reason)}")
      %{name: "Database", status: "DOWN", repos: [], error: "check exited: #{describe(reason)}"}
  end

  defp repo_status(repo, name) do
    base = %{name: name, host: db_host(repo)}

    case SQL.query(repo, "SELECT 1", [], timeout: @db_query_timeout_ms) do
      {:ok, _} ->
        Map.put(base, :status, "UP")

      {:error, reason} ->
        Logger.error("[health] #{name} repo check failed: #{inspect(reason)}")
        base |> Map.put(:status, "DOWN") |> Map.put(:error, describe(reason))
    end
  rescue
    e ->
      Logger.error("[health] #{name} repo check raised: #{Exception.message(e)}")
      %{name: name, status: "DOWN", error: describe(Exception.message(e))}
  catch
    # A pool checkout does not raise, it exits — a dead or exhausted pool takes
    # its caller down with it. For a health check that exit IS the finding, so
    # it becomes a DOWN status rather than killing whatever asked the
    # question. Without this, the one dependency most likely to fail is the
    # one that stops the report being produced at all.
    :exit, reason ->
      Logger.error("[health] #{name} repo check exited: #{inspect(reason)}")
      %{name: name, status: "DOWN", error: "check exited: #{describe(reason)}"}
  end

  defp db_host(repo) do
    cfg = repo.config()

    case {cfg[:hostname], cfg[:port], cfg[:url]} do
      {host, port, _} when is_binary(host) -> "#{host}:#{port || 5432}"
      {_, _, url} when is_binary(url) -> format_uri(URI.parse(url))
      _ -> nil
    end
  end

  defp format_uri(%URI{host: nil}), do: nil
  defp format_uri(%URI{host: host, port: port}), do: "#{host}:#{port || 5432}"

  # ── OS ───────────────────────────────────────────────────────────────────

  defp os_dependency do
    cpu = cpu_info()
    memory = memory_info()
    disks = disk_info()
    status = os_status(cpu, memory, disks)

    %{name: "OS", status: status, cpu: cpu, memory: memory, disks: disks}
  end

  defp cpu_info do
    alert_load = config(:health_check_cpu_alert_load_per_core, @default_cpu_alert_load_per_core)
    cpu_count = cpu_count()

    # `:cpu_sup.util/0` returns utilization since the previous caller's
    # invocation and resets the counter, so concurrent callers (e.g. the
    # LiveDashboard) will each read a partial window. Reported as
    # informational only; status is driven by the smoothed load average.
    util = :cpu_sup.util() |> as_float() |> Float.round(1)
    avg1 = (as_float(:cpu_sup.avg1()) / 256) |> Float.round(2)

    load_per_core = if cpu_count > 0, do: Float.round(avg1 / cpu_count, 2), else: nil

    status = if load_per_core != nil and load_per_core > alert_load, do: "DEGRADED", else: "UP"

    %{
      status: status,
      usagePercent: util,
      loadAvg1: avg1,
      cpuCount: cpu_count,
      loadPerCore: load_per_core,
      alertLoadPerCore: alert_load
    }
  rescue
    # A broken metrics read (os_mon quirk) is not a service outage.
    e -> %{status: "DEGRADED", error: Exception.message(e)}
  end

  defp cpu_count do
    case :erlang.system_info(:logical_processors_available) do
      n when is_integer(n) and n > 0 ->
        n

      _ ->
        case :erlang.system_info(:logical_processors) do
          n when is_integer(n) and n > 0 -> n
          _ -> :erlang.system_info(:schedulers_online)
        end
    end
  end

  defp memory_info do
    alert_avail =
      config(
        :health_check_memory_alert_available_percent,
        @default_memory_alert_available_percent
      )

    data = :memsup.get_system_memory_data()

    total = Keyword.get(data, :system_total_memory, Keyword.get(data, :total_memory, 0))
    # `:available_memory` (Linux, OTP 25+) accounts for reclaimable cache
    # and is what monitoring tools mean by "free". `:free_memory` alone is
    # misleading on macOS because the OS aggressively caches everything.
    available = Keyword.get(data, :available_memory, Keyword.get(data, :free_memory, 0))
    available_pct = percent(available, total)
    total_swap = Keyword.get(data, :total_swap, 0)
    free_swap = Keyword.get(data, :free_swap, 0)

    status = if available_pct != nil and available_pct < alert_avail, do: "DEGRADED", else: "UP"

    base = %{
      status: status,
      totalGb: bytes_to_gb(total),
      availableGb: bytes_to_gb(available),
      availablePercent: available_pct,
      alertAvailablePercent: alert_avail
    }

    add_swap_info(base, total_swap, free_swap)
  rescue
    e -> %{status: "DEGRADED", error: Exception.message(e)}
  end

  defp add_swap_info(base, 0, _free_swap), do: base

  defp add_swap_info(base, total_swap, free_swap) do
    alert_free =
      config(
        :health_check_memory_alert_free_swap_percent,
        @default_memory_alert_free_swap_percent
      )

    free_pct = percent(free_swap, total_swap)

    swap_status =
      if free_pct != nil and free_pct < alert_free, do: "DEGRADED", else: "UP"

    status = worst_status([base.status, swap_status])

    base
    |> Map.put(:status, status)
    |> Map.merge(%{
      totalSwapGb: bytes_to_gb(total_swap),
      freeSwapGb: bytes_to_gb(free_swap),
      freeSwapPercent: free_pct,
      alertFreeSwapPercent: alert_free
    })
  end

  defp disk_info do
    alert_used = config(:health_check_disk_alert_used_percent, @default_disk_alert_used_percent)
    filter = config(:health_check_disk_mounts, ["/"])

    :disksup.get_disk_data()
    |> Enum.map(fn {mount, total_kb, used_pct} ->
      status = if used_pct > alert_used, do: "DEGRADED", else: "UP"

      %{
        status: status,
        mount: to_string(mount),
        totalGb: kb_to_gb(total_kb),
        usedPercent: used_pct,
        alertUsedPercent: alert_used
      }
    end)
    |> filter_disks(filter)
  rescue
    e -> [%{status: "DEGRADED", mount: "unknown", error: Exception.message(e)}]
  end

  defp filter_disks(disks, []), do: disks
  defp filter_disks(disks, mounts), do: Enum.filter(disks, &(&1.mount in mounts))

  defp os_status(cpu, memory, disks) do
    worst_status([cpu.status, memory.status | Enum.map(disks, & &1.status)])
  end

  # ── BEAM ─────────────────────────────────────────────────────────────────

  defp beam_dependency do
    processes =
      limit_section(
        :process_count,
        :process_limit,
        config(:health_check_beam_alert_process_percent, @default_beam_alert_process_percent)
      )

    ports =
      limit_section(
        :port_count,
        :port_limit,
        config(:health_check_beam_alert_port_percent, @default_beam_alert_port_percent)
      )

    ets =
      limit_section(
        :ets_count,
        :ets_limit,
        config(:health_check_beam_alert_ets_percent, @default_beam_alert_ets_percent)
      )

    atoms =
      limit_section(
        :atom_count,
        :atom_limit,
        config(:health_check_beam_alert_atom_percent, @default_beam_alert_atom_percent)
      )

    memory = beam_memory_section()
    # `_all` variant includes dirty IO scheduler queues; without it,
    # crypto/file work running on dirty schedulers is invisible here.
    # Reported informationally — run queue is a lagging/spiky signal,
    # not worth thresholding.
    run_queue = :erlang.statistics(:total_run_queue_lengths_all)

    status =
      worst_status([processes.status, ports.status, ets.status, atoms.status, memory.status])

    %{
      name: "BEAM",
      status: status,
      runQueue: run_queue,
      processes: processes,
      ports: ports,
      ets: ets,
      atoms: atoms,
      memory: memory
    }
  rescue
    e ->
      err = %{status: "DEGRADED", error: Exception.message(e)}

      %{
        name: "BEAM",
        status: "DEGRADED",
        processes: err,
        ports: err,
        ets: err,
        atoms: err,
        memory: err
      }
  end

  defp limit_section(count_key, limit_key, alert_pct) do
    count = :erlang.system_info(count_key)
    limit = :erlang.system_info(limit_key)
    used_pct = percent(count, limit)
    status = if used_pct != nil and used_pct > alert_pct, do: "DEGRADED", else: "UP"

    %{
      status: status,
      count: count,
      limit: limit,
      usedPercent: used_pct,
      alertUsedPercent: alert_pct
    }
  end

  defp beam_memory_section do
    memory = :erlang.memory()
    alert_binary = config(:health_check_beam_alert_binary_mb, @default_beam_alert_binary_mb)
    binary_mb = bytes_to_mb(Keyword.fetch!(memory, :binary))
    status = if binary_mb > alert_binary, do: "DEGRADED", else: "UP"

    %{
      status: status,
      totalMb: bytes_to_mb(Keyword.fetch!(memory, :total)),
      binaryMb: binary_mb,
      alertBinaryMb: alert_binary
    }
  end

  # ── Oban ─────────────────────────────────────────────────────────────────

  defp oban_dependency(now) do
    alert_age =
      config(
        :health_check_oban_alert_oldest_waiting_seconds,
        @default_oban_alert_oldest_waiting_seconds
      )

    case configured_oban_queues() do
      [] ->
        %{name: "Oban", status: "UP", note: "no queues configured", queues: []}

      configured ->
        stats = oban_queue_stats()

        queues =
          Enum.map(configured, fn queue ->
            queue_name = to_string(queue)
            queue_stats = Map.get(stats, queue_name, %{count: 0, oldest_scheduled_at: nil})
            build_oban_queue_section(queue_name, queue_stats, alert_age, now)
          end)

        %{name: "Oban", status: worst_status(Enum.map(queues, & &1.status)), queues: queues}
    end
  rescue
    # A failed stats query means the Oban DB is unreachable — hard failure.
    e ->
      Logger.error("[health] oban dependency check failed: #{Exception.message(e)}")
      %{name: "Oban", status: "DOWN", queues: [], error: describe(Exception.message(e))}
  catch
    # Unlike the repo probes this query runs in the caller, so its pool
    # checkout exits here rather than in a task.
    :exit, reason ->
      Logger.error("[health] oban dependency check exited: #{inspect(reason)}")
      %{name: "Oban", status: "DOWN", queues: [], error: "check exited: #{describe(reason)}"}
  end

  defp configured_oban_queues do
    :alternera
    |> Application.get_env(Oban, [])
    |> Keyword.get(:queues, [])
    |> case do
      # `queues: false` (test env) — nothing to check
      queues when is_list(queues) -> Keyword.keys(queues)
      _ -> []
    end
  end

  defp oban_queue_stats do
    import Ecto.Query, only: [from: 2]

    query =
      from(j in Oban.Job,
        where: j.state == "available",
        group_by: j.queue,
        select: %{queue: j.queue, count: count(j.id), oldest_scheduled_at: min(j.scheduled_at)}
      )

    query
    |> Alternera.ObanRepo.all(timeout: @db_query_timeout_ms)
    |> Map.new(fn row ->
      {row.queue, %{count: row.count, oldest_scheduled_at: row.oldest_scheduled_at}}
    end)
  end

  defp build_oban_queue_section(name, stats, alert_age, now) do
    age =
      case stats.oldest_scheduled_at do
        nil -> nil
        ts -> DateTime.diff(now, ts, :second)
      end

    status = if age != nil and age > alert_age, do: "DEGRADED", else: "UP"

    base = %{
      name: name,
      status: status,
      count: stats.count,
      alertOldestAgeSeconds: alert_age
    }

    if age == nil, do: base, else: Map.put(base, :oldestAgeSeconds, age)
  end

  # ── Proxy listener ───────────────────────────────────────────────────────

  defp proxy_dependency do
    base = %{name: "Proxy Listener"}

    cond do
      System.get_env("DISABLE_PROXY_SERVER") == "true" ->
        Map.merge(base, %{status: "UP", note: "proxy server disabled"})

      Alternera.NodeRole.load?() ->
        Map.merge(base, %{status: "UP", note: "load node: no listener"})

      Process.whereis(HttpProxyServer) == nil ->
        Logger.error("[health] proxy listener process not running")
        Map.merge(base, %{status: "DOWN", error: "listener process not running"})

      ProxyHelpers.shutting_down?() ->
        Logger.warning("[health] proxy listener is shutting down")
        Map.merge(base, %{status: "DOWN", error: "listener is shutting down"})

      true ->
        workers = Enum.count(AcceptWorkerSupervisor.worker_info(), &(&1.status == :running))

        if workers == 0 do
          Logger.error("[health] proxy listener has no running accept workers")
        end

        base
        |> Map.merge(%{
          status: if(workers > 0, do: "UP", else: "DOWN"),
          port: HttpProxyServer.bound_port(),
          acceptWorkers: workers,
          activeConnections: ConnectionTracker.count()
        })
        |> put_draining()
    end
  rescue
    e ->
      Logger.error("[health] proxy listener check raised: #{Exception.message(e)}")
      %{name: "Proxy Listener", status: "DOWN", error: Exception.message(e)}
  end

  # A preemptive drain is an ATTRIBUTE of the listener, not a verdict: the
  # node is still accepting and serving, an operator just took it out of the
  # LB rotation on purpose. So the worker check above runs unchanged — a
  # listener that dies mid-drain must still read DOWN, that is exactly when an
  # operator is watching — and the flag is layered on top. Reporting UP rather
  # than DOWN for a healthy drained node keeps a planned deploy from paging.
  defp put_draining(dep) do
    if ProxyHelpers.draining?() do
      Map.merge(dep, %{
        draining: true,
        note: "node marked draining — out of LB rotation, still serving"
      })
    else
      dep
    end
  end

  # ── Recording buffers ────────────────────────────────────────────────────

  defp recording_buffers_dependency do
    alert_depth =
      config(:health_check_recording_buffer_alert_depth, @default_recording_buffer_alert_depth)

    buffers =
      Enum.map(@recording_buffer_tables, fn table ->
        case :ets.info(table, :size) do
          :undefined ->
            Logger.error("[health] recording buffer table #{table} does not exist")
            %{table: to_string(table), status: "DOWN", error: "buffer table does not exist"}

          depth ->
            status = if depth > alert_depth, do: "DEGRADED", else: "UP"
            %{table: to_string(table), status: status, depth: depth, alertDepth: alert_depth}
        end
      end)

    %{
      name: "Recording Buffers",
      status: worst_status(Enum.map(buffers, & &1.status)),
      buffers: buffers
    }
  rescue
    e ->
      Logger.error("[health] recording buffers check raised: #{Exception.message(e)}")
      %{name: "Recording Buffers", status: "DOWN", buffers: [], error: Exception.message(e)}
  end

  # ── Helpers ──────────────────────────────────────────────────────────────

  # EVERY error string a probe reports goes through here, whether it came from
  # an exit reason, a Postgrex error or an exception message. A DBConnection
  # error runs to hundreds of characters of advice about sandbox ownership,
  # and this string is rendered into the JSON body and, through the worker,
  # into a notification message the column caps at 1000 — so a verbatim
  # reason could be the thing that stops the operator being told anything at
  # all, during the outage it describes.
  @max_reason_length 200

  defp describe(reason) when is_binary(reason), do: String.slice(reason, 0, @max_reason_length)

  defp describe(reason) do
    reason
    |> inspect(limit: 5, printable_limit: @max_reason_length)
    |> String.slice(0, @max_reason_length)
  end

  defp percent(_, 0), do: nil
  defp percent(part, total), do: Float.round(part / total * 100, 1)

  defp bytes_to_gb(bytes), do: Float.round(bytes / 1_073_741_824, 2)
  defp kb_to_gb(kb), do: Float.round(kb / 1_048_576, 2)
  defp bytes_to_mb(bytes), do: Float.round(bytes / 1_048_576, 1)

  defp as_float(n) when is_integer(n), do: n / 1
  defp as_float(n) when is_float(n), do: n

  defp config(key, default), do: Application.get_env(:alternera, key, default)
end
