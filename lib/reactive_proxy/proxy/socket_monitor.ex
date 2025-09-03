defmodule ReactiveProxy.Proxy.SocketMonitor do
  @moduledoc """
  Monitors open sockets and warns about potential leaks.
  """

  use GenServer
  require Logger

  # Check every 30 seconds
  @check_interval 30_000
  # Warn if more than 500 sockets open
  @warning_threshold 500
  # Critical if more than 1000 sockets open
  @critical_threshold 1000

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @impl true
  def init(state) do
    # Schedule first check
    Process.send_after(self(), :check_sockets, @check_interval)
    {:ok, state}
  end

  @impl true
  def handle_info(:check_sockets, state) do
    # Try to check sockets, but handle gracefully if tools aren't available
    try do
      # Count open sockets for this process
      pid = System.pid()

      case System.cmd("lsof", ["-p", pid, "-a", "-i"], stderr_to_stdout: true) do
        {output, 0} ->
          # Count lines (excluding header)
          socket_count =
            output
            |> String.split("\n")
            |> Enum.reject(&(&1 == ""))
            |> length()
            # Subtract header line
            |> Kernel.-(1)

          cond do
            socket_count > @critical_threshold ->
              Logger.error(
                "[SocketMonitor] CRITICAL: #{socket_count} sockets open (threshold: #{@critical_threshold})"
              )

              # Log some sample connections for debugging
              sample =
                output
                |> String.split("\n")
                |> Enum.take(10)
                |> Enum.join("\n")

              Logger.error("[SocketMonitor] Sample connections:\n#{sample}")

            socket_count > @warning_threshold ->
              Logger.warning(
                "[SocketMonitor] High socket count: #{socket_count} (threshold: #{@warning_threshold})"
              )

            true ->
              Logger.debug("[SocketMonitor] Socket count normal: #{socket_count}")
          end

        {_output, _exit_code} ->
          # lsof failed, try alternative method
          check_file_descriptors()
      end
    rescue
      e in ErlangError ->
        if e.original == :enoent do
          # lsof not found, try alternative method
          Logger.debug("[SocketMonitor] lsof not available, checking file descriptors")
          check_file_descriptors()
        else
          Logger.error("[SocketMonitor] Error checking sockets: #{inspect(e)}")
        end
    end

    # Schedule next check
    Process.send_after(self(), :check_sockets, @check_interval)
    {:noreply, state}
  end

  defp check_file_descriptors do
    case File.ls("/proc/#{System.pid()}/fd") do
      {:ok, fds} ->
        fd_count = length(fds)

        if fd_count > @warning_threshold do
          Logger.warning("[SocketMonitor] High file descriptor count: #{fd_count}")
        else
          Logger.debug("[SocketMonitor] File descriptor count: #{fd_count}")
        end

      {:error, _} ->
        # /proc not available (e.g., on macOS) or other error
        # Try to get count from lsof without filtering
        try do
          case System.cmd("lsof", ["-p", System.pid()], stderr_to_stdout: true) do
            {output, 0} ->
              count = output |> String.split("\n") |> length() |> Kernel.-(1)
              Logger.debug("[SocketMonitor] Total file descriptors: #{count}")

            _ ->
              Logger.debug("[SocketMonitor] Unable to count file descriptors (lsof failed)")
          end
        rescue
          e in ErlangError ->
            if e.original == :enoent do
              Logger.debug(
                "[SocketMonitor] Monitoring disabled - lsof not available in container"
              )
            else
              Logger.debug("[SocketMonitor] Unable to count file descriptors: #{inspect(e)}")
            end
        end
    end
  end
end
