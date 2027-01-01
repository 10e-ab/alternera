defmodule Alternera.Proxy.PoolManager do
  @moduledoc """
  Graceful pool recreation when a tenant's pool settings change.

  Every H1 pool and H2 holder is registered under a key whose last element
  is the tenant's **pool generation**, an integer this process keeps in a
  public ETS table (`generation/1`). `recreate_pools/3` bumps the
  generation, so the next acquisition for any key misses the registry and
  spawns a fresh pool or holder that reads the tenant's current settings.
  Nothing ever picks a pool from an older generation again.

  The pools of the previous generations are then drained rather than
  killed:

    * an H1 pool is terminated as soon as it has no caller in flight
      (`H1PoolSweeper.idle?/1` — a queued checkout counts as in flight);
    * an H2 holder is asked to close when its last stream ends
      (`H2ConnectionHolder.close_when_idle/1`), which sends the upstream a
      `GOAWAY(NO_ERROR)`.

  The manager polls every `:poll_interval_ms` until every old pool is
  gone, and after `:drain_timeout_ms` terminates whatever is still busy:
  the streams in flight on a holder fail, an HTTP/1.1 request in flight
  keeps its connection and finishes. Both defaults come from the
  `:pool_internals` config (`drain_timeout_ms`, 30 s; `drain_poll_interval_ms`,
  100 ms). Only one recreation runs per tenant at a time.

  "Force Apply Pools" on the tenant page is the ungraceful sibling: it
  calls `H1ConnectionPool.stop_tenant/1` and `H2ConnectionHolder.stop_tenant/1`
  directly, across every generation.

  ## Retiring pools for a trust change

  A pooled connection was verified under the rules in force when it was
  dialled. `retire_pools/2` is the recreation for a change of those rules:
  the settings cache calls it when a tenant's `ssl_verification_mode` or
  `ssl_skip_verification_hostnames` changes, and
  `Alternera.SSL.Notifiers.RetireUpstreamPools` calls
  `retire_pools_everywhere/2` when an upstream CA is deleted. Unlike
  `recreate_pools/3` it is never refused: while a drain is running it bumps
  the generation again and the running drain takes in the pools of the
  generation just retired. `retire_pools_everywhere/2` also announces the
  retirement on `pubsub_topic/0`, tagged with the origin node, which every
  other node's manager acts on; a deleted CA reaches the other nodes no
  other way.
  """

  use GenServer
  require Logger

  alias Alternera.Proxy.Streaming.{H1ConnectionPool, H1PoolSweeper, H2ConnectionHolder}
  alias Alternera.Settings.Defaults

  @ets_table :pool_recreation_state
  @pubsub_topic "pool_manager:retire"
  @cleanup_delay_ms 5_000

  defp default_drain_timeout_ms,
    do: Defaults.pool_internal(:drain_timeout_ms, 30_000)

  defp default_poll_interval_ms,
    do: Defaults.pool_internal(:drain_poll_interval_ms, 100)

  # ============================================================================
  # Client API
  # ============================================================================

  @doc """
  Starts the PoolManager GenServer.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  The tenant's current pool generation — the last element of every H1 pool
  and H2 holder registry key. `0` until the first recreation, and `0` when
  the manager (and so its table) is not running. Pools dialled without a
  tenant (`nil`) have a generation too, bumped only by `retire_all_pools/1`.
  """
  @spec generation(binary() | nil) :: non_neg_integer()
  def generation(tenant_id) do
    case :ets.whereis(@ets_table) do
      :undefined ->
        0

      _ ->
        case :ets.lookup(@ets_table, {:generation, tenant_id}) do
          [{_, n}] -> n
          [] -> 0
        end
    end
  end

  @doc """
  Retires the tenant's current pools and holders and drains them.

  Bumps the tenant's pool generation, so every acquisition from now on
  creates pools under the tenant's current settings, then drains the pools
  of the previous generations as described in the moduledoc.

  Returns `{:ok, :completed}` when the tenant had no pools to drain,
  `{:ok, :in_progress}` when a drain was started (follow it with
  `await_recreation/2`), and `{:error, :already_recreating}` while an
  earlier drain for the tenant is still running.

  ## Options

  - `:drain_timeout_ms` — after this, still-busy pools are terminated
    (default: `pool_internals.drain_timeout_ms`, 30 s)
  - `:poll_interval_ms` — how often idle pools are collected
    (default: `pool_internals.drain_poll_interval_ms`, 100 ms)
  - `:force` — accepted for compatibility; a recreation always bumps the
    generation, so the option changes nothing
  """
  @spec recreate_pools(String.t(), map(), keyword()) ::
          {:ok, :completed | :in_progress} | {:error, :already_recreating | term()}
  def recreate_pools(tenant_id, new_settings, opts \\ []) do
    GenServer.call(__MODULE__, {:recreate_pools, tenant_id, new_settings, opts})
  end

  @doc """
  Retires the tenant's pools and holders because the rules their
  connections were dialled under changed (see "Retiring pools for a trust
  change" in the module documentation). `reason` is logged.

  Returns `{:ok, :completed}` when nothing was left to drain and
  `{:ok, :in_progress}` when a drain is running, started here or earlier.
  """
  @spec retire_pools(String.t(), atom()) :: {:ok, :completed | :in_progress}
  def retire_pools(tenant_id, reason) when is_binary(tenant_id) and is_atom(reason) do
    GenServer.call(__MODULE__, {:retire_pools, tenant_id, reason})
  end

  @doc """
  `retire_pools/2` on this node and, through `pubsub_topic/0`, on every
  other node of the cluster. For a change the other nodes learn of no other
  way.
  """
  @spec retire_pools_everywhere(String.t(), atom()) :: {:ok, :completed | :in_progress}
  def retire_pools_everywhere(tenant_id, reason) when is_binary(tenant_id) and is_atom(reason) do
    result = retire_pools(tenant_id, reason)

    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           @pubsub_topic,
           {:retire_pools, tenant_id, reason, node()}
         ) do
      :ok ->
        :ok

      {:error, broadcast_error} ->
        Logger.error(
          "Failed to announce pool retirement (#{reason}) for tenant #{tenant_id}: " <>
            inspect(broadcast_error)
        )
    end

    result
  end

  @doc """
  `retire_pools/2` on this node for every tenant that has an H1 pool or an
  H2 holder here, and for the pools dialled without a tenant: for a change
  of the installation's upstream trust (`Alternera.SSL.TrustStore`),
  which every node learns of and acts on itself.
  """
  @spec retire_all_pools(atom()) :: :ok
  def retire_all_pools(reason) when is_atom(reason) do
    (H1ConnectionPool.pooled_tenant_ids() ++ H2ConnectionHolder.pooled_tenant_ids())
    |> Enum.uniq()
    |> Enum.each(&retire_pools(&1, reason))

    # The no-tenant pools answer to the installation's trust alone, so only
    # this function retires them; `retire_pools/2` stays per tenant.
    _ = GenServer.call(__MODULE__, {:retire_pools, nil, reason})
    :ok
  end

  @doc "The PubSub topic `retire_pools_everywhere/2` announces on."
  @spec pubsub_topic() :: String.t()
  def pubsub_topic, do: @pubsub_topic

  @doc """
  Checks if pool recreation is in progress for a tenant.
  """
  @spec recreation_in_progress?(String.t()) :: boolean()
  def recreation_in_progress?(tenant_id) do
    case :ets.lookup(@ets_table, {:recreating, tenant_id}) do
      [{_, %{status: :draining}}] -> true
      _ -> false
    end
  end

  @doc """
  Returns current recreation state for a tenant, if any.
  """
  @spec get_recreation_state(String.t()) :: map() | nil
  def get_recreation_state(tenant_id) do
    case :ets.lookup(@ets_table, {:recreating, tenant_id}) do
      [{_, state}] -> state
      [] -> nil
    end
  end

  @doc """
  Stops following an ongoing recreation. The generation stays bumped, so
  new requests keep using new pools; the old pools are left to the idle
  sweeper and the holders' idle timers instead of being polled.
  """
  @spec cancel_recreation(String.t()) :: :ok | {:error, :not_recreating}
  def cancel_recreation(tenant_id) do
    GenServer.call(__MODULE__, {:cancel_recreation, tenant_id})
  end

  @doc """
  Waits for pool recreation to complete.
  Blocks until recreation finishes or timeout.

  ## Options

  - `:timeout` - Max time to wait (default: 35_000)
  """
  @spec await_recreation(String.t(), keyword()) ::
          {:ok, :completed | :timeout} | {:error, :not_recreating | :wait_timeout}
  def await_recreation(tenant_id, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 35_000)
    deadline = System.monotonic_time(:millisecond) + timeout

    await_loop(tenant_id, deadline)
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(_opts) do
    # Recreation state and per-tenant generations. Public so the acquire
    # paths read the generation without a call.
    :ets.new(@ets_table, [:named_table, :public, :set, read_concurrency: true])

    # Other nodes' `retire_pools_everywhere/2`. PubSub is started by the
    # application supervisor ahead of `Proxy.Supervisor`.
    :ok = Phoenix.PubSub.subscribe(Alternera.PubSub, @pubsub_topic)

    {:ok, %{}}
  end

  @impl true
  def handle_call({:recreate_pools, tenant_id, new_settings, opts}, _from, state) do
    if recreation_in_progress?(tenant_id) do
      {:reply, {:error, :already_recreating}, state}
    else
      {:reply, start_recreation(tenant_id, new_settings, opts), state}
    end
  end

  @impl true
  def handle_call({:retire_pools, tenant_id, reason}, _from, state) do
    {:reply, retire(tenant_id, reason), state}
  end

  @impl true
  def handle_call({:cancel_recreation, tenant_id}, _from, state) do
    case :ets.lookup(@ets_table, {:recreating, tenant_id}) do
      [{_, _}] ->
        :ets.delete(@ets_table, {:recreating, tenant_id})
        Logger.info("Cancelled pool recreation for tenant #{tenant_id}")
        {:reply, :ok, state}

      [] ->
        {:reply, {:error, :not_recreating}, state}
    end
  end

  @impl true
  def handle_info({:drain_tick, tenant_id}, state) do
    case :ets.lookup(@ets_table, {:recreating, tenant_id}) do
      [{_, %{status: :draining} = recreation}] ->
        remaining = collect_idle(tenant_id, recreation.generation)

        if remaining == [] do
          complete(tenant_id, recreation)
        else
          :ets.insert(
            @ets_table,
            {{:recreating, tenant_id}, %{recreation | pools_draining: remaining}}
          )

          Process.send_after(self(), {:drain_tick, tenant_id}, recreation.poll_interval_ms)
        end

      _ ->
        # Completed, timed out or cancelled — the tick is stale.
        :ok
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:drain_timeout, tenant_id}, state) do
    case :ets.lookup(@ets_table, {:recreating, tenant_id}) do
      [{_, %{status: :draining} = recreation}] ->
        stale = stale_pids(tenant_id, recreation.generation)

        Logger.warning(
          "Pool drain timeout for tenant #{tenant_id}: terminating #{length(stale)} " <>
            "pool(s) still busy after #{recreation.drain_timeout_ms}ms"
        )

        Enum.each(stale, &terminate_stale/1)

        :ets.insert(
          @ets_table,
          {{:recreating, tenant_id}, %{recreation | status: :timeout, pools_draining: []}}
        )

        Process.send_after(self(), {:cleanup_state, tenant_id}, @cleanup_delay_ms)

      _ ->
        :ok
    end

    {:noreply, state}
  end

  # `retire_pools_everywhere/2` on another node. The origin node has
  # already retired its own.
  @impl true
  def handle_info({:retire_pools, _tenant_id, _reason, origin}, state) when origin == node() do
    {:noreply, state}
  end

  def handle_info({:retire_pools, tenant_id, reason, _origin}, state) do
    retire(tenant_id, reason)
    {:noreply, state}
  end

  @impl true
  def handle_info({:cleanup_state, tenant_id}, state) do
    case :ets.lookup(@ets_table, {:recreating, tenant_id}) do
      # A recreation started after this one finished must not lose its row.
      [{_, %{status: :draining}}] -> :ok
      _ -> :ets.delete(@ets_table, {:recreating, tenant_id})
    end

    {:noreply, state}
  end

  # A message this code does not know, from a node on newer code during a
  # rolling deploy (`multi-instance.adoc`, Rolling deploys). A crash here
  # would lose what the sender broadcast next.
  def handle_info(message, state) do
    Logger.warning(
      "PoolManager ignored an unknown message: #{inspect(message, limit: 5, printable_limit: 200)}"
    )

    {:noreply, state}
  end

  # ============================================================================
  # Private Functions
  # ============================================================================

  defp start_recreation(tenant_id, new_settings, opts) do
    drain_timeout_ms = Keyword.get(opts, :drain_timeout_ms, default_drain_timeout_ms())
    poll_interval_ms = Keyword.get(opts, :poll_interval_ms, default_poll_interval_ms())

    generation = bump_generation(tenant_id)

    Logger.info(
      "Starting pool recreation for tenant #{tenant_id} (generation #{generation}) " <>
        "with settings: #{inspect(new_settings)}"
    )

    recreation = %{
      tenant_id: tenant_id,
      generation: generation,
      started_at: DateTime.utc_now(),
      new_settings: new_settings,
      drain_timeout_ms: drain_timeout_ms,
      poll_interval_ms: poll_interval_ms,
      status: :draining,
      pools_draining: []
    }

    # First pass now: idle pools go immediately, busy ones are polled.
    case collect_idle(tenant_id, generation) do
      [] ->
        complete(tenant_id, recreation)
        {:ok, :completed}

      remaining ->
        :ets.insert(
          @ets_table,
          {{:recreating, tenant_id}, %{recreation | pools_draining: remaining}}
        )

        Process.send_after(self(), {:drain_tick, tenant_id}, poll_interval_ms)
        Process.send_after(self(), {:drain_timeout, tenant_id}, drain_timeout_ms)
        {:ok, :in_progress}
    end
  end

  # A trust change must not wait for a drain to finish: while one runs, the
  # generation is bumped again and the running drain is moved up to it, so
  # its next pass also collects the pools of the generation just retired.
  # The drain keeps its first deadline.
  defp retire(tenant_id, reason) do
    case :ets.lookup(@ets_table, {:recreating, tenant_id}) do
      [{_, %{status: :draining} = recreation}] ->
        generation = bump_generation(tenant_id)

        Logger.info(
          "Retiring pools for tenant #{tenant_id} (#{reason}, generation #{generation}) " <>
            "inside the drain already running"
        )

        :ets.insert(
          @ets_table,
          {{:recreating, tenant_id}, %{recreation | generation: generation}}
        )

        {:ok, :in_progress}

      _ ->
        start_recreation(tenant_id, %{reason: reason}, [])
    end
  end

  defp bump_generation(tenant_id) do
    :ets.update_counter(
      @ets_table,
      {:generation, tenant_id},
      {2, 1},
      {{:generation, tenant_id}, 0}
    )
  end

  # One drain pass. Terminates every stale H1 pool with no caller in flight,
  # asks every stale holder to close once its streams are done, and returns
  # the stale pids still alive afterwards. Re-selects from the registries
  # each pass so a pool that registered under the old generation between
  # the bump and the first pass is caught by the next one.
  defp collect_idle(tenant_id, generation) do
    tenant_id
    |> H1ConnectionPool.stale_pool_pids(generation)
    |> Enum.each(fn pid ->
      if H1PoolSweeper.idle?(pid), do: H1ConnectionPool.terminate_pool(pid)
    end)

    tenant_id
    |> H2ConnectionHolder.stale_holder_pids(generation)
    |> Enum.each(&H2ConnectionHolder.close_when_idle/1)

    Enum.filter(stale_pids(tenant_id, generation), &Process.alive?/1)
  end

  defp stale_pids(tenant_id, generation) do
    H1ConnectionPool.stale_pool_pids(tenant_id, generation) ++
      H2ConnectionHolder.stale_holder_pids(tenant_id, generation)
  end

  # Drain timeout: the pid is either a NimblePool (H1) or a holder (H2);
  # both terminate functions ignore a pid that is not theirs.
  defp terminate_stale(pid) do
    H1ConnectionPool.terminate_pool(pid)
    H2ConnectionHolder.terminate_holder(pid)
  end

  defp complete(tenant_id, recreation) do
    :ets.insert(
      @ets_table,
      {{:recreating, tenant_id}, %{recreation | status: :completed, pools_draining: []}}
    )

    Logger.info("Pool recreation completed for tenant #{tenant_id}")
    Process.send_after(self(), {:cleanup_state, tenant_id}, @cleanup_delay_ms)
  end

  defp await_loop(tenant_id, deadline) do
    now = System.monotonic_time(:millisecond)

    if now >= deadline do
      {:error, :wait_timeout}
    else
      case get_recreation_state(tenant_id) do
        nil ->
          {:error, :not_recreating}

        %{status: :completed} ->
          {:ok, :completed}

        %{status: :timeout} ->
          {:ok, :timeout}

        %{status: _} ->
          # Still in progress, wait and retry
          Process.sleep(100)
          await_loop(tenant_id, deadline)
      end
    end
  end
end
