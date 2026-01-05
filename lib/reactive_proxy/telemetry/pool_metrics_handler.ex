defmodule ReactiveProxy.Telemetry.PoolMetricsHandler do
  @moduledoc """
  Telemetry handler for connection pool metrics.
  Tracks checkout time, connection establishment, and request execution.

  Use `enable/0` to start collecting metrics and `report/0` to see aggregated stats.
  Use `disable/0` to stop collecting and clear metrics.
  """

  use Agent

  require Logger

  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{enabled: false, metrics: reset_metrics()} end, name: __MODULE__)
  end

  defp reset_metrics do
    %{
      checkout: [],
      connect: [],
      request: [],
      client_handshake: [],
      cert_lookup: [],
      cert_lookup_ets_hit: [],
      cert_lookup_genserver: []
    }
  end

  @doc "Enable metric collection"
  def enable do
    ensure_started()
    attach_handlers()
    Agent.update(__MODULE__, fn state -> %{state | enabled: true, metrics: reset_metrics()} end)
    :ok
  end

  @doc "Disable metric collection and clear metrics"
  def disable do
    detach_handlers()
    Agent.update(__MODULE__, fn state -> %{state | enabled: false, metrics: reset_metrics()} end)
    :ok
  end

  @doc "Reset metrics without disabling"
  def reset do
    Agent.update(__MODULE__, fn state -> %{state | metrics: reset_metrics()} end)
    :ok
  end

  @doc "Get current metrics"
  def get_metrics do
    ensure_started()
    Agent.get(__MODULE__, fn state -> state.metrics end)
  end

  @doc "Print a summary report of collected metrics"
  def report do
    metrics = get_metrics()

    IO.puts("\n=== Pool Metrics Report ===\n")

    report_metric("Cert Lookup (ETS hit)", metrics.cert_lookup_ets_hit)
    report_metric("Cert Lookup (GenServer)", metrics.cert_lookup_genserver)
    report_metric("Client SSL Handshake", metrics.client_handshake)
    report_metric("Pool Checkout", metrics.checkout)
    report_metric("New Connection (upstream)", metrics.connect)
    report_metric("Request Execution", metrics.request)

    :ok
  end

  defp report_metric(name, samples) do
    if length(samples) > 0 do
      sorted = Enum.sort(samples)
      count = length(sorted)
      sum = Enum.sum(sorted)
      avg = sum / count
      min = List.first(sorted)
      max = List.last(sorted)
      p50 = Enum.at(sorted, div(count, 2)) || 0
      p95 = Enum.at(sorted, round(count * 0.95) - 1) || 0
      p99 = Enum.at(sorted, round(count * 0.99) - 1) || 0

      IO.puts("#{name}:")
      IO.puts("  Count: #{count}")
      IO.puts("  Min:   #{format_us(min)}")
      IO.puts("  Avg:   #{format_us(avg)}")
      IO.puts("  P50:   #{format_us(p50)}")
      IO.puts("  P95:   #{format_us(p95)}")
      IO.puts("  P99:   #{format_us(p99)}")
      IO.puts("  Max:   #{format_us(max)}")
      IO.puts("")
    else
      IO.puts("#{name}: No samples collected\n")
    end
  end

  defp format_us(us) when is_float(us), do: "#{Float.round(us / 1000, 2)}ms"
  defp format_us(us), do: "#{Float.round(us / 1000, 2)}ms"

  defp ensure_started do
    case Process.whereis(__MODULE__) do
      nil -> start_link()
      _pid -> :ok
    end
  end

  defp attach_handlers do
    events = [
      [:reactive_proxy, :pool, :checkout],
      [:reactive_proxy, :pool, :connect],
      [:reactive_proxy, :pool, :request],
      [:reactive_proxy, :ssl, :client_handshake],
      [:reactive_proxy, :ssl, :cert_lookup]
    ]

    :telemetry.attach_many(
      "pool-metrics-handler",
      events,
      &__MODULE__.handle_event/4,
      nil
    )
  end

  defp detach_handlers do
    :telemetry.detach("pool-metrics-handler")
  rescue
    _ -> :ok
  end

  def handle_event([:reactive_proxy, :pool, :checkout], %{duration: duration}, _metadata, _config) do
    add_sample(:checkout, duration)
  end

  def handle_event([:reactive_proxy, :pool, :connect], %{duration: duration}, _metadata, _config) do
    add_sample(:connect, duration)
  end

  def handle_event([:reactive_proxy, :pool, :request], %{duration: duration}, _metadata, _config) do
    add_sample(:request, duration)
  end

  def handle_event(
        [:reactive_proxy, :ssl, :client_handshake],
        %{duration: duration},
        _metadata,
        _config
      ) do
    add_sample(:client_handshake, duration)
  end

  def handle_event(
        [:reactive_proxy, :ssl, :cert_lookup],
        %{duration: duration},
        metadata,
        _config
      ) do
    if metadata[:ets_hit] do
      add_sample(:cert_lookup_ets_hit, duration)
    else
      add_sample(:cert_lookup_genserver, duration)
    end
  end

  defp add_sample(metric_type, duration) do
    Agent.update(__MODULE__, fn state ->
      if state.enabled do
        update_in(state, [:metrics, metric_type], fn samples -> [duration | samples] end)
      else
        state
      end
    end)
  rescue
    _ -> :ok
  end
end
