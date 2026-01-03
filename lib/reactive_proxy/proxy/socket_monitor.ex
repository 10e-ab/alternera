defmodule ReactiveProxy.Proxy.SocketMonitor do
  @moduledoc """
  Monitors open ports (sockets, file handles, spawned processes) and warns about potential leaks.

  Uses Erlang's `Port.list()` for cross-platform monitoring without external dependencies.
  """

  use GenServer
  require Logger

  # Check every 30 seconds
  @check_interval 30_000
  # Warn if more than 500 ports open
  @warning_threshold 500
  # Critical if more than 1000 ports open
  @critical_threshold 1000

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @doc """
  Returns the current port count.
  """
  def port_count do
    length(Port.list())
  end

  @impl true
  def init(state) do
    # Schedule first check
    Process.send_after(self(), :check_ports, @check_interval)
    {:ok, state}
  end

  @impl true
  def handle_info(:check_ports, state) do
    count = port_count()

    cond do
      count > @critical_threshold ->
        Logger.error(
          "[SocketMonitor] CRITICAL: #{count} ports open (threshold: #{@critical_threshold})"
        )

        log_port_sample()

      count > @warning_threshold ->
        Logger.warning(
          "[SocketMonitor] High port count: #{count} (threshold: #{@warning_threshold})"
        )

      true ->
        Logger.debug("[SocketMonitor] Port count normal: #{count}")
    end

    # Schedule next check
    Process.send_after(self(), :check_ports, @check_interval)
    {:noreply, state}
  end

  # Handle legacy message name for backwards compatibility
  def handle_info(:check_sockets, state) do
    handle_info(:check_ports, state)
  end

  defp log_port_sample do
    sample =
      Port.list()
      |> Enum.take(10)
      |> Enum.map(fn port ->
        info = Port.info(port)
        name = Keyword.get(info, :name, "unknown")
        connected = Keyword.get(info, :connected, nil)
        "  #{inspect(port)} - #{name} (connected: #{inspect(connected)})"
      end)
      |> Enum.join("\n")

    Logger.error("[SocketMonitor] Sample ports:\n#{sample}")
  end
end
