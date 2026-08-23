defmodule ReactiveProxy.Telemetry.RoutingRulesHandler do
  @moduledoc """
  Telemetry handler for routing rules metrics.
  Tracks performance metrics for rule evaluation, caching, and transformations.
  """

  require Logger

  @doc """
  Attaches telemetry handlers for routing rules events.
  """
  def setup do
    events = [
      # Rule application events
      [:reactive_proxy, :routing_rules, :apply, :start],
      [:reactive_proxy, :routing_rules, :apply, :stop],
      [:reactive_proxy, :routing_rules, :apply, :error],

      # Cache events
      [:reactive_proxy, :routing_rules, :cache, :hit],
      [:reactive_proxy, :routing_rules, :cache, :miss],

      # Evaluation-mode cache (stale-while-revalidate) lifecycle
      [:reactive_proxy, :routing_rules, :eval_mode, :refresh_scheduled],
      [:reactive_proxy, :routing_rules, :eval_mode, :refreshed],
      [:reactive_proxy, :routing_rules, :eval_mode, :refresh_failed],

      # Matching and transformation events
      [:reactive_proxy, :routing_rules, :match],
      [:reactive_proxy, :routing_rules, :transform],
      [:reactive_proxy, :routing_rules, :response_transform]
    ]

    :telemetry.attach_many(
      "reactive-proxy-routing-rules-handler",
      events,
      &__MODULE__.handle_event/4,
      nil
    )
  end

  @doc """
  Handles telemetry events for routing rules.
  """
  def handle_event(
        [:reactive_proxy, :routing_rules, :apply, :start],
        _measurements,
        metadata,
        _config
      ) do
    Logger.debug(
      "Starting routing rules evaluation for tenant #{metadata.tenant_id}, " <>
        "method: #{metadata.request_method}, host: #{metadata.request_host}"
    )
  end

  def handle_event(
        [:reactive_proxy, :routing_rules, :apply, :stop],
        measurements,
        metadata,
        _config
      ) do
    duration_ms = measurements.duration / 1000

    if duration_ms > 10 do
      Logger.warning(
        "Slow routing rule evaluation: #{Float.round(duration_ms, 2)}ms, " <>
          "tenant: #{metadata.tenant_id}, " <>
          "matched: #{measurements.rules_matched}"
      )
    else
      Logger.debug(
        "Routing rules applied in #{Float.round(duration_ms, 2)}ms, " <>
          "matched: #{measurements.rules_matched}, " <>
          "transformed: #{measurements.transformed}"
      )
    end

    # Report metrics to monitoring system
    report_metric(:histogram, "routing_rules.apply.duration", duration_ms, metadata)
    report_metric(:counter, "routing_rules.apply.count", 1, metadata)

    if measurements.rules_matched > 0 do
      report_metric(:counter, "routing_rules.matches.count", 1, metadata)
    end
  end

  def handle_event(
        [:reactive_proxy, :routing_rules, :apply, :error],
        measurements,
        metadata,
        _config
      ) do
    Logger.error(
      "Routing rules error for tenant #{metadata.tenant_id}: #{metadata.error}, " <>
        "duration: #{measurements.duration / 1000}ms"
    )

    report_metric(:counter, "routing_rules.errors.count", 1, metadata)
  end

  def handle_event(
        [:reactive_proxy, :routing_rules, :cache, cache_result],
        measurements,
        metadata,
        _config
      ) do
    duration_us = measurements.duration

    Logger.debug(
      "Routing rules cache #{cache_result} for tenant #{metadata.tenant_id}, " <>
        "rules: #{measurements.rules_count}, duration: #{duration_us}μs"
    )

    report_metric(:counter, "routing_rules.cache.#{cache_result}", 1, metadata)
    report_metric(:histogram, "routing_rules.cache.duration", duration_us, metadata)
  end

  def handle_event(
        [:reactive_proxy, :routing_rules, :eval_mode, :refresh_scheduled],
        measurements,
        metadata,
        _config
      ) do
    Logger.debug(
      "Evaluation mode refresh scheduled for tenant #{metadata.tenant_id} " <>
        "(entry age #{measurements.age}ms)"
    )

    report_metric(:counter, "routing_rules.eval_mode.refresh_scheduled", 1, metadata)
  end

  def handle_event(
        [:reactive_proxy, :routing_rules, :eval_mode, :refreshed],
        measurements,
        metadata,
        _config
      ) do
    Logger.debug(
      "Evaluation mode refreshed for tenant #{metadata.tenant_id}: " <>
        "#{inspect(metadata.mode)} (committed=#{measurements.committed})"
    )

    report_metric(:counter, "routing_rules.eval_mode.refreshed", 1, metadata)
  end

  def handle_event(
        [:reactive_proxy, :routing_rules, :eval_mode, :refresh_failed],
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

    report_metric(:counter, "routing_rules.eval_mode.refresh_failed", 1, metadata)
  end

  def handle_event(
        [:reactive_proxy, :routing_rules, :match],
        measurements,
        metadata,
        _config
      ) do
    duration_ms = measurements.duration / 1000

    if duration_ms > 5 do
      Logger.warning(
        "Slow rule matching: #{Float.round(duration_ms, 2)}ms, " <>
          "evaluated: #{measurements.rules_evaluated}, " <>
          "matched: #{measurements.rules_matched}"
      )
    end

    report_metric(:histogram, "routing_rules.match.duration", duration_ms, metadata)
    report_metric(:gauge, "routing_rules.match.evaluated", measurements.rules_evaluated, metadata)
    report_metric(:gauge, "routing_rules.match.matched", measurements.rules_matched, metadata)
  end

  def handle_event(
        [:reactive_proxy, :routing_rules, :transform],
        measurements,
        metadata,
        _config
      ) do
    duration_ms = measurements.duration / 1000

    # Handle both single rule_name and multiple rule_names
    rule_names = Map.get(metadata, :rule_names, [Map.get(metadata, :rule_name)])
    rule_ids = Map.get(metadata, :rule_ids, [Map.get(metadata, :rule_id)])

    rule_info =
      if length(rule_names) == 1 do
        "#{List.first(rule_names)} (#{List.first(rule_ids)})"
      else
        "#{length(rule_names)} rules"
      end

    Logger.debug(
      "Rule transformation applied: #{rule_info}, " <>
        "transformations: #{measurements.transformations_count}, " <>
        "duration: #{Float.round(duration_ms, 2)}ms"
    )

    report_metric(:histogram, "routing_rules.transform.duration", duration_ms, metadata)
    report_metric(:counter, "routing_rules.transform.count", 1, metadata)
  end

  def handle_event(
        [:reactive_proxy, :routing_rules, :response_transform],
        measurements,
        metadata,
        _config
      ) do
    duration_ms = measurements.duration / 1000

    if measurements.transformed do
      Logger.debug(
        "Response transformation applied for request #{metadata.request_id}, " <>
          "transformations: #{measurements.transformations_count}, " <>
          "duration: #{Float.round(duration_ms, 2)}ms"
      )
    end

    report_metric(:histogram, "routing_rules.response_transform.duration", duration_ms, metadata)

    if measurements.transformed do
      report_metric(:counter, "routing_rules.response_transform.count", 1, metadata)
    end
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
