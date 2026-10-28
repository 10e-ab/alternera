defmodule AlterneraProxy.Telemetry.PipelinesHandler do
  @moduledoc """
  Telemetry handler for pipeline metrics.
  Tracks pipeline evaluation, cache and evaluation-mode events.
  """

  require Logger

  # An evaluation is matching plus the request phase's steps, a Request
  # step's upstream call or a Script included, so tens of milliseconds are
  # ordinary, and under load the scheduler alone adds more. At 10 ms the
  # warning fired on most exchanges of a load run (120k lines in one dev
  # log); 500 ms, the search timeline's slow-query threshold, flags an
  # evaluation worth a look.
  @slow_evaluation_ms 500

  @doc """
  Attaches telemetry handlers for pipeline events.
  """
  def setup do
    events = [
      # Rule application events
      [:alternera_proxy, :pipelines, :apply, :start],
      [:alternera_proxy, :pipelines, :apply, :stop],

      # Cache events
      [:alternera_proxy, :pipelines, :cache, :hit],
      [:alternera_proxy, :pipelines, :cache, :miss],

      # Evaluation-mode cache (stale-while-revalidate) lifecycle
      [:alternera_proxy, :pipelines, :eval_mode, :refresh_scheduled],
      [:alternera_proxy, :pipelines, :eval_mode, :refreshed],
      [:alternera_proxy, :pipelines, :eval_mode, :refresh_failed]
    ]

    :telemetry.attach_many(
      "alternera-proxy-pipelines-handler",
      events,
      &__MODULE__.handle_event/4,
      nil
    )
  end

  @doc """
  Handles telemetry events for pipelines.
  """
  def handle_event(
        [:alternera_proxy, :pipelines, :apply, :start],
        _measurements,
        metadata,
        _config
      ) do
    Logger.debug(
      "Starting pipeline evaluation for tenant #{metadata.tenant_id}, " <>
        "method: #{metadata.request_method}, host: #{metadata.request_host}"
    )
  end

  def handle_event(
        [:alternera_proxy, :pipelines, :apply, :stop],
        measurements,
        metadata,
        _config
      ) do
    duration_ms = measurements.duration / 1000

    if duration_ms > @slow_evaluation_ms do
      Logger.warning(
        "Slow pipeline evaluation: #{Float.round(duration_ms, 2)}ms, " <>
          "tenant: #{metadata.tenant_id}, " <>
          "matched: #{measurements.pipelines_matched}"
      )
    else
      Logger.debug(
        "Pipelines applied in #{Float.round(duration_ms, 2)}ms, " <>
          "matched: #{measurements.pipelines_matched}, " <>
          "transformed: #{measurements.transformed}"
      )
    end

    # Report metrics to monitoring system
    report_metric(:histogram, "pipelines.apply.duration", duration_ms, metadata)
    report_metric(:counter, "pipelines.apply.count", 1, metadata)

    if measurements.pipelines_matched > 0 do
      report_metric(:counter, "pipelines.matches.count", 1, metadata)
    end
  end

  def handle_event(
        [:alternera_proxy, :pipelines, :cache, cache_result],
        measurements,
        metadata,
        _config
      ) do
    duration_us = measurements.duration

    Logger.debug(
      "Pipelines cache #{cache_result} for tenant #{metadata.tenant_id}, " <>
        "pipelines: #{measurements.pipelines_count}, duration: #{duration_us}µs"
    )

    report_metric(:counter, "pipelines.cache.#{cache_result}", 1, metadata)
    report_metric(:histogram, "pipelines.cache.duration", duration_us, metadata)
  end

  def handle_event(
        [:alternera_proxy, :pipelines, :eval_mode, :refresh_scheduled],
        measurements,
        metadata,
        _config
      ) do
    Logger.debug(
      "Evaluation mode refresh scheduled for tenant #{metadata.tenant_id} " <>
        "(entry age #{measurements.age}ms)"
    )

    report_metric(:counter, "pipelines.eval_mode.refresh_scheduled", 1, metadata)
  end

  def handle_event(
        [:alternera_proxy, :pipelines, :eval_mode, :refreshed],
        measurements,
        metadata,
        _config
      ) do
    Logger.debug(
      "Evaluation mode refreshed for tenant #{metadata.tenant_id}: " <>
        "#{inspect(metadata.mode)} (committed=#{measurements.committed})"
    )

    report_metric(:counter, "pipelines.eval_mode.refreshed", 1, metadata)
  end

  def handle_event(
        [:alternera_proxy, :pipelines, :eval_mode, :refresh_failed],
        _measurements,
        metadata,
        _config
      ) do
    # The failure itself is logged where it happened (fetch / task start); this
    # is the counter an operator watches to see a tenant stuck on stale.
    Logger.warning(
      "Evaluation mode refresh failed for tenant #{metadata.tenant_id} " <>
        "(#{metadata.reason}) — serving the cached mode until the next retry window"
    )

    report_metric(:counter, "pipelines.eval_mode.refresh_failed", 1, metadata)
  end

  # Helper function to report metrics
  # This would integrate with your monitoring system (StatsD, Prometheus, etc.)
  defp report_metric(type, name, value, metadata) do
    # For now, just log at debug level
    # In production, this would send to your metrics backend
    Logger.debug("[METRIC] #{type} #{name}=#{value} tenant=#{metadata[:tenant_id]}")

    # Example StatsD integration:
    # :statsd.increment(name, value, tags: format_tags(metadata))

    # Example Prometheus integration:
    # case type do
    #   :counter -> Prometheus.Counter.inc(name, value)
    #   :histogram -> Prometheus.Histogram.observe(name, value)
    #   :gauge -> Prometheus.Gauge.set(name, value)
    # end
  end
end
