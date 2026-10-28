defmodule AlterneraProxy.Telemetry.LoadTestObserver do
  @moduledoc """
  Telemetry observer for load testing diagnostics.
  Collects and periodically reports stats during load tests.
  """

  use GenServer
  require Logger

  @report_interval_ms 1000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def stop do
    GenServer.stop(__MODULE__, :normal, 5000)
  catch
    :exit, _ -> :ok
  end

  def get_stats do
    GenServer.call(__MODULE__, :get_stats)
  catch
    :exit, _ -> %{}
  end

  @impl true
  def init(_opts) do
    # Attach telemetry handlers
    :telemetry.attach_many(
      "load-test-observer",
      [
        [:alternera_proxy, :accept_worker, :accepted],
        [:alternera_proxy, :accept_worker, :throttled],
        [:alternera_proxy, :accept_worker, :timeout],
        [:alternera_proxy, :accept_worker, :error],
        [:alternera_proxy, :hot_path, :connect_setup],
        [:alternera_proxy, :ssl, :client_handshake]
      ],
      &__MODULE__.handle_event/4,
      nil
    )

    # Schedule periodic reporting
    Process.send_after(self(), :report, @report_interval_ms)

    state = %{
      accepts: 0,
      accept_durations: [],
      throttles: 0,
      timeouts: 0,
      errors: [],
      connects: 0,
      connect_durations: [],
      ssl_handshakes: 0,
      ssl_failures: 0,
      ssl_durations: [],
      max_process_count: 0,
      max_connection_count: 0,
      started_at: System.monotonic_time(:millisecond)
    }

    Logger.info("[LoadTestObserver] Started - collecting telemetry...")
    {:ok, state}
  end

  @impl true
  def handle_call(:get_stats, _from, state) do
    {:reply, state, state}
  end

  @impl true
  def handle_info(:report, state) do
    elapsed = System.monotonic_time(:millisecond) - state.started_at

    # Calculate accept duration stats
    {accept_avg, accept_p95} = calc_stats(state.accept_durations)
    {connect_avg, connect_p95} = calc_stats(state.connect_durations)
    {ssl_avg, ssl_p95} = calc_stats(state.ssl_durations)

    current_processes = :erlang.system_info(:process_count)
    scheduler_util = get_scheduler_utilization()

    IO.puts("""

    [LoadTestObserver] #{elapsed}ms elapsed
      Accepts: #{state.accepts} (throttled: #{state.throttles}, timeouts: #{state.timeouts}, errors: #{length(state.errors)})
      Accept duration: avg=#{accept_avg}µs p95=#{accept_p95}µs
      CONNECT requests: #{state.connects} (avg=#{connect_avg}µs p95=#{connect_p95}µs)
      SSL handshakes: #{state.ssl_handshakes} success, #{state.ssl_failures} failed (avg=#{ssl_avg}µs p95=#{ssl_p95}µs)
      Processes: current=#{current_processes} max=#{state.max_process_count}
      Connections: max=#{state.max_connection_count}
      Scheduler util: #{scheduler_util}
    """)

    # Reset durations for next interval (keep counts)
    state = %{state | accept_durations: [], connect_durations: [], ssl_durations: []}

    Process.send_after(self(), :report, @report_interval_ms)
    {:noreply, state}
  end

  @impl true
  def handle_info({:telemetry_event, event, measurements, metadata}, state) do
    state = process_event(event, measurements, metadata, state)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, _state) do
    :telemetry.detach("load-test-observer")
    :ok
  end

  # Telemetry handler - forward to GenServer
  def handle_event(event, measurements, metadata, _config) do
    send(__MODULE__, {:telemetry_event, event, measurements, metadata})
  catch
    :error, _ -> :ok
  end

  defp process_event(
         [:alternera_proxy, :accept_worker, :accepted],
         measurements,
         _metadata,
         state
       ) do
    %{
      state
      | accepts: state.accepts + 1,
        accept_durations: [measurements.duration | Enum.take(state.accept_durations, 999)],
        max_process_count: max(state.max_process_count, measurements.process_count),
        max_connection_count: max(state.max_connection_count, measurements.connection_count)
    }
  end

  defp process_event(
         [:alternera_proxy, :accept_worker, :throttled],
         _measurements,
         _metadata,
         state
       ) do
    %{state | throttles: state.throttles + 1}
  end

  defp process_event(
         [:alternera_proxy, :accept_worker, :timeout],
         _measurements,
         _metadata,
         state
       ) do
    %{state | timeouts: state.timeouts + 1}
  end

  defp process_event([:alternera_proxy, :accept_worker, :error], _measurements, metadata, state) do
    %{state | errors: [metadata.reason | Enum.take(state.errors, 99)]}
  end

  defp process_event(
         [:alternera_proxy, :hot_path, :connect_setup],
         measurements,
         _metadata,
         state
       ) do
    %{
      state
      | connects: state.connects + 1,
        connect_durations: [measurements.duration | Enum.take(state.connect_durations, 999)]
    }
  end

  defp process_event([:alternera_proxy, :ssl, :client_handshake], measurements, metadata, state) do
    if metadata.success do
      %{
        state
        | ssl_handshakes: state.ssl_handshakes + 1,
          ssl_durations: [measurements.duration | Enum.take(state.ssl_durations, 999)]
      }
    else
      %{state | ssl_failures: state.ssl_failures + 1}
    end
  end

  defp process_event(_event, _measurements, _metadata, state), do: state

  defp calc_stats([]), do: {0, 0}

  defp calc_stats(durations) do
    sorted = Enum.sort(durations)
    avg = round(Enum.sum(sorted) / length(sorted))
    p95_idx = round(length(sorted) * 0.95) |> max(0) |> min(length(sorted) - 1)
    p95 = Enum.at(sorted, p95_idx, 0)
    {avg, p95}
  end

  defp get_scheduler_utilization do
    # Get scheduler wall time if available
    case :erlang.statistics(:scheduler_wall_time) do
      :undefined ->
        "N/A"

      times ->
        total_active = Enum.reduce(times, 0, fn {_id, active, _total}, acc -> acc + active end)
        total_time = Enum.reduce(times, 0, fn {_id, _active, total}, acc -> acc + total end)

        if total_time > 0 do
          "#{round(total_active / total_time * 100)}%"
        else
          "N/A"
        end
    end
  rescue
    _ -> "N/A"
  end
end
