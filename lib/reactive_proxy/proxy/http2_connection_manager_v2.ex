defmodule ReactiveProxy.Proxy.Http2ConnectionManagerV2 do
  @moduledoc """
  Manages HTTP/2 connection workers with per-tenant isolation.
  Each connection is managed by a dedicated worker process.
  """

  use GenServer
  require Logger

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Makes a request through a managed HTTP/2 connection.
  Creates or reuses a connection worker for the given {tenant, host, port}.
  """
  def request(tenant_id, scheme, host, port, method, path, headers, body, opts \\ []) do
    key = {tenant_id, scheme, host, port}

    case get_or_create_worker(key, opts) do
      {:ok, worker_pid} ->
        # Make the request through the worker
        ReactiveProxy.Proxy.Http2ConnectionWorker.request(
          worker_pid,
          method,
          path,
          headers,
          body,
          opts
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Gets connection statistics.
  """
  def get_stats() do
    GenServer.call(__MODULE__, :get_stats)
  end

  # GenServer callbacks

  def init(_opts) do
    # Track workers by connection key
    state = %{
      workers: %{},
      stats: %{
        connections_created: 0,
        connections_reused: 0,
        connections_failed: 0
      }
    }

    {:ok, state}
  end

  def handle_call({:get_or_create_worker, key, conn_opts}, _from, state) do
    {tenant_id, scheme, host, port} = key

    case Map.get(state.workers, key) do
      nil ->
        # No worker exists, create one
        case start_worker(tenant_id, scheme, host, port, conn_opts) do
          {:ok, worker_pid} ->
            # Monitor the worker
            Process.monitor(worker_pid)

            # Store worker reference
            state = put_in(state, [:workers, key], worker_pid)
            state = update_in(state, [:stats, :connections_created], &(&1 + 1))

            Logger.debug(
              "Created new HTTP/2 worker for tenant=#{tenant_id} to #{scheme}://#{host}:#{port}"
            )

            {:reply, {:ok, worker_pid}, state}

          {:error, reason} ->
            state = update_in(state, [:stats, :connections_failed], &(&1 + 1))
            {:reply, {:error, reason}, state}
        end

      worker_pid ->
        # Worker exists, check if it's alive
        if Process.alive?(worker_pid) &&
             ReactiveProxy.Proxy.Http2ConnectionWorker.alive?(worker_pid) do
          state = update_in(state, [:stats, :connections_reused], &(&1 + 1))

          Logger.debug(
            "Reusing HTTP/2 worker for tenant=#{tenant_id} to #{scheme}://#{host}:#{port}"
          )

          {:reply, {:ok, worker_pid}, state}
        else
          # Worker is dead, remove it and create a new one
          state = %{state | workers: Map.delete(state.workers, key)}

          case start_worker(tenant_id, scheme, host, port, conn_opts) do
            {:ok, new_worker_pid} ->
              Process.monitor(new_worker_pid)
              state = put_in(state, [:workers, key], new_worker_pid)
              state = update_in(state, [:stats, :connections_created], &(&1 + 1))

              Logger.debug("Replaced dead HTTP/2 worker for tenant=#{tenant_id}")
              {:reply, {:ok, new_worker_pid}, state}

            {:error, reason} ->
              state = update_in(state, [:stats, :connections_failed], &(&1 + 1))
              {:reply, {:error, reason}, state}
          end
        end
    end
  end

  def handle_call(:get_stats, _from, state) do
    worker_stats =
      state.workers
      |> Enum.map(fn {{tenant_id, scheme, host, port}, worker_pid} ->
        %{
          tenant_id: tenant_id,
          host: "#{scheme}://#{host}:#{port}",
          alive: Process.alive?(worker_pid)
        }
      end)

    stats = Map.put(state.stats, :workers, worker_stats)
    {:reply, stats, state}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    # Remove the dead worker from our tracking
    state = %{
      state
      | workers:
          state.workers
          |> Enum.reject(fn {_key, worker_pid} -> worker_pid == pid end)
          |> Enum.into(%{})
    }

    {:noreply, state}
  end

  # Private functions

  defp get_or_create_worker(key, opts) do
    GenServer.call(__MODULE__, {:get_or_create_worker, key, opts})
  end

  defp start_worker(tenant_id, scheme, host, port, conn_opts) do
    worker_opts = [
      tenant_id: tenant_id,
      scheme: scheme,
      host: host,
      port: port,
      conn_opts: conn_opts
    ]

    # Start the worker process
    case GenServer.start(ReactiveProxy.Proxy.Http2ConnectionWorker, worker_opts) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end
end
