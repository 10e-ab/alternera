defmodule ReactiveProxy.Proxy.Http1PoolManager do
  @moduledoc """
  Manages per-tenant HTTP/1 connection pools using Finch.

  Each tenant gets their own Finch instance with isolated connection pools,
  ensuring complete tenant separation as required by:
  - FR-026: Connection pools isolated per {tenant, host, port} tuple
  - FR-027: No connection sharing between tenants
  """

  use GenServer
  require Logger

  @registry ReactiveProxy.Http1PoolRegistry
  @supervisor ReactiveProxy.Http1PoolSupervisor
  # Connections per pool
  @default_pool_size 25
  # Number of pools (partitions) for better concurrency
  @default_pool_count 4

  defmodule State do
    @moduledoc false
    defstruct pools: %{}, pool_configs: %{}
  end

  # Module attribute to track if we've already created the pool
  # This is a simple cache to avoid GenServer calls
  @finch_registry :http1_finch_registry

  # Client API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Gets or creates a Finch pool for the given tenant.
  Returns the Finch instance name for making requests.
  """
  def get_pool(tenant_id, opts \\ []) do
    GenServer.call(__MODULE__, {:get_pool, tenant_id, opts})
  end

  @doc """
  Makes an HTTP/1 request using the tenant's isolated connection pool.
  """
  def request(tenant_id, method, url, headers, body, opts \\ []) do
    # Check ETS cache first to avoid GenServer bottleneck
    case :ets.lookup(@finch_registry, tenant_id) do
      [{^tenant_id, finch_name}] ->
        # Found in cache, use directly
        Logger.debug(
          "HTTP/1 Pool Manager: Using cached pool #{inspect(finch_name)} for tenant #{tenant_id}"
        )

        make_finch_request(finch_name, method, url, headers, body, opts)

      [] ->
        # Not in cache, need to get/create via GenServer
        Logger.debug("HTTP/1 Pool Manager: No cached pool for tenant #{tenant_id}, creating...")

        case get_pool(tenant_id, opts) do
          {:ok, finch_name} ->
            # Cache it for next time
            :ets.insert(@finch_registry, {tenant_id, finch_name})
            Logger.debug("HTTP/1 Pool Manager: Created and cached pool #{inspect(finch_name)}")
            make_finch_request(finch_name, method, url, headers, body, opts)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp make_finch_request(finch_name, method, url, headers, body, opts) do
    start_time = System.monotonic_time(:millisecond)
    Logger.debug("HTTP/1 Pool Manager: Starting request to #{url}")

    finch_method = method |> to_string() |> String.upcase()
    request = Finch.build(finch_method, url, headers, body)

    finch_opts = [
      receive_timeout: Keyword.get(opts, :timeout, 30_000),
      # Connection checkout timeout
      pool_timeout: Keyword.get(opts, :pool_timeout, 5_000)
    ]

    Logger.debug("HTTP/1 Pool Manager: Calling Finch.request with #{inspect(finch_name)}")
    result = Finch.request(request, finch_name, finch_opts)

    end_time = System.monotonic_time(:millisecond)
    duration = end_time - start_time

    case result do
      {:ok, response} ->
        Logger.info("HTTP/1 Pool Manager: Request completed in #{duration}ms")
        {:ok, build_response(response)}

      {:error, reason} ->
        Logger.warning("HTTP/1 request failed after #{duration}ms: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Removes a tenant's Finch pool (useful for cleanup).
  """
  def remove_pool(tenant_id) do
    GenServer.call(__MODULE__, {:remove_pool, tenant_id})
  end

  @doc """
  Lists all active tenant pools.
  """
  def list_pools do
    GenServer.call(__MODULE__, :list_pools)
  end

  # GenServer callbacks

  def init(_opts) do
    # Create ETS table for caching pool names
    :ets.new(@finch_registry, [:set, :public, :named_table, {:read_concurrency, true}])

    # Create a registry for tracking Finch instances
    Registry.start_link(keys: :unique, name: @registry)

    # Create a supervisor for Finch instances
    children = []
    Supervisor.start_link(children, strategy: :one_for_one, name: @supervisor)

    Logger.info("HTTP/1 Pool Manager started with per-tenant isolation")
    {:ok, %State{}}
  end

  def handle_call({:get_pool, tenant_id, opts}, _from, state) do
    case Map.get(state.pools, tenant_id) do
      nil ->
        # Create new Finch instance for this tenant
        case create_finch_for_tenant(tenant_id, opts) do
          {:ok, finch_name} ->
            new_state = %{state | pools: Map.put(state.pools, tenant_id, finch_name)}
            {:reply, {:ok, finch_name}, new_state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      finch_name ->
        # Pool already exists
        {:reply, {:ok, finch_name}, state}
    end
  end

  def handle_call({:remove_pool, tenant_id}, _from, state) do
    case Map.get(state.pools, tenant_id) do
      nil ->
        {:reply, :ok, state}

      finch_name ->
        # Stop the Finch instance
        case Registry.lookup(@registry, finch_name) do
          [{pid, _}] ->
            Supervisor.terminate_child(@supervisor, pid)
            Supervisor.delete_child(@supervisor, pid)

          _ ->
            :ok
        end

        new_pools = Map.delete(state.pools, tenant_id)
        new_state = %{state | pools: new_pools}

        Logger.info("Removed HTTP/1 pool for tenant: #{tenant_id}")
        {:reply, :ok, new_state}
    end
  end

  def handle_call(:list_pools, _from, state) do
    pools =
      Enum.map(state.pools, fn {tenant_id, finch_name} ->
        %{tenant_id: tenant_id, finch_name: finch_name}
      end)

    {:reply, pools, state}
  end

  # Private functions

  defp create_finch_for_tenant(tenant_id, opts) do
    finch_name = finch_name_for_tenant(tenant_id)

    # Configure pool based on opts or defaults
    pool_size = Keyword.get(opts, :pool_size, @default_pool_size)
    pool_count = Keyword.get(opts, :pool_count, @default_pool_count)

    # Use :default for dynamic per-host pooling
    # Finch will automatically create pools per {scheme, host, port} tuple
    default_pool_config = [
      size: pool_size,
      count: pool_count,
      conn_opts: [
        transport_opts: [
          verify: :verify_none
        ]
      ]
    ]

    # Child spec for the new Finch instance
    # Using :default means Finch creates pools dynamically per host
    child_spec = %{
      id: finch_name,
      start:
        {Finch, :start_link, [[name: finch_name, pools: %{:default => default_pool_config}]]},
      restart: :permanent
    }

    case Supervisor.start_child(@supervisor, child_spec) do
      {:ok, _pid} ->
        Logger.info("Created HTTP/1 pool for tenant: #{tenant_id} with name: #{finch_name}")
        {:ok, finch_name}

      {:error, {:already_started, _pid}} ->
        # Pool already exists
        {:ok, finch_name}

      {:error, reason} ->
        Logger.error("Failed to create HTTP/1 pool for tenant #{tenant_id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp finch_name_for_tenant(tenant_id) do
    # Generate a unique Finch instance name for this tenant
    :"ReactiveProxy.Finch.#{tenant_id}"
  end

  defp build_response(%Finch.Response{status: status, headers: headers, body: body}) do
    %{
      status: status,
      headers: headers,
      body: body,
      protocol: "HTTP/1.1",
      negotiated: false,
      alpn_protocol: "http/1.1",
      multiplexed: false,
      # Finch handles connection pooling
      connection_reused: true
    }
  end
end
