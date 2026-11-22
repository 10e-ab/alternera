defmodule AlterneraProxy.Proxy.Streaming.H2AcquireCoordinator do
  @moduledoc """
  Per-key serializer for `H2ConnectionHolder.acquire/5`. Closes a
  race that previously let concurrent acquires for the same
  `(tenant_id, host, port, scheme)` key spawn duplicate upstream
  holders:

      Codec A: pick_holder(K) → :spawn_new ─┐
      Codec B: pick_holder(K) → :spawn_new ─┴─→ both connect, both register

  With this coordinator, `H2ConnectionHolder.acquire/5` routes through
  a per-key GenServer registered in `H2AcquireRegistry` (keys:
  `:unique`). The first caller for a key starts the coordinator (or
  reuses an existing one); all callers' acquire requests serialize
  through that GenServer's call queue. The first call's `handle_call`
  performs the connect+spawn; subsequent calls find the holder
  already in `H2HolderRegistry` and return it directly.

  Coordinator lifecycle: started on first acquire; lives for
  `@idle_terminate_ms` after the last call before terminating
  normally. A future acquire (after the holder dies / is replaced)
  starts a fresh coordinator.
  """

  use GenServer, restart: :transient

  require Logger

  alias AlterneraProxy.Proxy.Streaming.H2AcquireSupervisor
  alias AlterneraProxy.Proxy.Streaming.H2ConnectionHolder

  @idle_terminate_ms 5_000

  @type acquire_args ::
          {tenant_id :: binary() | nil, host :: binary(), port :: pos_integer(),
           scheme :: :http | :https, opts :: keyword()}

  ## ── public API ─────────────────────────────────────────────────────────

  @doc """
  Acquire a holder for the full holder key. Concurrent callers with the
  same key share one connect+handshake.

  The coordinator key MUST mirror `H2ConnectionHolder`'s registry key —
  `H2ConnectionHolder.holder_key/5`, `{tenant_id, host, port, scheme,
  dial_class, client_identity_fp, generation}`, the dial class being
  `{:site, site_id}` for a reverse site's own upstream — or callers with DIFFERENT holder keys would serialize behind one
  coordinator and, worse, all be handed whatever holder the first
  caller's key produced (feature 028: two client identities to the same
  authority must never share a coordinator).

  Returns `{:ok, holder_pid}` on success, `{:error, reason}` on
  connect/handshake failure (each waiter sees the same error so they
  can decide independently — e.g. RST the inbound stream).
  """
  @spec acquire(binary() | nil, binary(), pos_integer(), :http | :https, keyword()) ::
          {:ok, pid()} | {:error, term()}
  def acquire(tenant_id, host, port, scheme, opts) do
    key = H2ConnectionHolder.holder_key(tenant_id, host, port, scheme, opts)

    args = {tenant_id, host, port, scheme, opts}

    case ensure_coordinator(key) do
      {:ok, pid} ->
        try do
          GenServer.call(pid, {:acquire, args}, acquire_timeout(opts))
        catch
          :exit, {:timeout, _} ->
            Logger.warning("[H2AcquireCoordinator] acquire timed out for #{inspect(key)}")
            {:error, :acquire_timeout}

          :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] ->
            # The coordinator terminated (its idle timer stopped it) after we
            # looked it up but before/while our call was queued — the exit
            # reason is `:noproc` (already gone) or `:normal`/`:shutdown` (it
            # stopped with our call in flight). All three mean "no holder was
            # produced for us", NOT a real error; start a fresh coordinator and
            # retry once. Without catching `:normal`/`:shutdown` here the codec
            # (inbound connection handler) would crash on an uncaught exit.
            retry_acquire(key, args, opts)

          :exit, {{:shutdown, _}, _} ->
            retry_acquire(key, args, opts)

          :exit, reason ->
            # Coordinator crashed with a non-lifecycle reason (a genuine bug
            # in do_acquire/spawn path). Letting the exit propagate would
            # tear down the CALLER — for H2HolderCodec that's the whole
            # multiplexed inbound connection, when only this one stream's
            # acquire failed. Log loudly and degrade to a per-stream error.
            Logger.error(
              "[H2AcquireCoordinator] acquire crashed for #{inspect(key)}: #{inspect(reason)}"
            )

            {:error, {:acquire_crashed, reason}}
        end

      {:error, _} = err ->
        err
    end
  end

  defp retry_acquire(key, args, opts) do
    case ensure_coordinator(key) do
      {:ok, pid} ->
        try do
          GenServer.call(pid, {:acquire, args}, acquire_timeout(opts))
        catch
          :exit, {:timeout, _} ->
            Logger.warning("[H2AcquireCoordinator] acquire retry timed out for #{inspect(key)}")
            {:error, :acquire_timeout}

          :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] ->
            Logger.warning(
              "[H2AcquireCoordinator] acquire retry failed for #{inspect(key)}: " <>
                "coordinator terminated again (#{inspect(reason)})"
            )

            {:error, :acquire_retry_failed}

          :exit, {{:shutdown, _}, _} ->
            Logger.warning(
              "[H2AcquireCoordinator] acquire retry failed for #{inspect(key)}: " <>
                "coordinator shut down again"
            )

            {:error, :acquire_retry_failed}

          :exit, reason ->
            Logger.error(
              "[H2AcquireCoordinator] acquire retry crashed for #{inspect(key)}: #{inspect(reason)}"
            )

            {:error, {:acquire_crashed, reason}}
        end

      err ->
        err
    end
  end

  # A caller with a `:deadline` (a Request step's call,
  # `System.monotonic_time(:millisecond)`) waits no longer than the time left
  # to it; the dial it may have started goes on for the callers after it.
  defp acquire_timeout(opts) do
    wait =
      Keyword.get(opts, :connect_timeout_ms, 10_000) +
        Keyword.get(opts, :handshake_timeout_ms, 5_000) + 5_000

    case Keyword.get(opts, :deadline) do
      nil -> wait
      deadline -> min(wait, max(deadline - System.monotonic_time(:millisecond), 0))
    end
  end

  defp ensure_coordinator(key) do
    case Registry.lookup(AlterneraProxy.Proxy.Streaming.H2AcquireRegistry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        H2AcquireSupervisor.start_coordinator(key)
    end
  end

  ## ── start_link / init ──────────────────────────────────────────────────

  def start_link(opts) do
    key = Keyword.fetch!(opts, :key)
    GenServer.start_link(__MODULE__, opts, name: via(key))
  end

  defp via(key) do
    {:via, Registry, {AlterneraProxy.Proxy.Streaming.H2AcquireRegistry, key}}
  end

  @impl true
  def init(opts) do
    {timer, gen} = arm_idle_timer(nil, 0)

    state = %{
      key: Keyword.fetch!(opts, :key),
      idle_timer: timer,
      # Generation guard: every arm bumps `idle_gen` and tags the scheduled
      # message with it. A fired-but-superseded `:idle_terminate` (its timer
      # was cancelled but the message already sat in the mailbox when a new
      # acquire arrived) carries a stale gen and is ignored — otherwise it
      # would stop the coordinator with callers queued behind it.
      idle_gen: gen
    }

    {:ok, state}
  end

  ## ── GenServer callbacks ────────────────────────────────────────────────

  @impl true
  def handle_call({:acquire, {tenant_id, host, port, scheme, opts}}, {caller, _tag}, state) do
    # `do_acquire` records the outbound connection from this process, and hands
    # this process's chain to the holder it starts. The coordinator is shared by
    # key, so the chain is the current caller's, not its creator's. `$callers`
    # hand-off for tests: a no-op outside the test build (see
    # `AlterneraProxy.ScopedEnv`).
    AlterneraProxy.ScopedEnv.adopt_callers(AlterneraProxy.ScopedEnv.callers_of(caller))

    {timer, gen} = arm_idle_timer(state.idle_timer, state.idle_gen)
    state = %{state | idle_timer: timer, idle_gen: gen}

    # Defer to H2ConnectionHolder.do_acquire/5 — this is the same logic
    # as `acquire/5` minus the entry-point guard. Inside this GenServer,
    # calls are serialized so we can safely pick_holder + spawn_new
    # without worrying about concurrent racers for the same key.
    result =
      H2ConnectionHolder.do_acquire(
        tenant_id,
        host,
        port,
        scheme,
        opts
      )

    {:reply, result, state}
  end

  @impl true
  def handle_info({:idle_terminate, gen}, %{idle_gen: gen} = state) do
    # The CURRENT idle timer fired (gen matches) — no acquire calls in
    # @idle_terminate_ms. Tear down; a future acquire spawns a fresh
    # coordinator for this key.
    {:stop, :normal, state}
  end

  def handle_info({:idle_terminate, _stale_gen}, state) do
    # A superseded idle timer whose message was already in the mailbox when a
    # newer acquire re-armed. Ignore — stopping here would kill the coordinator
    # while callers behind that acquire are still queued.
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  ## ── helpers ────────────────────────────────────────────────────────────

  defp arm_idle_timer(prev_ref, prev_gen) do
    if is_reference(prev_ref), do: Process.cancel_timer(prev_ref)
    gen = prev_gen + 1
    ref = Process.send_after(self(), {:idle_terminate, gen}, @idle_terminate_ms)
    {ref, gen}
  end
end
