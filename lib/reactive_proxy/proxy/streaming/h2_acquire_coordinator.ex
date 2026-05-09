defmodule ReactiveProxy.Proxy.Streaming.H2AcquireCoordinator do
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

  @idle_terminate_ms 5_000

  @type acquire_args ::
          {tenant_id :: binary() | nil, host :: binary(), port :: pos_integer(),
           scheme :: :http | :https, opts :: keyword()}

  ## ── public API ─────────────────────────────────────────────────────────

  @doc """
  Acquire a holder for `(tenant_id, host, port, scheme)`. Concurrent
  callers with the same key share one connect+handshake.

  Returns `{:ok, holder_pid}` on success, `{:error, reason}` on
  connect/handshake failure (each waiter sees the same error so they
  can decide independently — e.g. RST the inbound stream).
  """
  @spec acquire(binary() | nil, binary(), pos_integer(), :http | :https, keyword()) ::
          {:ok, pid()} | {:error, term()}
  def acquire(tenant_id, host, port, scheme, opts) do
    key = {tenant_id, host, port, scheme}
    args = {tenant_id, host, port, scheme, opts}

    case ensure_coordinator(key) do
      {:ok, pid} ->
        try do
          GenServer.call(pid, {:acquire, args}, acquire_timeout(opts))
        catch
          :exit, {:noproc, _} ->
            # Coordinator died after we looked it up; retry once.
            case ensure_coordinator(key) do
              {:ok, pid2} -> GenServer.call(pid2, {:acquire, args}, acquire_timeout(opts))
              err -> err
            end

          :exit, {:timeout, _} ->
            {:error, :acquire_timeout}
        end

      {:error, _} = err ->
        err
    end
  end

  defp acquire_timeout(opts) do
    Keyword.get(opts, :connect_timeout_ms, 10_000) +
      Keyword.get(opts, :handshake_timeout_ms, 5_000) + 5_000
  end

  defp ensure_coordinator(key) do
    case Registry.lookup(ReactiveProxy.Proxy.Streaming.H2AcquireRegistry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        ReactiveProxy.Proxy.Streaming.H2AcquireSupervisor.start_coordinator(key)
    end
  end

  ## ── start_link / init ──────────────────────────────────────────────────

  def start_link(opts) do
    key = Keyword.fetch!(opts, :key)
    GenServer.start_link(__MODULE__, opts, name: via(key))
  end

  defp via(key) do
    {:via, Registry, {ReactiveProxy.Proxy.Streaming.H2AcquireRegistry, key}}
  end

  @impl true
  def init(opts) do
    state = %{
      key: Keyword.fetch!(opts, :key),
      idle_timer: arm_idle_timer(nil)
    }

    {:ok, state}
  end

  ## ── GenServer callbacks ────────────────────────────────────────────────

  @impl true
  def handle_call({:acquire, {tenant_id, host, port, scheme, opts}}, _from, state) do
    state = %{state | idle_timer: arm_idle_timer(state.idle_timer)}

    # Defer to H2ConnectionHolder.do_acquire/5 — this is the same logic
    # as `acquire/5` minus the entry-point guard. Inside this GenServer,
    # calls are serialized so we can safely pick_holder + spawn_new
    # without worrying about concurrent racers for the same key.
    result =
      ReactiveProxy.Proxy.Streaming.H2ConnectionHolder.do_acquire(
        tenant_id,
        host,
        port,
        scheme,
        opts
      )

    {:reply, result, state}
  end

  @impl true
  def handle_info(:idle_terminate, state) do
    # No acquire calls in @idle_terminate_ms; tear down. Future calls
    # for this key will spawn a fresh coordinator.
    {:stop, :normal, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  ## ── helpers ────────────────────────────────────────────────────────────

  defp arm_idle_timer(nil) do
    Process.send_after(self(), :idle_terminate, @idle_terminate_ms)
  end

  defp arm_idle_timer(ref) do
    _ = Process.cancel_timer(ref)
    Process.send_after(self(), :idle_terminate, @idle_terminate_ms)
  end
end
