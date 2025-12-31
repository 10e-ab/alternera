defmodule ReactiveProxy.Proxy.AcceptWorker do
  @moduledoc """
  A supervised worker that accepts TCP connections on the proxy listen socket.

  Each worker runs in its own process and calls :gen_tcp.accept() in a loop.
  Workers are supervised by AcceptWorkerSupervisor (DynamicSupervisor) so that:
  - Individual worker crashes don't affect the main HttpProxyServer
  - Workers are automatically restarted on crash
  - We can dynamically scale the number of workers
  """

  use GenServer, restart: :permanent
  require Logger

  @doc """
  Starts an accept worker.

  Options:
  - :listen_socket - the socket to accept connections on (required)
  - :max_connections - maximum concurrent connections (required)
  - :worker_id - identifier for this worker (required)
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc """
  Returns a child specification for starting under a supervisor.
  """
  def child_spec(opts) do
    worker_id = Keyword.fetch!(opts, :worker_id)

    %{
      id: {__MODULE__, worker_id},
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent,
      shutdown: 5000,
      type: :worker
    }
  end

  # Server Callbacks

  @impl true
  def init(opts) do
    listen_socket = Keyword.fetch!(opts, :listen_socket)
    max_connections = Keyword.fetch!(opts, :max_connections)
    worker_id = Keyword.fetch!(opts, :worker_id)

    state = %{
      listen_socket: listen_socket,
      max_connections: max_connections,
      worker_id: worker_id,
      connections_accepted: 0,
      started_at: System.monotonic_time(:second)
    }

    Logger.info("[AcceptWorker #{worker_id}] Started")

    # Start accepting in handle_continue to not block supervisor
    {:ok, state, {:continue, :accept}}
  end

  @impl true
  def handle_continue(:accept, state) do
    accept_connection(state)
  end

  @impl true
  def handle_info(:continue_accepting, state) do
    accept_connection(state)
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    # Handler process died - connection cleanup is handled by the handler's after block
    # Just continue accepting
    {:noreply, state, {:continue, :accept}}
  end

  @impl true
  def terminate(reason, state) do
    Logger.info(
      "[AcceptWorker #{state.worker_id}] Terminating: #{inspect(reason)}, " <>
        "accepted #{state.connections_accepted} connections"
    )

    :ok
  end

  # Private Functions

  defp accept_connection(state) do
    %{
      listen_socket: listen_socket,
      max_connections: max_connections,
      worker_id: worker_id
    } = state

    # Check connection limit before accepting
    connection_count = get_connection_count()

    if connection_count >= max_connections do
      Logger.warning(
        "[AcceptWorker #{worker_id}] Connection limit reached (#{connection_count}/#{max_connections}), throttling..."
      )

      # Backoff when at capacity - use send_after to not block GenServer
      Process.send_after(self(), :continue_accepting, 100)
      {:noreply, state}
    else
      case :gen_tcp.accept(listen_socket, 5000) do
        {:ok, client_socket} ->
          state = handle_new_connection(client_socket, state)
          {:noreply, state, {:continue, :accept}}

        {:error, :timeout} ->
          # Accept timed out - just try again
          {:noreply, state, {:continue, :accept}}

        {:error, :closed} ->
          Logger.info("[AcceptWorker #{worker_id}] Listen socket closed, stopping")
          {:stop, :normal, state}

        {:error, :emfile} ->
          Logger.error("[AcceptWorker #{worker_id}] Too many open files, backing off...")
          Process.send_after(self(), :continue_accepting, 1000)
          {:noreply, state}

        {:error, reason} ->
          Logger.error("[AcceptWorker #{worker_id}] Accept error: #{inspect(reason)}")
          Process.send_after(self(), :continue_accepting, 100)
          {:noreply, state}
      end
    end
  end

  defp handle_new_connection(client_socket, state) do
    %{worker_id: worker_id} = state

    # Track the connection
    connection_id = :erlang.unique_integer([:positive])

    Logger.debug(
      "[AcceptWorker #{worker_id}] TCP connection accepted! Connection ID: #{connection_id}"
    )

    # Handle connection in separate process with proper socket ownership transfer
    handler_pid =
      spawn(fn ->
        # Set Logger metadata for this connection
        Logger.metadata(con_id: connection_id)

        # Register this connection
        :ets.insert(:proxy_connections, {connection_id, self(), :os.system_time(:second)})

        Logger.debug("[AcceptWorker #{worker_id}] Handler process started")

        try do
          ReactiveProxy.Proxy.HttpProxyServer.handle_connection(client_socket, connection_id)
        rescue
          e ->
            Logger.error("[AcceptWorker #{worker_id}] Handler crashed: #{inspect(e)}")
            Logger.error(Exception.format_stacktrace())
            reraise e, __STACKTRACE__
        after
          # Always cleanup on exit
          :ets.delete(:proxy_connections, connection_id)
          safe_close_socket(client_socket)
        end
      end)

    # Transfer socket ownership to the handler process
    case :gen_tcp.controlling_process(client_socket, handler_pid) do
      :ok ->
        # Monitor the handler process to cleanup if it crashes
        Process.monitor(handler_pid)

        connection_count = get_connection_count()

        Logger.debug(
          "[AcceptWorker #{worker_id}] Connection #{connection_id} accepted (total: #{connection_count})"
        )

      {:error, reason} ->
        Logger.error(
          "[AcceptWorker #{worker_id}] Failed to transfer socket ownership: #{inspect(reason)}"
        )

        safe_close_socket(client_socket)
        :ets.delete(:proxy_connections, connection_id)
    end

    %{state | connections_accepted: state.connections_accepted + 1}
  end

  defp get_connection_count do
    case :ets.info(:proxy_connections, :size) do
      :undefined -> 0
      count -> count
    end
  end

  defp safe_close_socket(socket) do
    :gen_tcp.close(socket)
  rescue
    _ -> :ok
  end
end
