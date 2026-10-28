defmodule AlterneraProxyWeb.HealthController do
  @moduledoc """
  Health endpoint for an external monitoring system.

  NOT a load-balancer probe: the checks here run real DB queries and OS
  probes and the endpoint is gated by a bearer token
  (`AlterneraProxyWeb.Plugs.HealthToken`). The LB probe is a separate, cheap
  endpoint: `GET /up` (`AlterneraProxyWeb.UpController`) — unauthenticated, no
  DB, no OS probes. Keep them apart: this one is for an operator or monitor
  reading a body, that one is for a verdict an LB acts on automatically.

  The checks themselves live in `AlterneraProxy.Monitoring.HealthCheck`, which
  `AlterneraProxy.Workers.HealthCheckWorker` also runs on a schedule so the
  same findings reach operators as notifications. This module is only the
  rendering half: statuses to HTTP, dependency maps to ordered JSON.

  Three-state statuses (per dependency and overall):
  - `UP` / overall `OK` — everything healthy (HTTP 200)
  - `DEGRADED` — resource pressure: the service still works but something
    needs attention (high CPU load, low memory, full disk, BEAM limits,
    Oban backlog, recording-buffer backlog). HTTP 200 — the monitor reads
    the body.
  - `DOWN` — hard failure: a dependency the service cannot function
    without (DB unreachable, proxy listener dead, recording-buffer table
    missing). HTTP 503.

  The body shape follows a conventional `/health` payload so monitoring
  dashboards can treat this and sibling services uniformly:
  `{status, apiName, timestamp, dependencies: [...]}`.
  """

  use AlterneraProxyWeb, :controller

  alias AlterneraProxy.Monitoring.HealthCheck

  @api_name "alternera-proxy"

  # Field order applied recursively when serializing the response, so dashboards
  # see identifying fields before measurements. Keys not listed here fall to
  # the end in iteration order.
  @field_order [
    :name,
    :status,
    :host,
    :note,
    :port,
    :mount,
    :table,
    :depth,
    :alertDepth,
    :usagePercent,
    :loadAvg1,
    :cpuCount,
    :loadPerCore,
    :alertLoadPerCore,
    :totalGb,
    :availableGb,
    :availablePercent,
    :alertAvailablePercent,
    :totalSwapGb,
    :freeSwapGb,
    :freeSwapPercent,
    :alertFreeSwapPercent,
    :usedPercent,
    :alertUsedPercent,
    :runQueue,
    :count,
    :limit,
    :totalMb,
    :binaryMb,
    :alertBinaryMb,
    :oldestAgeSeconds,
    :alertOldestAgeSeconds,
    :acceptWorkers,
    :activeConnections,
    :repos,
    :cpu,
    :memory,
    :disks,
    :processes,
    :ports,
    :ets,
    :atoms,
    :queues,
    :buffers,
    :error
  ]

  def show(conn, _params) do
    now = DateTime.utc_now()
    %{status: overall, dependencies: dependencies} = HealthCheck.check(now)

    # DEGRADED still returns 200: the service works, the monitor reads the body.
    status_code = if overall == "DOWN", do: 503, else: 200

    payload =
      Jason.OrderedObject.new(
        status: overall,
        apiName: @api_name,
        timestamp: DateTime.to_iso8601(now),
        dependencies: Enum.map(dependencies, fn {_key, dep} -> deep_order(dep) end)
      )

    conn
    |> put_status(status_code)
    |> json(payload)
  end

  defp deep_order(map) when is_map(map) and not is_struct(map) do
    listed = Enum.filter(@field_order, &Map.has_key?(map, &1))
    rest = Map.keys(map) -- listed

    Jason.OrderedObject.new(
      Enum.map(listed ++ rest, fn key -> {key, deep_order(Map.get(map, key))} end)
    )
  end

  defp deep_order(list) when is_list(list), do: Enum.map(list, &deep_order/1)
  defp deep_order(other), do: other
end
