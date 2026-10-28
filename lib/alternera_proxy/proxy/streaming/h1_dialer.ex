defmodule AlterneraProxy.Proxy.Streaming.H1Dialer do
  @moduledoc """
  A fixed pool of **long-lived** dial executors for the H1 pools' eager
  (async worker init) upstream connects.

  ## Why not dial inside the NimblePool async-init task

  The async-init task is an ephemeral process: it would own the socket
  through `:ssl.connect`/`:gen_tcp.connect`, transfer ownership to the pool
  process, and exit immediately. Under Overload dial churn that
  owner-dies-right-after-transfer pattern coincided with reproducible
  `beam.smp` segfaults in the ERTS message-queue receive-marker code
  (OTP 28.3.1, same offset `0x39ffbe`, 5 occurrences 2026-07-09/10, each
  taking the whole node down mid-load-test). Long-lived dialers keep every
  socket owner stable across the handoff chain:
  dialer (persistent) → pool (persistent) → codec caller (live for the
  request) → pool.

  ## Concurrency bound

  `@dialer_count` serial executors is also the structural cap on
  concurrent eager dials node-wide, complementing the `:ssl.connect` gate
  in `H1Connection` (which still guards the callers' inline fallback
  dials). Queueing happens in dialer mailboxes; requests older than
  `@stale_dial_ms` when dequeued are answered `{:error, :dial_expired}`
  instead of dialing for a checkout that has long since timed out — the
  pool worker then falls back to nil-socket (lazy) semantics.

  Head-of-line note: a blackholed upstream (connect timeout, no RST)
  serializes behind one dialer for up to the connect timeout. Dial
  assignment spreads keys via `:erlang.phash2`, so one bad upstream can
  slow at most its hash slice, not the whole fleet.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Proxy.Streaming.H1Connection

  @dialer_count 16
  # H1Connection's @connect_timeout_default (10s) + scheduling headroom
  @dial_call_timeout_ms 12_000
  # older-than-this queued dial requests are answered :dial_expired —
  # the checkout that wanted the worker has already timed out (5s default)
  @stale_dial_ms 4_500

  ## ── public API ─────────────────────────────────────────────────────────

  @doc """
  Child specs for the dialer fleet — spliced into the proxy supervisor's
  child list ahead of the listener. Returns `[]` when `h1_eager_dial` is
  off (the shipped default): the fleet's only caller is the eager-dial
  path, so with the flag off the 16 GenServers would be pure dead weight
  sitting inside the `:rest_for_one` chain's blast radius. Flipping the
  flag therefore requires a restart, which the config comment demands
  anyway (segfault-checked load runs).
  """
  @spec pool_specs() :: [Supervisor.child_spec()]
  def pool_specs do
    if Application.get_env(:alternera_proxy, :h1_eager_dial, false) do
      for i <- 0..(@dialer_count - 1) do
        Supervisor.child_spec({__MODULE__, i}, id: {:h1_dialer, i})
      end
    else
      []
    end
  end

  @doc """
  Dial `conn`'s upstream from a stable dialer process and hand the
  connected socket to `pool_pid`. Returns `{:ok, connected_conn}` (socket
  owned by the pool) or `{:error, reason}`.

  Safe to call from ephemeral processes (the NimblePool async-init task):
  the caller never owns the socket at any point.
  """
  @spec dial(H1Connection.t(), pid()) :: {:ok, H1Connection.t()} | {:error, term()}
  def dial(%H1Connection{} = conn, pool_pid) when is_pid(pool_pid) do
    # Hash by upstream ONLY — including self() (an ephemeral async-init
    # task pid, unique per dial) would scatter one blackholed upstream's
    # slow dials across the whole fleet, defeating the hash-slice isolation
    # the moduledoc promises.
    idx = :erlang.phash2({conn.host, conn.port}, @dialer_count)

    GenServer.call(
      name(idx),
      {:dial, conn, pool_pid, System.monotonic_time(:millisecond)},
      @dial_call_timeout_ms
    )
  catch
    :exit, reason ->
      # Dialer busy past the call timeout, or the fleet is (re)starting.
      # The caller falls back to lazy-connect semantics; log so a dead
      # fleet is visible rather than silently degrading every dial.
      Logger.warning(
        "[H1Dialer] dial call failed for #{conn.host}:#{conn.port}: #{inspect(reason)}"
      )

      {:error, :dialer_unavailable}
  end

  def start_link(index) do
    GenServer.start_link(__MODULE__, index, name: name(index))
  end

  defp name(index), do: :"h1_dialer_#{index}"

  ## ── GenServer ──────────────────────────────────────────────────────────

  @impl true
  def init(index), do: {:ok, index}

  @impl true
  def handle_call({:dial, conn, pool_pid, enqueued_at_ms}, _from, index) do
    cond do
      System.monotonic_time(:millisecond) - enqueued_at_ms > @stale_dial_ms ->
        # The checkout this dial was for has already hit its own timeout;
        # dialing now would waste a slot on a dead demand.
        {:reply, {:error, :dial_expired}, index}

      not Process.alive?(pool_pid) ->
        # Pool stopped (tenant settings save / stop_tenant) while this
        # request sat queued.
        {:reply, {:error, :pool_gone}, index}

      true ->
        {:reply, do_dial(conn, pool_pid), index}
    end
  end

  defp do_dial(conn, pool_pid) do
    case H1Connection.connect(conn) do
      {:ok, connected} ->
        case H1Connection.transfer_to(connected, pool_pid) do
          :ok ->
            {:ok, connected}

          {:error, reason} ->
            # Pool died between the aliveness check and the transfer, or
            # the socket closed mid-handoff.
            Logger.warning(
              "[H1Dialer] socket handoff to pool failed for " <>
                "#{conn.host}:#{conn.port}: #{inspect(reason)}"
            )

            H1Connection.close(connected)
            {:error, {:pool_transfer_failed, reason}}
        end

      {:error, reason, _failed_conn} ->
        # Already logged by H1Connection.ensure_connected.
        {:error, reason}
    end
  rescue
    e ->
      Logger.warning(
        "[H1Dialer] dial crashed for #{conn.host}:#{conn.port}: #{Exception.message(e)}"
      )

      {:error, {:dial_crashed, Exception.message(e)}}
  catch
    # Exits (NOT exceptions — rescue misses them): e.g. a DB-pool checkout
    # EXIT from the tenant TLS-opts lookup under load. Letting one escape
    # crashes this dialer, and under the proxy supervisor's :rest_for_one
    # a dialer crash restarts the LISTENER (and >10 crashes in 10s kill the
    # app) — for a dial failure the caller handles fine as an error tuple.
    kind, reason ->
      Logger.warning("[H1Dialer] dial #{kind} for #{conn.host}:#{conn.port}: #{inspect(reason)}")

      {:error, {:dial_crashed, {kind, reason}}}
  end
end
