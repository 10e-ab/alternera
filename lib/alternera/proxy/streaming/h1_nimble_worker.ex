defmodule Alternera.Proxy.Streaming.H1NimbleWorker do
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
    * `handle_checkout/4` — hands the conn struct over. The pool process
      stays the socket's owner: a passive socket is used by any process.
    * `handle_checkin/4` — caller returns `{:ok, conn}` to keep the
      worker, or `:close` to drop it. A caller that dialed the connection
      has made the pool process the socket's owner before it checks in.
    * `handle_pool_cast/2` and `handle_info/2` — every `@watch_interval_ms`
      the pool sets the connections that have idled that long to tell it of
      a close (`{:active, :once}`), and drops those that do. Not at the
      checkin: a busy connection would be set and unset for every request.
      What a connection not watched yet has missed, the caller finds before
      it uses it (`H1Connection.check_reuse/1`).
    * `terminate_worker/3` — closes the socket cleanly.
    * `terminate_pool/2` — gives each connection in use to the caller using
      it, so a request in flight outlives its pool.
  """

  @behaviour NimblePool

  require Logger

  alias Alternera.Proxy.Streaming.{H1Connection, H1Dialer, H1PoolRegistry}
  alias Alternera.Settings

  # How often the pool looks for idle connections to watch, and how long one
  # has idled before it is: a close is heard of within two of these.
  @watch_interval_ms 1_000

  ## ── NimblePool callbacks ──────────────────────────────────────────────

  @impl true
  def init_pool(connect_opts) do
    NimblePool.cast_after(self(), :watch_idle, @watch_interval_ms)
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
  defp eager_dial?, do: Application.get_env(:alternera, :h1_eager_dial, false)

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
    # (see `Alternera.ScopedEnv`).
    Alternera.ScopedEnv.adopt_callers(Alternera.ScopedEnv.callers_of(caller_pid))

    # Refuse to reuse a connection that has been idle longer than the
    # tenant's `http1_idle_timeout_ms`. The close detection of a watched
    # connection (handle_info) only fires on a real FIN/RST — a middlebox /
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
      # The caller reads the socket itself, so it must be passive. Only one
      # that idled long enough to be watched is not, so this is no socket
      # call for a busy connection. The pool stays the socket's owner.
      case H1Connection.unwatch(conn) do
        {:ok, conn} ->
          {:ok, conn, conn, pool_state}

        {:error, reason} ->
          # The upstream closed it: drop the worker.
          Logger.debug(
            "[H1NimbleWorker] #{conn.host}:#{conn.port} closed while idle (#{inspect(reason)})"
          )

          {:remove, {:checkout_closed, reason}, pool_state}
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
    # The caller did everything the connection needs to idle here before
    # it checked in (`H1ConnectionPool.return_to_pool/2`): stamped the idle
    # clock the next checkout's `http1_idle_timeout_ms` staleness guard
    # reads, and made this process the socket's owner. None of it is done
    # here: this process serves one caller at a time.
    {:ok, conn, pool_state}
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

  # The caller has the connection still: it closed the one it was given and
  # will dial another, or it dialed this one and is about to return it.
  @impl true
  def handle_update({:replaced, %H1Connection{} = conn}, _closed, pool_state) do
    emit_worker_event(:terminate, pool_state, %{reason: :not_reusable})
    emit_worker_event(:init, pool_state, %{})
    {:ok, conn, pool_state}
  end

  def handle_update({:dialed, %H1Connection{} = conn}, _undialed, pool_state),
    do: {:ok, conn, pool_state}

  # A cast reaches the pool once, a message every idle worker: the cast keeps
  # the time and sends the message. NimblePool's own `worker_idle_timeout` is
  # not used, because it restarts a worker's clock at every message the pool
  # gets, and a caller that closes a connection sends it one.
  @impl true
  def handle_pool_cast(:watch_idle, pool_state) do
    NimblePool.cast_after(self(), :watch_idle, @watch_interval_ms)
    send(self(), :watch_idle)
    {:noreply, pool_state}
  end

  @impl true
  def handle_info(:watch_idle, %H1Connection{} = conn) do
    if (H1Connection.idle_ms(conn) || 0) >= @watch_interval_ms do
      case H1Connection.watch(conn) do
        {:ok, conn} ->
          {:ok, conn}

        {:error, reason} ->
          Logger.debug(
            "[H1NimbleWorker] #{conn.host}:#{conn.port} closed while idle (#{inspect(reason)})"
          )

          {:remove, :upstream_closed}
      end
    else
      {:ok, conn}
    end
  end

  def handle_info(message, %H1Connection{} = conn) do
    # NimblePool delivers messages-the-worker-might-care-about here.
    # When the worker is watched (`{:active, :once}`, above)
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

  # The pool is going, its idle workers closed already. It owns the sockets
  # of the connections in use, and a socket closes with its owner, so each is
  # given to the caller using it, which is told and closes it when it is done
  # (`H1ConnectionPool.close_if_given/3`).
  #
  # The pool leaves the registry first, which is where a caller that is done
  # looks. What callers sent before that is in the mailbox, and counts.
  #
  # NimblePool passes its whole state here, not the pool state its docs name;
  # the connections in use are only in the former.
  @impl true
  def terminate_pool(reason, %{requests: requests, state: pool_state}) do
    for key <- Registry.keys(H1PoolRegistry, self()),
        do: Registry.unregister(H1PoolRegistry, key)

    for {ref, {caller, _monitor, :state, conn}} <- requests do
      conn = last_update(ref, conn)

      receive do
        {NimblePool, :checkin, ^ref, returned} ->
          end_returned(returned, conn, reason, pool_state)

        {NimblePool, :cancel, ^ref, why} ->
          terminate_worker(why, conn, pool_state)
      after
        0 -> give_to_caller(conn, {caller, ref}, reason, pool_state)
      end
    end

    :ok
  end

  defp last_update(ref, conn) do
    receive do
      {NimblePool, :update, ^ref, {_what, conn}} -> last_update(ref, conn)
    after
      0 -> conn
    end
  end

  defp end_returned(returned, conn, reason, pool_state) do
    case handle_checkin(returned, nil, conn, pool_state) do
      {:ok, idle_conn, _} -> terminate_worker(reason, idle_conn, pool_state)
      {:remove, why, _} -> terminate_worker(why, conn, pool_state)
    end
  end

  defp give_to_caller(conn, {caller, ref}, reason, pool_state) do
    case H1Connection.transfer_to(conn, caller) do
      :ok ->
        send(caller, {__MODULE__, :given, ref})

      # Its caller dialed it and had not made the pool the owner yet.
      {:error, _not_owner} when conn.socket_owner == caller ->
        :ok

      {:error, why} ->
        # The caller died, or the connection is closed already.
        Logger.warning(
          "[H1NimbleWorker] connection to #{conn.host}:#{conn.port} not given to its " <>
            "caller as its pool stopped (#{inspect(why)}); closing it"
        )

        terminate_worker(reason, conn, pool_state)
    end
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
      [:alternera, :streaming, :h1_pool, :worker, name],
      %{system_time: System.system_time()},
      meta
    )
  end
end
