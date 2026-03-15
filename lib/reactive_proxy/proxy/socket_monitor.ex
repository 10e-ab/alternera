defmodule ReactiveProxy.Proxy.SocketMonitor do
  @moduledoc """
  Monitors open ports (sockets, file handles, spawned processes) and warns about potential leaks.

  Uses Erlang's `Port.list()` for cross-platform monitoring without external dependencies.
  """

  use GenServer
  require Logger

  alias ReactiveProxy.Settings.Defaults

  defp check_interval,
    do: Defaults.monitoring(:socket_check_interval_ms, 30_000)

  defp warning_threshold,
    do: Defaults.monitoring(:socket_warning_threshold, 500)

  defp critical_threshold,
    do: Defaults.monitoring(:socket_critical_threshold, 1_000)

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
    Process.send_after(self(), :check_ports, check_interval())
    {:ok, state}
  end

  @impl true
  def handle_info(:check_ports, state) do
    count = port_count()
    critical = critical_threshold()
    warning = warning_threshold()
    interval = check_interval()

    cond do
      count > critical ->
        Logger.error("[SocketMonitor] CRITICAL: #{count} ports open (threshold: #{critical})")

        log_port_sample()

      count > warning ->
        Logger.warning("[SocketMonitor] High port count: #{count} (threshold: #{warning})")

      true ->
        Logger.debug("[SocketMonitor] Port count normal: #{count}")
    end

    # Schedule next check
    Process.send_after(self(), :check_ports, interval)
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
      |> Enum.map_join("\n", fn port ->
        info = Port.info(port)
        name = Keyword.get(info, :name, "unknown")
        connected = Keyword.get(info, :connected, nil)
        "  #{inspect(port)} - #{name} (connected: #{inspect(connected)})"
      end)

    Logger.error("[SocketMonitor] Sample ports:\n#{sample}")
  end
end
