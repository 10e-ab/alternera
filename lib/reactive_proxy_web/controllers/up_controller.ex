defmodule ReactiveProxyWeb.UpController do
  @moduledoc """
  Unauthenticated readiness probe for a load balancer (`GET /up`).

  Deliberately the cheap counterpart to `ReactiveProxyWeb.HealthController`:
  no DB queries, no OS probes, no token. Everything it reads is a
  `:persistent_term` lookup, a `Process.whereis/1`, a supervisor child count
  and an ETS counter, so an LB can poll it every couple of seconds without
  charging the node anything.

  It answers ONE question: *should this node be in the load balancer's
  rotation right now?*

    * `200` + `{"status": "UP", ...}` — the proxy listener is up with running
      accept workers and the node is not draining.
    * `503` + `{"status": "DOWN", "reason": ...}` — the listener process is
      gone, it has no running accept workers, or the node is shutting down.

  ## Why the DB is deliberately not checked

  Failing readiness on a DB outage would pull *every* node out of the LB at
  once for a shared dependency, turning a degraded service into an outage.
  The proxy keeps forwarding traffic without the DB (`SettingsCache` is built
  to survive it), so DB health belongs in the deep `/health` endpoint an
  operator or monitoring system reads — not in the verdict an LB acts on
  automatically. Same reasoning for CPU/memory pressure: `DEGRADED` is not a
  reason to stop serving.

  ## Draining — and why the 503 is not (yet) reachable on SIGTERM

  `ProxyHelpers.shutting_down?/0` is set by `HttpProxyServer.terminate/2`.
  On a real shutdown that runs too late for this endpoint to report it:
  `ReactiveProxy.Application` lists `Proxy.Supervisor` BEFORE
  `ReactiveProxyWeb.Endpoint`, and OTP terminates children in reverse order,
  so Phoenix has already stopped serving by the time the flag is set. An LB
  polling `/up` through a SIGTERM sees refused connections, not a 503 — which
  it also treats as down, so the node still leaves the rotation; it just does
  so a beat later and less gracefully than a 503 would manage.

  The branch below is therefore live only for a flag set while the endpoint is
  still up. That is exactly what the preemptive drain lever (round-one item 2
  in `docs/MULTI_INSTANCE_DEPLOYMENT_PLAN.md`) provides: mark a *running* node
  draining, let the LB notice over a few checks, then SIGTERM. Making SIGTERM
  itself visible here needs the flag set before the tree comes down — an
  `Application.prep_stop/1` hook plus a hold long enough for the LB to poll —
  which is that item's work, not this endpoint's.

  ## What the body deliberately does not carry

  This endpoint is unauthenticated and, in the documented HAProxy topology,
  reachable wherever the Phoenix port is. It therefore carries no node
  identity (`node()` would disclose the internal hostname or IP under
  `RELEASE_DISTRIBUTION=name`); read `/health` for that. The counters it does
  carry are the ones round-one item 1 asked for, for drain observability.

  ## `force_ssl`

  `config/prod.exs` excludes `/up` from the `force_ssl` redirect. Without
  that exclusion a plain-HTTP probe gets a `301` before ever reaching this
  controller — and since LB checks typically accept any 2xx/3xx, a draining
  or listener-dead node would look healthy forever.
  """

  use ReactiveProxyWeb, :controller

  alias ReactiveProxy.Proxy.AcceptWorkerSupervisor
  alias ReactiveProxy.Proxy.ConnectionTracker
  alias ReactiveProxy.Proxy.HttpProxyServer
  alias ReactiveProxy.Proxy.ProxyHelpers

  def show(conn, _params) do
    {status, body} = readiness()

    conn
    # A cached probe response is a stale verdict, which is worse than no
    # verdict — intermediaries must never serve one.
    |> put_resp_header("cache-control", "no-store")
    |> put_status(status)
    |> json(body)
  end

  defp readiness do
    cond do
      System.get_env("DISABLE_PROXY_SERVER") == "true" ->
        # Web-only node (or a test run): there is no listener to report on, so
        # readiness is about the web tier answering at all.
        {200, %{status: "UP", draining: false, note: "proxy server disabled"}}

      Process.whereis(HttpProxyServer) == nil ->
        {503, %{status: "DOWN", draining: false, reason: "listener not running"}}

      ProxyHelpers.shutting_down?() ->
        {503, %{status: "DOWN", draining: true, reason: "draining", proxy: proxy_info()}}

      true ->
        info = proxy_info()

        if info.acceptWorkers > 0 do
          {200, %{status: "UP", draining: false, proxy: info}}
        else
          {503,
           %{
             status: "DOWN",
             draining: false,
             reason: "no running accept workers",
             proxy: info
           }}
        end
    end
  rescue
    # A probe that raises would otherwise answer 500 through the error view.
    # Most LBs read that as unhealthy anyway, but answer deliberately.
    e ->
      {503, %{status: "DOWN", draining: false, reason: Exception.message(e)}}
  catch
    # Not merely defensive: every reader below is a call into another process,
    # so a supervisor or tracker that is down (or restarting) exits the caller
    # rather than raising, and `rescue` alone would not see it.
    :exit, reason ->
      {503, %{status: "DOWN", draining: false, reason: "probe failed: #{inspect(reason)}"}}
  end

  defp proxy_info do
    %{
      port: HttpProxyServer.bound_port(),
      acceptWorkers: accept_worker_count(),
      activeConnections: ConnectionTracker.count()
    }
  end

  # `count_children/1` is a single call into the supervisor, unlike
  # `worker_info/0` (which the deep health endpoint uses) — that one runs
  # `Process.info/2` per worker, which is more than a 2-second poll should pay.
  #
  # The supervisor is part of the tree, so the `whereis` guard only matters in
  # the window where it is restarting: `count_children/1` would exit on an
  # unregistered name, and "no worker is accepting" is a readiness verdict
  # (0 workers -> 503) rather than the probe malfunction the `catch` reports.
  defp accept_worker_count do
    if Process.whereis(AcceptWorkerSupervisor) do
      DynamicSupervisor.count_children(AcceptWorkerSupervisor).active
    else
      0
    end
  end
end
