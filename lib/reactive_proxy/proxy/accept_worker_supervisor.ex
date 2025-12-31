defmodule ReactiveProxy.Proxy.AcceptWorkerSupervisor do
  @moduledoc """
  DynamicSupervisor for managing accept workers.

  This supervisor manages the pool of AcceptWorker processes that accept
  incoming TCP connections. Benefits over spawn_link:

  1. **Fault isolation**: Worker crashes don't affect HttpProxyServer
  2. **Automatic restart**: Workers are restarted on crash
  3. **Graceful shutdown**: Workers are properly terminated on shutdown
  4. **Dynamic scaling**: Workers can be added/removed at runtime
  5. **Observability**: Standard OTP supervision tree visibility
  """

  use DynamicSupervisor
  require Logger

  alias ReactiveProxy.Proxy.AcceptWorker

  def start_link(init_arg) do
    DynamicSupervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    DynamicSupervisor.init(strategy: :one_for_one, max_restarts: 100, max_seconds: 60)
  end

  @doc """
  Starts the specified number of accept workers for the given listen socket.

  Returns {:ok, pids} on success or {:error, reason} on failure.
  """
  def start_workers(listen_socket, max_connections, worker_count) do
    Logger.info("Starting #{worker_count} accept workers")

    results =
      for i <- 1..worker_count do
        child_spec =
          AcceptWorker.child_spec(
            listen_socket: listen_socket,
            max_connections: max_connections,
            worker_id: i
          )

        case DynamicSupervisor.start_child(__MODULE__, child_spec) do
          {:ok, pid} ->
            {:ok, pid}

          {:error, reason} ->
            Logger.error("Failed to start accept worker #{i}: #{inspect(reason)}")
            {:error, reason}
        end
      end

    successful = Enum.filter(results, &match?({:ok, _}, &1))
    failed = Enum.filter(results, &match?({:error, _}, &1))

    if failed == [] do
      pids = Enum.map(successful, fn {:ok, pid} -> pid end)
      Logger.info("Successfully started #{length(pids)} accept workers")
      {:ok, pids}
    else
      Logger.error("Failed to start #{length(failed)} accept workers")
      {:error, {:partial_start, successful: length(successful), failed: length(failed)}}
    end
  end

  @doc """
  Stops all accept workers gracefully.
  """
  def stop_workers do
    children = DynamicSupervisor.which_children(__MODULE__)

    Enum.each(children, fn {_, pid, _, _} ->
      DynamicSupervisor.terminate_child(__MODULE__, pid)
    end)

    :ok
  end

  @doc """
  Returns the count of running accept workers.
  """
  def worker_count do
    DynamicSupervisor.count_children(__MODULE__).workers
  end

  @doc """
  Returns information about all running workers.
  """
  def worker_info do
    DynamicSupervisor.which_children(__MODULE__)
    |> Enum.map(fn {_, pid, _, _} ->
      case Process.info(pid, [:memory, :message_queue_len, :reductions]) do
        nil ->
          %{pid: pid, status: :dead}

        info ->
          %{
            pid: pid,
            status: :running,
            memory: Keyword.get(info, :memory),
            message_queue_len: Keyword.get(info, :message_queue_len),
            reductions: Keyword.get(info, :reductions)
          }
      end
    end)
  end
end
