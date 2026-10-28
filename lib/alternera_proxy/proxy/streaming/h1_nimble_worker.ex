defmodule AlterneraProxy.Proxy.Streaming.H1NimbleWorker do
  @moduledoc """
  `NimblePool` worker for `H1ConnectionPool`. The worker payload is an
  `H1Connection` struct (passive — no GenServer). Cut #2 of FR-017a
  replaces the cut #1 poolboy + GenServer worker so that socket I/O
  happens directly in the codec process, eliminating the per-request
  GenServer.call overhead measured in cut #1.

  ## Lifecycle

    * `init_pool/1` — receives the connect args from `H1ConnectionPool`,
      stashes them as the pool state.
    * `init_worker/1` — builds an `H1Connection` struct and connects it
      eagerly via `{:async, fun}` + `H1Dialer` (a long-lived executor that
      dials and hands the socket straight to the pool process), so checkout
      hands out already-connected workers. The old first-use lazy connect
      made the CALLER dial while holding its checked-out worker — under a
      cold-start herd every multi-second `:ssl.connect` (queued on OTP's
      singleton `tls_connection_sup`) held a pool slot hostage, producing
      the synchronized `pool_full` 503 bursts on the H2→H1 bridge. If the
      eager dial fails, the worker falls back to `socket: nil` and the
      first caller dials inline (pre-async semantics, real error surfaced).
    * `handle_checkout/4` — transfers the socket's `controlling_process`
      to the caller, hands the conn struct over.
    * `handle_checkin/4` — caller returns `{:ok, conn}` to keep the
      worker, or `:close` to drop it. Socket ownership transfers back
      to the pool process before checkin so subsequent checkouts can
      transfer it onward.
    * `terminate_worker/3` — closes the socket cleanly.
  """

  @behaviour NimblePool

  require Logger

  alias AlterneraProxy.Proxy.Streaming.{H1Connection, H1Dialer}
  alias AlterneraProxy.Settings

  ## ── NimblePool callbacks ──────────────────────────────────────────────

  @impl true
  def init_pool(connect_opts) do
    {:ok, connect_opts}
  end

  @impl true
  def init_worker(connect_opts) do
    case H1Connection.new(connect_opts) do
      %H1Connection{} = conn ->
        emit_worker_event(:init, connect_opts, %{})

        if eager_dial?() do
          pool_pid = self()
          {:async, fn -> eager_connect(conn, pool_pid, connect_opts) end, connect_opts}
        else
          # Lazy (pre-eager) semantics: nil-socket worker, first caller
          # dials inline. Kill switch for the eager path — used to bisect
          # the 2026-07-10 VM segfaults (NimblePool's async init runs a
          # `Process.demonitor(_, [:flush])` in the pool per completion,
          # which the eager path multiplies ~100× per burst).
          {:ok, conn, connect_opts}
        end

      {:error, reason} ->
        emit_worker_event(:init_failed, connect_opts, %{reason: reason})
        {:error, reason}
    end
  end

  # Default FALSE: the eager path is a proven trigger for an OTP VM bug
  # (beam.smp segfaults in erts msgq recv-marker code under burst — 21
  # crashes across OTP 27.3.4/28.3.1/28.5.0.3 on 2026-07-09/10, zero after
  # disabling). With the TLS connect gate keeping inline dials fast, lazy
  # init measures 100% success across all load tiers, so the eager path
  # buys nothing worth a VM crash. Do not re-enable without several
  # full-tier load runs + `dmesg | grep segfault` checks.
  defp eager_dial?, do: Application.get_env(:alternera_proxy, :h1_eager_dial, false)

  # Runs in a pool-owned task (NimblePool async init). Delegates the dial
  # to a long-lived `H1Dialer` executor so checkout hands out
  # already-connected workers — with the old first-use lazy connect, the
  # caller dialed while holding its checked-out worker, and under a
  # cold-start herd every multi-second `:ssl.connect` (queued on OTP's
  # singleton tls_connection_sup) held a pool slot hostage: the
  # synchronized pool_full 503 bursts on the H2→H1 bridge scenarios.
  #
  # This task itself NEVER owns the socket — the dialer connects and hands
  # the socket straight to the pool process. Dialing here (in a process
  # that exits the instant it returns) put an ephemeral owner in the
  # ownership chain and coincided with reproducible beam.smp segfaults in
  # the ERTS msgq receive-marker code under Overload churn (OTP 28.3.1,
  # 5× at offset 0x39ffbe, 2026-07-09/10).
  #
  # On ANY failure fall back to the nil-socket worker (the pre-async
  # behavior): the first caller dials inline and surfaces the real error
  # with unchanged semantics. Never raise/exit here — NimblePool retries a
  # failed async init immediately and unpaced, which against a refusing
  # upstream becomes a hot dial loop.
  @doc false
  def eager_connect(%H1Connection{} = conn, pool_pid, connect_opts) do
    case H1Dialer.dial(conn, pool_pid) do
      {:ok, connected} ->
        # Arm the idle stamp so the checkout staleness guard covers time
        # spent unused in the pool.
        H1Connection.mark_returned_to_pool(connected)

      {:error, reason} ->
        # Log at the handling layer (CLAUDE.md: every recovered error gets a
        # Logger call) — dialer-originated reasons like :dial_expired /
        # :pool_gone are surfaced nowhere else.
        Logger.warning(
          "[H1NimbleWorker] eager connect failed for " <>
            "#{Keyword.get(connect_opts, :host)}:#{Keyword.get(connect_opts, :port)} " <>
            "(#{inspect(reason)}) — falling back to lazy dial"
        )

        emit_worker_event(:eager_connect_failed, connect_opts, %{reason: reason})
        conn
    end
  rescue
    e ->
      Logger.warning(
        "[H1NimbleWorker] eager connect crashed for " <>
          "#{Keyword.get(connect_opts, :host)}:#{Keyword.get(connect_opts, :port)}: " <>
          Exception.message(e)
      )

      conn
  catch
    # Exits/throws (NOT exceptions — rescue misses them): e.g. a DB-pool
    # checkout EXIT from the tenant TLS-opts lookup under load. Letting one
    # escape kills the async-init task, and NimblePool retries a failed
    # async init IMMEDIATELY and unpaced — a hot spawn/retry loop that can
    # grind the whole node down. Fall back to the nil-socket worker instead.
    kind, reason ->
      Logger.warning(
        "[H1NimbleWorker] eager connect #{kind} for " <>
          "#{Keyword.get(connect_opts, :host)}:#{Keyword.get(connect_opts, :port)}: " <>
          inspect(reason)
      )

      conn
  end

  @impl true
  def handle_checkout(:checkout, {caller_pid, _ref}, conn, pool_state) do
    # This runs in the pool process, which `H1PoolSupervisor` started and which
    # records a worker's close; it takes on the chain of the caller it is
    # serving now. `$callers` hand-off for tests: a no-op outside the test build
    # (see `AlterneraProxy.ScopedEnv`).
    AlterneraProxy.ScopedEnv.adopt_callers(AlterneraProxy.ScopedEnv.callers_of(caller_pid))

    # Refuse to reuse a connection that has been idle longer than the
    # tenant's `http1_idle_timeout_ms`. The `{:active, :once}` close
    # detection (handle_info) only fires on a real FIN/RST — a middlebox /
    # load balancer that silently drops an idle keep-alive flow leaves the
    # socket looking open, so without this guard we'd send the request into
    # a half-open connection and block until the full `read_timeout_ms`
    # (observed as a 120s Gateway Timeout). `{:remove, ...}` makes NimblePool
    # discard this worker and lazily connect a fresh one.
    if stale_idle?(conn, pool_state) do
      emit_worker_event(:idle_reuse_expired, pool_state, %{
        idle_ms: H1Connection.idle_ms(conn),
        connection_id: conn.outbound_record_id
      })

      {:remove, :idle_reuse_expired, pool_state}
    else
      # 1. Take socket out of `{:active, :once}` mode (which we put it in
      #    on checkin so we'd get notified about idle-side closes).
      # 2. Transfer ownership to the caller (passive recv from a non-owner
      #    returns :einval).
      # 3. First-time checkout: socket may be `nil` (lazy connect deferred
      #    to first I/O); both setops + transfer are no-ops for nil.
      with :ok <- H1Connection.set_active(conn, false),
           :ok <- H1Connection.transfer_to(conn, caller_pid) do
        {:ok, conn, conn, pool_state}
      else
        {:error, reason} ->
          # Likely the previous owner already closed the socket, or
          # set_active raced with a kernel-level close. Drop the worker.
          {:remove, {:checkout_transfer_failed, reason}, pool_state}
      end
    end
  end

  # A nil socket (never connected) or a never-pooled worker is always fresh.
  defp stale_idle?(%H1Connection{socket: nil}, _pool_state), do: false

  defp stale_idle?(%H1Connection{} = conn, pool_state) do
    case H1Connection.idle_ms(conn) do
      nil -> false
      idle_ms -> idle_ms > idle_reuse_cap_ms(pool_state)
    end
  end

  defp idle_reuse_cap_ms(pool_state) do
    tenant_id = Keyword.get(pool_state, :tenant_id)
    Settings.get_pool_setting(tenant_id, :http1_idle_timeout_ms)
  rescue
    _ -> Settings.Defaults.http1_idle_timeout_ms()
  end

  @impl true
  def handle_checkin({:ok, %H1Connection{} = conn}, _from, _old_conn, pool_state) do
    # Caller (codec) already transferred socket ownership back to us in
    # the transaction wrapper. Stamp the idle clock (consumed by the next
    # checkout's `http1_idle_timeout_ms` staleness guard), then flip to
    # `{:active, :once}` so the BEAM delivers `{:tcp_closed, _}` /
    # `{:ssl_closed, _}` to this process if upstream closes the keep-alive
    # idle. `handle_info/2` below picks them up and removes the worker.
    conn = H1Connection.mark_returned_to_pool(conn)

    case H1Connection.set_active(conn, :once) do
      :ok -> {:ok, conn, pool_state}
      {:error, _} -> {:remove, :checkin_set_active_failed, pool_state}
    end
  end

  def handle_checkin(:close, _from, _old_conn, pool_state) do
    # Caller signaled the conn is broken (drain failure / discard).
    {:remove, :caller_closed, pool_state}
  end

  # The caller closed the conn itself, and closed its `outbound_connections`
  # row (`H1ConnectionPool.run_checked_out/3`). The worker state here is the
  # conn as it was checked OUT: for a worker the caller dialed, it has no
  # socket and no row id, which is why the caller does the close.
  def handle_checkin(:closed, _from, _old_conn, pool_state) do
    {:remove, :caller_closed_conn, pool_state}
  end

  def handle_checkin({:error, reason}, _from, _old_conn, pool_state) do
    {:remove, {:caller_error, reason}, pool_state}
  end

  @impl true
  def handle_info(message, %H1Connection{} = conn) do
    # NimblePool delivers messages-the-worker-might-care-about here.
    # When the worker is IDLE (`{:active, :once}` from handle_checkin)
    # the BEAM forwards transport-close events to the pool process.
    # We pattern-match for THIS conn's socket and remove the worker
    # proactively — next checkout gets a fresh worker instead of
    # discovering staleness mid-request.
    if H1Connection.close_message?(conn, message) do
      {:remove, :upstream_closed}
    else
      {:ok, conn}
    end
  end

  def handle_info(_message, other) do
    # Unknown worker_state shape (shouldn't happen) — ignore.
    {:ok, other}
  end

  @impl true
  # Already closed, and its row recorded, by the caller (`:closed` checkin):
  # closing this checked-out copy again would record the close a second time
  # with the counts it had before the checkout.
  def terminate_worker(:caller_closed_conn = reason, %H1Connection{} = conn, pool_state) do
    emit_worker_event(:terminate, pool_state, %{
      reason: reason,
      connection_id: conn.outbound_record_id
    })

    {:ok, pool_state}
  end

  def terminate_worker(reason, %H1Connection{} = conn, pool_state) do
    emit_worker_event(:terminate, pool_state, %{
      reason: reason,
      connection_id: conn.outbound_record_id
    })

    H1Connection.close(conn)
    {:ok, pool_state}
  end

  def terminate_worker(reason, _other, pool_state) do
    emit_worker_event(:terminate, pool_state, %{reason: reason})
    {:ok, pool_state}
  end

  ## ── telemetry ─────────────────────────────────────────────────────────

  # Per the cut-#2 NimblePool architecture, "workers" are H1Connection
  # struct payloads held in the NimblePool process state — there is no
  # separate worker process. We expose `pool_pid` (the NimblePool
  # GenServer's pid, returned by `self()` during init_worker /
  # terminate_worker — both of which run inside the pool process) NOT
  # the contract's `worker_pid`, because every worker in the same pool
  # would report the SAME pid, which would mislead consumers expecting
  # per-worker isolation. `connection_id` is the ConnectionRecorder
  # UUID; nil until the lazy connect happens, populated by the time
  # `:terminate` fires for any worker that handled traffic.
  defp emit_worker_event(name, connect_opts, extra_meta) do
    meta =
      %{
        tenant_id: Keyword.get(connect_opts, :tenant_id),
        host: Keyword.get(connect_opts, :host),
        port: Keyword.get(connect_opts, :port),
        scheme: Keyword.get(connect_opts, :scheme),
        pool_pid: self()
      }
      |> Map.merge(extra_meta)

    :telemetry.execute(
      [:alternera_proxy, :streaming, :h1_pool, :worker, name],
      %{system_time: System.system_time()},
      meta
    )
  end
end
