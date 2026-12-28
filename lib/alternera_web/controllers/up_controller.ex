defmodule AlterneraWeb.UpController do
  @moduledoc """
  Unauthenticated readiness probe for a load balancer (`GET /up`).

  Deliberately the cheap counterpart to `AlterneraWeb.HealthController`:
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

  ## Draining

  Two different flags put a node out of rotation, and the difference matters:

    * **Preemptive drain** (`ProxyHelpers.draining?/0`) — an operator marked a
      *running* node draining via `HttpProxyServer.start_draining/0`. The node
      keeps accepting and serving exactly as before; only this endpoint's
      answer changes. That is the point: the LB stops sending new connections
      while everything already in flight finishes normally, with no
      refused-connection window. Undone with `stop_draining/0`.

    * **Shutdown** (`ProxyHelpers.shutting_down?/0`) — the listener is on its
      way down and keep-alive loops are bailing out before their next request.

  On SIGTERM the drain flag is set by `Alternera.Application.prep_stop/1`,
  which runs *before* the supervision tree comes down and therefore while
  Phoenix is still serving. Without that hook the 503 was unreachable on a
  real shutdown: `Application` lists `Proxy.Supervisor` before
  `AlterneraWeb.Endpoint` and OTP terminates children in reverse, so
  `HttpProxyServer.terminate/2` sets `:shutting_down` only after the endpoint
  has stopped answering — an LB saw refused connections, never a 503.

  The hook is only half of it: the LB also needs time to *notice*. That is
  `ALTERNERA_SHUTDOWN_DRAIN_HOLD_SECONDS`
  (`Defaults.shutdown_drain_hold_seconds/0`), which holds in `prep_stop/1`
  with the node draining and the endpoint up. It defaults to 0, so a plain
  `mix phx.server` restart is unaffected; set it to a few LB check intervals
  wherever a load balancer polls this endpoint.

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

  use AlterneraWeb, :controller

  require Logger

  alias Alternera.Proxy.AcceptWorkerSupervisor
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.HttpProxyServer
  alias Alternera.Proxy.ProxyHelpers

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
      # Checked before everything else, including the disabled-proxy branch: a
      # drain is an explicit instruction to leave the rotation, and it has to
      # hold on a web-only node too.
      ProxyHelpers.shutting_down?() ->
        {503,
         %{status: "DOWN", draining: true, reason: "shutting down", proxy: safe_proxy_info()}}

      ProxyHelpers.draining?() ->
        {503, %{status: "DOWN", draining: true, reason: "draining", proxy: safe_proxy_info()}}

      System.get_env("DISABLE_PROXY_SERVER") == "true" ->
        # Web-only node (or a test run): there is no listener to report on, so
        # readiness is about the web tier answering at all.
        {200, %{status: "UP", draining: false, note: "proxy server disabled"}}

      Alternera.NodeRole.load?() ->
        # A load node only sends simulated requests: it has no listener.
        {200, %{status: "UP", draining: false, note: "load node: no listener"}}

      Process.whereis(HttpProxyServer) == nil ->
        {503, %{status: "DOWN", draining: false, reason: "listener not running"}}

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
      Logger.error(
        "[Up] Readiness probe raised: #{Exception.message(e)}\n" <>
          Exception.format_stacktrace(__STACKTRACE__)
      )

      {503, %{status: "DOWN", draining: false, reason: Exception.message(e)}}
  catch
    # Not merely defensive: every reader below is a call into another process,
    # so a supervisor or tracker that is down (or restarting) exits the caller
    # rather than raising, and `rescue` alone would not see it.
    :exit, reason ->
      Logger.error("[Up] Readiness probe exited: #{inspect(reason)}")

      {503, %{status: "DOWN", draining: false, reason: "probe failed: #{inspect(reason)}"}}
  end

  # The drain branches run even when there is no listener (web-only node, or a
  # listener already gone), so they cannot assume `proxy_info/0` will answer.
  # A drain verdict must never degrade into a probe-failure 503 with a
  # confusing reason — the status code is the same, but the body is what an
  # operator reads to tell a planned drain from a broken node.
  defp safe_proxy_info do
    if Process.whereis(HttpProxyServer), do: proxy_info(), else: nil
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
