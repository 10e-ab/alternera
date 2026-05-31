defmodule ReactiveProxy.Proxy.Streaming.H1NimbleWorker do
  @moduledoc """
  `NimblePool` worker for `H1ConnectionPool`. The worker payload is an
  `H1Connection` struct (passive — no GenServer). Cut #2 of FR-017a
  replaces the cut #1 poolboy + GenServer worker so that socket I/O
  happens directly in the codec process, eliminating the per-request
  GenServer.call overhead measured in cut #1.

  ## Lifecycle

    * `init_pool/1` — receives the connect args from `H1ConnectionPool`,
      stashes them as the pool state.
    * `init_worker/1` — builds an `H1Connection` struct with `socket: nil`.
      No connect happens here; the connect is deferred to first use so
      eager pool warm-up doesn't race against an upstream that throttles
      concurrent accepts.
    * `handle_checkout/4` — transfers the socket's `controlling_process`
      to the caller, hands the conn struct over.
    * `handle_checkin/4` — caller returns `{:ok, conn}` to keep the
      worker, or `:close` to drop it. Socket ownership transfers back
      to the pool process before checkin so subsequent checkouts can
      transfer it onward.
    * `terminate_worker/3` — closes the socket cleanly.
  """

  @behaviour NimblePool

  alias ReactiveProxy.Proxy.Streaming.H1Connection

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
        {:ok, conn, connect_opts}

      {:error, reason} ->
        emit_worker_event(:init_failed, connect_opts, %{reason: reason})
        {:error, reason}
    end
  end

  @impl true
  def handle_checkout(:checkout, {caller_pid, _ref}, conn, pool_state) do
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
    ReactiveProxy.Settings.get_pool_setting(tenant_id, :http1_idle_timeout_ms)
  rescue
    _ -> ReactiveProxy.Settings.Defaults.http1_idle_timeout_ms()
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
      [:reactive_proxy, :streaming, :h1_pool, :worker, name],
      %{system_time: System.system_time()},
      meta
    )
  end
end
