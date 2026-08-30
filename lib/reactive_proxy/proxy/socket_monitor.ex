defmodule ReactiveProxy.Proxy.SocketMonitor do
  @moduledoc """
  Monitors open ports (sockets, file handles, spawned processes) and warns about potential leaks.

  Uses Erlang's `Port.list()` for cross-platform monitoring without external dependencies.

  ## Why CRITICAL needs a sustained window

  A proxy's job is holding connections, so a high port count is not by itself a
  leak — load tests and conformance runs routinely push this process past 3000
  ports and back to a few hundred within a minute. Alerting on the instantaneous
  count made every such run emit CRITICAL, and an alarm that fires during normal
  operation is one nobody reads.

  What actually distinguishes a leak is that it never drains. So CRITICAL fires
  only when *every* sample in the trailing window is above the threshold — the
  count went up and stayed up. A spike, however large, is reported at `:warning`
  by the high-port-count branch instead.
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

  # Samples that must ALL exceed the critical threshold before it is a leak.
  # 20 samples at the default 30s interval = 10 minutes of never draining.
  # Clamped to >= 1: a window of 1 is the instantaneous check, and anything
  # lower would make Enum.take/2 return [] (or, when negative, the OLDEST
  # samples), which Enum.min/1 cannot evaluate.
  defp sustained_samples,
    do: max(Defaults.monitoring(:socket_sustained_samples, 20), 1)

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
  def init(_state) do
    # Schedule first check
    Process.send_after(self(), :check_ports, check_interval())
    {:ok, %{recent: []}}
  end

  @impl true
  def handle_info(:check_ports, state) do
    count = port_count()
    critical = critical_threshold()
    warning = warning_threshold()
    interval = check_interval()
    sustained = sustained_samples()

    # Map.get, not state.recent: a hot reload can hand us the pre-window state.
    window = Enum.take([count | Map.get(state, :recent, [])], sustained)

    cond do
      sustained_over?(window, sustained, critical) ->
        minutes = div(sustained * interval, 60_000)

        Logger.error(
          "[SocketMonitor] CRITICAL: #{count} ports open and never below " <>
            "#{critical} for the last #{sustained} samples (~#{minutes} min) — not draining"
        )

        log_port_sample()

      count > warning ->
        Logger.warning("[SocketMonitor] High port count: #{count} (threshold: #{warning})")

      true ->
        Logger.debug("[SocketMonitor] Port count normal: #{count}")
    end

    # Schedule next check
    Process.send_after(self(), :check_ports, interval)
    {:noreply, Map.put(state, :recent, window)}
  end

  # Handle legacy message name for backwards compatibility
  def handle_info(:check_sockets, state) do
    handle_info(:check_ports, state)
  end

  # Only a full window counts: after a restart we have no history, and a leak
  # that has run for under a window is still climbing and will trip the next one.
  defp sustained_over?(window, sustained, critical) do
    length(window) >= sustained and Enum.min(window) > critical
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
