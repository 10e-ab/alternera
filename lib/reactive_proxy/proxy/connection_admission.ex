defmodule ReactiveProxy.Proxy.ConnectionAdmission do
  @moduledoc """
  Controls admission of new connections to prevent overload.

  This module tracks:
  - Concurrent connections in handshake phase
  - Total pending connections
  - Connection rejection metrics

  When the system is overloaded, new connections are rejected early
  (before expensive TLS handshake) to prevent cascading failures.
  """

  use GenServer
  require Logger

  alias ReactiveProxy.Proxy.ConnectionTracker

  @default_max_pending_handshakes 500
  @default_max_total_connections 10_000

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Request admission for a new connection.
  Returns {:ok, token} if admitted, {:error, :overloaded} if rejected.

  The token must be returned via release_handshake/1 when handshake completes.
  """
  @spec request_admission() :: {:ok, reference()} | {:error, :overloaded}
  def request_admission do
    GenServer.call(__MODULE__, :request_admission, 1000)
  catch
    :exit, {:timeout, _} ->
      Logger.warning("[ConnectionAdmission] Admission request timed out - rejecting")
      {:error, :overloaded}

    :exit, {:noproc, _} ->
      # Admission controller not running - allow through
      {:ok, make_ref()}
  end

  @doc """
  Release a handshake token when handshake completes (success or failure).
  """
  @spec release_handshake(reference()) :: :ok
  def release_handshake(token) do
    GenServer.cast(__MODULE__, {:release_handshake, token})
  catch
    :exit, _ -> :ok
  end

  @doc """
  Get current admission stats.
  """
  @spec stats() :: map()
  def stats do
    GenServer.call(__MODULE__, :stats, 1000)
  catch
    :exit, _ -> %{pending_handshakes: 0, total_admitted: 0, total_rejected: 0}
  end

  # Server Implementation

  @impl true
  def init(opts) do
    max_pending = Keyword.get(opts, :max_pending_handshakes, get_config(:max_pending_handshakes))
    max_total = Keyword.get(opts, :max_total_connections, get_config(:max_total_connections))

    Logger.info(
      "[ConnectionAdmission] Started with max_pending_handshakes=#{max_pending}, " <>
        "max_total_connections=#{max_total}"
    )

    state = %{
      max_pending_handshakes: max_pending,
      max_total_connections: max_total,
      pending_handshakes: MapSet.new(),
      total_admitted: 0,
      total_rejected: 0,
      total_released: 0
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:request_admission, {from_pid, _}, state) do
    current_pending = MapSet.size(state.pending_handshakes)
    total_connections = ConnectionTracker.count()

    cond do
      # Check if too many handshakes in progress
      current_pending >= state.max_pending_handshakes ->
        emit_rejection_telemetry(:handshake_limit, current_pending, state.max_pending_handshakes)

        Logger.warning(
          "[ConnectionAdmission] Rejecting: handshake limit reached " <>
            "(#{current_pending}/#{state.max_pending_handshakes})"
        )

        {:reply, {:error, :overloaded}, %{state | total_rejected: state.total_rejected + 1}}

      # Check total connection limit
      total_connections >= state.max_total_connections ->
        emit_rejection_telemetry(:total_limit, total_connections, state.max_total_connections)

        Logger.warning(
          "[ConnectionAdmission] Rejecting: connection limit reached " <>
            "(#{total_connections}/#{state.max_total_connections})"
        )

        {:reply, {:error, :overloaded}, %{state | total_rejected: state.total_rejected + 1}}

      true ->
        # Admit the connection
        token = make_ref()
        # Monitor the caller to auto-release if it crashes
        Process.monitor(from_pid)

        emit_admission_telemetry(current_pending + 1, state.max_pending_handshakes)

        new_pending = MapSet.put(state.pending_handshakes, {token, from_pid})

        {:reply, {:ok, token},
         %{state | pending_handshakes: new_pending, total_admitted: state.total_admitted + 1}}
    end
  end

  @impl true
  def handle_call(:stats, _from, state) do
    stats = %{
      pending_handshakes: MapSet.size(state.pending_handshakes),
      max_pending_handshakes: state.max_pending_handshakes,
      max_total_connections: state.max_total_connections,
      total_admitted: state.total_admitted,
      total_rejected: state.total_rejected,
      total_released: state.total_released
    }

    {:reply, stats, state}
  end

  @impl true
  def handle_cast({:release_handshake, token}, state) do
    new_pending =
      Enum.reduce(state.pending_handshakes, MapSet.new(), fn
        {^token, _pid}, acc -> acc
        entry, acc -> MapSet.put(acc, entry)
      end)

    released = MapSet.size(state.pending_handshakes) - MapSet.size(new_pending)

    {:noreply,
     %{state | pending_handshakes: new_pending, total_released: state.total_released + released}}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    # Remove any pending handshakes for this process
    new_pending =
      Enum.reduce(state.pending_handshakes, MapSet.new(), fn
        {_token, ^pid}, acc -> acc
        entry, acc -> MapSet.put(acc, entry)
      end)

    released = MapSet.size(state.pending_handshakes) - MapSet.size(new_pending)

    {:noreply,
     %{state | pending_handshakes: new_pending, total_released: state.total_released + released}}
  end

  # Private

  # Precedence: :proxy (env var overrides) -> :proxy_defaults (config.exs)
  defp get_config(key) do
    proxy_config = Application.get_env(:reactive_proxy, :proxy, [])
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])

    case key do
      :max_pending_handshakes ->
        Keyword.get(
          proxy_config,
          :max_pending_handshakes,
          Keyword.get(proxy_defaults, :max_pending_handshakes, @default_max_pending_handshakes)
        )

      :max_total_connections ->
        Keyword.get(
          proxy_config,
          :max_total_connections,
          Keyword.get(proxy_defaults, :max_total_connections, @default_max_total_connections)
        )
    end
  end

  defp emit_rejection_telemetry(reason, current, limit) do
    :telemetry.execute(
      [:reactive_proxy, :connection_admission, :rejected],
      %{count: 1},
      %{reason: reason, current: current, limit: limit}
    )
  end

  defp emit_admission_telemetry(current, max) do
    :telemetry.execute(
      [:reactive_proxy, :connection_admission, :admitted],
      %{count: 1, pending: current},
      %{max_pending: max}
    )
  end
end
