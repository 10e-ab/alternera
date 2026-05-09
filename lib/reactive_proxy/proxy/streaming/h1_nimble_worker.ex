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
      %H1Connection{} = conn -> {:ok, conn, connect_opts}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def handle_checkout(:checkout, {caller_pid, _ref}, conn, pool_state) do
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

  @impl true
  def handle_checkin({:ok, %H1Connection{} = conn}, _from, _old_conn, pool_state) do
    # Caller (codec) already transferred socket ownership back to us in
    # the transaction wrapper. Now flip to `{:active, :once}` so the
    # BEAM delivers `{:tcp_closed, _}` / `{:ssl_closed, _}` to this
    # process if upstream closes the keep-alive idle. `handle_info/2`
    # below picks them up and removes the worker proactively.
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
  def terminate_worker(_reason, %H1Connection{} = conn, pool_state) do
    H1Connection.close(conn)
    {:ok, pool_state}
  end

  def terminate_worker(_reason, _other, pool_state) do
    {:ok, pool_state}
  end
end
