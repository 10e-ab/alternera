defmodule AlterneraProxy.Proxy.AcceptWorker do
  @moduledoc """
  A supervised worker that accepts TCP connections on the proxy listen socket.

  Each worker runs in its own process and calls :gen_tcp.accept() in a loop.
  Workers are supervised by AcceptWorkerSupervisor (DynamicSupervisor) so that:
  - Individual worker crashes don't affect the main HttpProxyServer
  - Workers are automatically restarted on crash
  - We can dynamically scale the number of workers
  """

  use GenServer, restart: :transient
  require Logger
  alias AlterneraProxy.Proxy.ConnectionAdmission
  alias AlterneraProxy.Proxy.ConnectionReaper
  alias AlterneraProxy.Proxy.ConnectionTracker
  alias AlterneraProxy.Proxy.HttpProxyServer
  alias AlterneraProxy.Proxy.ProxyHelpers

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
      # :transient — workers that exit :normal (e.g. listen socket closed during
      # graceful shutdown) are NOT restarted. Workers that crash with an error
      # reason ARE restarted. This prevents the restart storm on shutdown where
      # :permanent workers get restarted → see closed socket → exit → restart → ...
      restart: :transient,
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

  # Handler monitoring (and the ConnectionTracker cleanup it drives) now lives in
  # ConnectionReaper — see `handle_admitted_connection/3`. This worker no longer
  # monitors handlers, so it should not normally receive `:DOWN` messages. We
  # keep a defensive clause that performs the same cleanup, so a stray DOWN can
  # never crash the accept loop with a `function_clause`.
  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    ConnectionTracker.cleanup_by_pid(pid)
    {:noreply, state}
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

      :telemetry.execute(
        [:alternera_proxy, :accept_worker, :throttled],
        %{connection_count: connection_count},
        %{worker_id: worker_id, max_connections: max_connections}
      )

      # Backoff when at capacity - use send_after to not block GenServer
      Process.send_after(self(), :continue_accepting, 100)
      {:noreply, state}
    else
      # Measure time spent waiting in accept()
      accept_start = System.monotonic_time(:microsecond)

      case :gen_tcp.accept(listen_socket, 5000) do
        {:ok, client_socket} ->
          accept_duration = System.monotonic_time(:microsecond) - accept_start
          process_count = :erlang.system_info(:process_count)

          :telemetry.execute(
            [:alternera_proxy, :accept_worker, :accepted],
            %{
              duration: accept_duration,
              process_count: process_count,
              connection_count: connection_count
            },
            %{worker_id: worker_id}
          )

          state = handle_new_connection(client_socket, state)
          {:noreply, state, {:continue, :accept}}

        {:error, :timeout} ->
          # Accept timed out - just try again
          :telemetry.execute(
            [:alternera_proxy, :accept_worker, :timeout],
            %{duration: 5_000_000},
            %{worker_id: worker_id}
          )

          {:noreply, state, {:continue, :accept}}

        {:error, :closed} ->
          Logger.info("[AcceptWorker #{worker_id}] Listen socket closed, stopping")
          {:stop, :normal, state}

        # A client that reset its connection before it was accepted. It says
        # nothing about the listener, so the next accept goes ahead at once;
        # the 100 ms pause below for it let a burst of such resets park
        # every worker. On macOS the same reset arrives as `:einval`:
        # `gen_tcp.accept` copies the listen socket's options onto the new
        # socket, setsockopt on a socket the peer has reset fails with EINVAL,
        # and `prim_inet` closes that socket and returns the error.
        {:error, reason} when reason in [:econnaborted, :einval] ->
          :telemetry.execute(
            [:alternera_proxy, :accept_worker, :error],
            %{},
            %{worker_id: worker_id, reason: reason}
          )

          {:noreply, state, {:continue, :accept}}

        {:error, :emfile} ->
          Logger.error("[AcceptWorker #{worker_id}] Too many open files, backing off...")

          :telemetry.execute(
            [:alternera_proxy, :accept_worker, :error],
            %{},
            %{worker_id: worker_id, reason: :emfile}
          )

          Process.send_after(self(), :continue_accepting, 1000)
          {:noreply, state}

        {:error, reason} ->
          Logger.error("[AcceptWorker #{worker_id}] Accept error: #{inspect(reason)}")

          :telemetry.execute(
            [:alternera_proxy, :accept_worker, :error],
            %{},
            %{worker_id: worker_id, reason: reason}
          )

          Process.send_after(self(), :continue_accepting, 100)
          {:noreply, state}
      end
    end
  end

  defp handle_new_connection(client_socket, state) do
    %{worker_id: worker_id} = state

    # Resolve the peer IP up front so overload rejections carry the same
    # client metadata we attach to logs later in the connection lifecycle.
    client_ip = ProxyHelpers.get_client_ip(client_socket)

    # Request admission before doing expensive work. The socket makes the
    # token reclaimable when the pool is full (ConnectionAdmission fair share).
    case ConnectionAdmission.request_admission(client_ip, client_socket) do
      {:ok, admission_token} ->
        handle_admitted_connection(client_socket, state, admission_token)

      {:error, :overloaded} ->
        # System overloaded - close connection immediately
        Logger.debug(
          "[AcceptWorker #{worker_id}] Connection rejected: system overloaded (client=#{client_ip})"
        )

        :telemetry.execute(
          [:alternera_proxy, :accept_worker, :rejected],
          %{count: 1},
          %{worker_id: worker_id, reason: :overloaded}
        )

        safe_close_socket(client_socket)
        %{state | connections_accepted: state.connections_accepted + 1}
    end
  end

  defp handle_admitted_connection(client_socket, state, admission_token) do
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

        # Register this connection with :pending type (will be updated after protocol detection)
        ConnectionTracker.register(connection_id, self())

        Logger.debug("[AcceptWorker #{worker_id}] Handler process started")

        try do
          HttpProxyServer.handle_connection(client_socket, connection_id, admission_token)
        rescue
          e ->
            Logger.error("[AcceptWorker #{worker_id}] Handler crashed: #{inspect(e)}")
            Logger.error(Exception.format_stacktrace())
            reraise e, __STACKTRACE__
        after
          # Always cleanup on exit
          ConnectionTracker.unregister(connection_id)
          # Release admission token (in case handler didn't)
          ConnectionAdmission.release_handshake(admission_token)
          safe_close_socket(client_socket)
        end
      end)

    # Transfer admission monitoring from this AcceptWorker to the handler process.
    # This ensures that if the handler is killed externally (e.g. by
    # ConnectionTracker.cleanup_stale/0), the DOWN monitor fires and the
    # admission token is automatically released.
    ConnectionAdmission.transfer_to_handler(admission_token, handler_pid)

    # Watch the handler so that any exit (including link-propagated crashes
    # from a sub-process like Http2Handler that bypass the handler's
    # `try/.../after`) triggers immediate ConnectionTracker cleanup. We delegate
    # this to ConnectionReaper instead of monitoring here: this worker spends
    # most of its life blocked in `:gen_tcp.accept(_, 5000)` and cannot service
    # its mailbox while parked, so monitoring here let `:DOWN`s back up (100+
    # deep) and delayed cleanup. The reaper is never blocked.
    ConnectionReaper.watch(handler_pid)

    # Transfer socket ownership to the handler process
    case :gen_tcp.controlling_process(client_socket, handler_pid) do
      :ok ->
        connection_count = get_connection_count()

        Logger.debug(
          "[AcceptWorker #{worker_id}] Connection #{connection_id} accepted (total: #{connection_count})"
        )

      {:error, reason} ->
        Logger.error(
          "[AcceptWorker #{worker_id}] Failed to transfer socket ownership: #{inspect(reason)}"
        )

        safe_close_socket(client_socket)
        ConnectionTracker.unregister(connection_id)
        ConnectionAdmission.release_handshake(admission_token)
    end

    %{state | connections_accepted: state.connections_accepted + 1}
  end

  defp get_connection_count do
    ConnectionTracker.count()
  end

  defp safe_close_socket(socket) do
    :gen_tcp.close(socket)
  rescue
    _ -> :ok
  end
end
