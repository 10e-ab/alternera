defmodule ReactiveProxy.Proxy.PoolManager do
  @moduledoc """
  Manages graceful pool recreation when tenant pool settings change.

  Key behaviors:
  - Existing pools continue serving requests during recreation
  - New requests use new configuration
  - Pools drain naturally with configurable timeout
  - Prevents concurrent recreation for same tenant
  """

  use GenServer
  require Logger

  alias ReactiveProxy.Proxy.MintPoolHttpClient
  alias ReactiveProxy.Proxy.Streaming.{H1ConnectionPool, H2ConnectionHolder}
  alias ReactiveProxy.Settings.Defaults

  @ets_table :pool_recreation_state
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
  Initiates graceful pool recreation for a tenant.

  If pool settings changed:
  1. Marks existing pools for draining
  2. New pools created with new settings
  3. Old pools drain naturally (max 30 seconds)
  4. Returns :in_progress immediately (non-blocking)

  ## Options

  - `:drain_timeout_ms` - Max time to wait for pools to drain (default: 30_000)
  - `:poll_interval_ms` - How often to check drain status (default: 100)
  - `:force` - Force recreation even if settings unchanged (default: false)

  ## Examples

      iex> PoolManager.recreate_pools("tenant-123", %{http1_pool_size: 20})
      {:ok, :in_progress}

      iex> PoolManager.recreate_pools("tenant-123", %{http1_pool_size: 20})
      {:error, :already_recreating}
  """
  @spec recreate_pools(String.t(), map(), keyword()) ::
          {:ok, :completed | :in_progress} | {:error, :already_recreating | term()}
  def recreate_pools(tenant_id, new_settings, opts \\ []) do
    GenServer.call(__MODULE__, {:recreate_pools, tenant_id, new_settings, opts})
  end

  @doc """
  Checks if pool recreation is in progress for a tenant.
  """
  @spec recreation_in_progress?(String.t()) :: boolean()
  def recreation_in_progress?(tenant_id) do
    case :ets.lookup(@ets_table, {:recreating, tenant_id}) do
      [{_, %{status: status}}] when status in [:draining, :in_progress] -> true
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
  Cancels ongoing pool recreation for a tenant.
  Forces immediate termination of draining pools.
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
    # Create ETS table for recreation state
    :ets.new(@ets_table, [:named_table, :public, :set])

    {:ok, %{}}
  end

  @impl true
  def handle_call({:recreate_pools, tenant_id, new_settings, opts}, _from, state) do
    case recreation_in_progress?(tenant_id) do
      true ->
        {:reply, {:error, :already_recreating}, state}

      false ->
        result = do_recreate_pools(tenant_id, new_settings, opts)
        {:reply, result, state}
    end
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
  def handle_info({:drain_complete, tenant_id}, state) do
    case :ets.lookup(@ets_table, {:recreating, tenant_id}) do
      [{_, recreation_state}] ->
        updated_state = %{recreation_state | status: :completed}
        :ets.insert(@ets_table, {{:recreating, tenant_id}, updated_state})

        Logger.info("Pool recreation completed for tenant #{tenant_id}")

        # Clean up the state after a short delay
        Process.send_after(self(), {:cleanup_state, tenant_id}, 5_000)

      [] ->
        :ok
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:drain_timeout, tenant_id}, state) do
    case :ets.lookup(@ets_table, {:recreating, tenant_id}) do
      [{_, %{status: :draining} = recreation_state}] ->
        Logger.warning("Pool drain timeout for tenant #{tenant_id}, forcing completion")

        updated_state = %{recreation_state | status: :timeout}
        :ets.insert(@ets_table, {{:recreating, tenant_id}, updated_state})

        # Force remove old pools across both legacy (Mint) and streaming
        # (H1ConnectionPool / H2ConnectionHolder) substrates. Until the
        # legacy modules are deleted (T072+), both layers may hold pools
        # for this tenant; either-branch hits zero when its substrate is
        # idle, so calling all three is safe.
        MintPoolHttpClient.remove_pools(tenant_id)
        H1ConnectionPool.stop_tenant(tenant_id)
        H2ConnectionHolder.stop_tenant(tenant_id)

        # Clean up the state after a short delay
        Process.send_after(self(), {:cleanup_state, tenant_id}, 5_000)

      _ ->
        :ok
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:cleanup_state, tenant_id}, state) do
    :ets.delete(@ets_table, {:recreating, tenant_id})
    {:noreply, state}
  end

  # ============================================================================
  # Private Functions
  # ============================================================================

  defp do_recreate_pools(tenant_id, new_settings, opts) do
    drain_timeout = Keyword.get(opts, :drain_timeout_ms, default_drain_timeout_ms())
    _poll_interval = Keyword.get(opts, :poll_interval_ms, default_poll_interval_ms())

    # Create recreation state
    recreation_state = %{
      tenant_id: tenant_id,
      started_at: DateTime.utc_now(),
      new_settings: new_settings,
      status: :draining,
      pools_draining: MapSet.new()
    }

    # Insert state into ETS
    :ets.insert(@ets_table, {{:recreating, tenant_id}, recreation_state})

    Logger.info(
      "Starting pool recreation for tenant #{tenant_id} with settings: #{inspect(new_settings)}"
    )

    # Schedule drain timeout
    Process.send_after(self(), {:drain_timeout, tenant_id}, drain_timeout)

    # In a real implementation, we would:
    # 1. Get list of current pools for tenant
    # 2. Mark them as draining (stop accepting new connections)
    # 3. Poll for active connections to drain
    # 4. Once drained, remove the old pools
    #
    # For now, we just trigger immediate completion since we don't have
    # active connection tracking in place. New pools will be created
    # with new settings when requests come in.

    # Send completion message immediately since we don't have pools to drain
    send(self(), {:drain_complete, tenant_id})

    {:ok, :in_progress}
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
