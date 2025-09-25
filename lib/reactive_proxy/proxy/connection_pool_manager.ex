defmodule ReactiveProxy.Proxy.ConnectionPoolManager do
  @moduledoc """
  Manages connection pools for HTTP/1 and HTTP/2 protocols.
  Uses Finch for HTTP/1 pooling and tracks statistics.
  """

  use GenServer
  require Logger

  @ets_table :connection_pool_stats
  @server_name __MODULE__

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @server_name)
  end

  def init(opts) do
    # Create ETS table for pool statistics
    :ets.new(@ets_table, [:set, :public, :named_table, {:write_concurrency, true}])

    state = %{
      pools: %{},
      stats: %{},
      opts: opts
    }

    Logger.info("ConnectionPoolManager started with opts: #{inspect(opts)}")
    {:ok, state}
  end

  def ensure_pool(pool_id, config) do
    GenServer.call(@server_name, {:ensure_pool, pool_id, config})
  end

  def checkout(pool_id, timeout_ms) do
    GenServer.call(@server_name, {:checkout, pool_id, timeout_ms}, timeout_ms + 1000)
  catch
    :exit, {:timeout, _} ->
      {:error, :pool_timeout}
  end

  def checkin(pool_id, conn, conn_state) do
    GenServer.cast(@server_name, {:checkin, pool_id, conn, conn_state})
    :ok
  end

  def get_pool_stats(pool_id) do
    case :ets.lookup(@ets_table, pool_id) do
      [{^pool_id, stats}] -> {:ok, stats}
      [] -> {:error, :not_found}
    end
  end

  def get_all_stats() do
    :ets.tab2list(@ets_table)
    |> Enum.map(fn {_id, stats} -> stats end)
  end

  def close_pool(pool_id) do
    GenServer.call(@server_name, {:close_pool, pool_id})
  end

  def close_all_pools() do
    GenServer.call(@server_name, :close_all_pools)
  end

  def set_pool_size(pool_id, size) do
    GenServer.call(@server_name, {:set_pool_size, pool_id, size})
  end

  def health_check(pool_id) do
    GenServer.call(@server_name, {:health_check, pool_id})
  end

  def get_negotiated_protocol(host, port) do
    pool_id = build_pool_id(:https, host, port)

    case get_pool_stats(pool_id) do
      {:ok, stats} ->
        {:ok, stats.protocol}

      {:error, :not_found} ->
        # Try HTTP as well
        pool_id_http = build_pool_id(:http, host, port)

        case get_pool_stats(pool_id_http) do
          {:ok, stats} -> {:ok, stats.protocol}
          {:error, :not_found} -> :unknown
        end
    end
  end

  # GenServer callbacks

  def handle_call({:ensure_pool, pool_id, config}, _from, state) do
    case Map.get(state.pools, pool_id) do
      nil ->
        # Create new pool - always succeeds with Finch auto-management
        :ok = create_pool(pool_id, config)

        # Initialize statistics
        stats = init_pool_stats(pool_id, config)
        :ets.insert(@ets_table, {pool_id, stats})

        new_state = %{state | pools: Map.put(state.pools, pool_id, config)}
        {:reply, :ok, new_state}

      _existing ->
        # Pool already exists
        {:reply, :ok, state}
    end
  end

  def handle_call({:checkout, pool_id, _timeout_ms}, _from, state) do
    case Map.get(state.pools, pool_id) do
      nil ->
        {:reply, {:error, :pool_not_found}, state}

      _config ->
        # Simulate connection checkout
        # In reality, Finch handles this internally
        conn = make_ref()
        update_pool_stats(pool_id, :checkout)
        {:reply, {:ok, conn}, state}
    end
  end

  def handle_call({:close_pool, pool_id}, _from, state) do
    :ets.delete(@ets_table, pool_id)
    new_pools = Map.delete(state.pools, pool_id)
    new_state = %{state | pools: new_pools}
    {:reply, :ok, new_state}
  end

  def handle_call(:close_all_pools, _from, state) do
    :ets.delete_all_objects(@ets_table)
    new_state = %{state | pools: %{}}
    {:reply, :ok, new_state}
  end

  def handle_call({:set_pool_size, pool_id, size}, _from, state) do
    case Map.get(state.pools, pool_id) do
      nil ->
        {:reply, {:error, :pool_not_found}, state}

      config ->
        new_config = %{config | size: size}
        new_pools = Map.put(state.pools, pool_id, new_config)

        # Update stats
        update_pool_stats_size(pool_id, size)

        {:reply, :ok, %{state | pools: new_pools}}
    end
  end

  def handle_call({:health_check, pool_id}, _from, state) do
    case Map.get(state.pools, pool_id) do
      nil ->
        {:reply, {:error, :pool_not_found}, state}

      _config ->
        # Simulate health check
        # In production, this would attempt a connection
        {:reply, :ok, state}
    end
  end

  def handle_cast({:checkin, pool_id, _conn, conn_state}, state) do
    update_pool_stats(pool_id, {:checkin, conn_state})
    {:noreply, state}
  end

  # Private functions

  defp build_pool_id(scheme, host, port) do
    {scheme, host, port}
  end

  defp create_pool(pool_id, config) do
    # In production, this would configure Finch pools
    # For now, we simulate success
    Logger.debug("Creating pool for #{inspect(pool_id)} with config: #{inspect(config)}")
    :ok
  end

  defp init_pool_stats(pool_id, config) do
    %{
      id: pool_id,
      protocol: config.protocol,
      size: config.size,
      active: 0,
      idle: config.size,
      pending: 0,
      total_requests: 0,
      total_errors: 0,
      avg_response_time_ms: 0.0,
      created_at: DateTime.utc_now(),
      last_used_at: nil
    }
  end

  defp update_pool_stats(pool_id, operation) do
    case :ets.lookup(@ets_table, pool_id) do
      [{^pool_id, stats}] ->
        new_stats = apply_operation(stats, operation)
        :ets.insert(@ets_table, {pool_id, new_stats})

      [] ->
        Logger.warning("No stats found for pool #{inspect(pool_id)}")
    end
  end

  defp update_pool_stats_size(pool_id, size) do
    case :ets.lookup(@ets_table, pool_id) do
      [{^pool_id, stats}] ->
        new_stats = %{stats | size: size}
        :ets.insert(@ets_table, {pool_id, new_stats})

      [] ->
        :ok
    end
  end

  defp apply_operation(stats, :checkout) do
    %{
      stats
      | active: stats.active + 1,
        idle: max(0, stats.idle - 1),
        total_requests: stats.total_requests + 1,
        last_used_at: DateTime.utc_now()
    }
  end

  defp apply_operation(stats, {:checkin, :ok}) do
    %{stats | active: max(0, stats.active - 1), idle: min(stats.size, stats.idle + 1)}
  end

  defp apply_operation(stats, {:checkin, :error}) do
    %{
      stats
      | active: max(0, stats.active - 1),
        idle: min(stats.size, stats.idle + 1),
        total_errors: stats.total_errors + 1
    }
  end
end
