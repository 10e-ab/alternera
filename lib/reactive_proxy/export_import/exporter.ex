defmodule ReactiveProxy.ExportImport.Exporter do
  @moduledoc """
  Serializes Tests, Rules, and Tenant Settings to YAML format.
  """

  require Logger

  alias ReactiveProxy.ExportImport.Format

  @inline_threshold 64 * 1024

  @doc "Export a Test resource to a YAML-ready map."
  def export_test(%{} = test) do
    base = %{
      "format_version" => Format.current_version(),
      "resource_type" => "test",
      "id" => test.id,
      "name" => test.name,
      "type" => to_string(test.type),
      "description" => test.description,
      "priority" => test.priority,
      "enabled" => test.enabled,
      "labels" => export_map(test.labels),
      "conditions" => export_map(test.conditions),
      "assertions" => export_map(test.assertions),
      "similarity_config" => export_map(test.similarity_config),
      "url_pattern_config" => export_map(test.url_pattern_config),
      "ignored_diff_patterns" => export_map(test.ignored_diff_patterns)
    }

    base
    |> maybe_add_request(test)
    |> maybe_add_response(test)
    |> maybe_add_probe_fields(test)
  end

  @doc "Export a RoutingRule resource to a YAML-ready map."
  def export_rule(%{} = rule) do
    %{
      "format_version" => Format.current_version(),
      "resource_type" => "routing_rule",
      "id" => rule.id,
      "name" => rule.name,
      "description" => rule.description,
      "host_pattern" => rule.host_pattern,
      "priority" => rule.priority,
      "enabled" => rule.enabled,
      "continue" => rule.continue,
      "conditions" => rule.conditions || [],
      "request_transformations" => rule.request_transformations || [],
      "response_transformations" => rule.response_transformations || [],
      "metadata" => export_map(rule.metadata)
    }
  end

  @doc "Export Tenant settings to a YAML-ready map grouped by category."
  def export_settings(%{} = tenant) do
    %{
      "format_version" => Format.current_version(),
      "resource_type" => "tenant_settings",
      "recording" => %{
        "recording_mode" => to_string(tenant.recording_mode),
        "recorded_hosts" => tenant.recorded_hosts || [],
        "ignored_hosts" => tenant.ignored_hosts || [],
        "save_large_payload_to_file_domains" => tenant.save_large_payload_to_file_domains || []
      },
      "protocol" => %{
        "outbound_protocol_preference" => to_string(tenant.outbound_protocol_preference),
        "inbound_protocol_preference" => to_string(tenant.inbound_protocol_preference),
        "websocket_enabled" => tenant.websocket_enabled,
        "protocol_bridging" => tenant.protocol_bridging,
        "enable_response_decompression" => tenant.enable_response_decompression
      },
      "ssl" => %{
        "ssl_verification_mode" => to_string(tenant.ssl_verification_mode),
        "ssl_skip_verification_hostnames" => tenant.ssl_skip_verification_hostnames || []
      },
      "rate_limits" => %{
        "rate_limit_enabled" => tenant.rate_limit_enabled,
        "rate_limit_http_per_second" => tenant.rate_limit_http_per_second,
        "rate_limit_http_per_minute" => tenant.rate_limit_http_per_minute,
        "rate_limit_http_per_hour" => tenant.rate_limit_http_per_hour,
        "rate_limit_http_per_day" => tenant.rate_limit_http_per_day,
        "rate_limit_http_per_week" => tenant.rate_limit_http_per_week,
        "rate_limit_http_per_month" => tenant.rate_limit_http_per_month,
        "rate_limit_websocket_per_second" => tenant.rate_limit_websocket_per_second,
        "rate_limit_websocket_per_minute" => tenant.rate_limit_websocket_per_minute,
        "rate_limit_websocket_per_hour" => tenant.rate_limit_websocket_per_hour,
        "rate_limit_websocket_per_day" => tenant.rate_limit_websocket_per_day,
        "rate_limit_websocket_per_week" => tenant.rate_limit_websocket_per_week,
        "rate_limit_websocket_per_month" => tenant.rate_limit_websocket_per_month
      },
      "pool" => %{
        "http1_pool_size" => tenant.http1_pool_size,
        "http1_pool_timeout_ms" => tenant.http1_pool_timeout_ms,
        "http1_idle_timeout_ms" => tenant.http1_idle_timeout_ms,
        "http2_max_connections_per_host" => tenant.http2_max_connections_per_host,
        "http2_busy_threshold" => tenant.http2_busy_threshold,
        "http2_call_timeout_ms" => tenant.http2_call_timeout_ms,
        "http2_queue_timeout_ms" => tenant.http2_queue_timeout_ms,
        "http2_fallback_to_http1" => tenant.http2_fallback_to_http1,
        "http2_idle_timeout_ms" => tenant.http2_idle_timeout_ms,
        "read_timeout_ms" => tenant.read_timeout_ms,
        "inbound_body_min_rate_bytes_per_sec" => tenant.inbound_body_min_rate_bytes_per_sec,
        "upstream_connect_timeout_ms" => tenant.upstream_connect_timeout_ms
      },
      "masking" => %{
        "mask_headers" => tenant.mask_headers || [],
        "mask_query_params" => tenant.mask_query_params || [],
        "mask_body_patterns" => tenant.mask_body_patterns || [],
        "allow_filter_on_masked_data" => tenant.allow_filter_on_masked_data
      },
      "retention" => %{
        "http_exchanges_retention" => tenant.http_exchanges_retention,
        "websocket_sessions_retention" => tenant.websocket_sessions_retention,
        "rule_executions_retention" => tenant.rule_executions_retention,
        "test_executions_retention" => tenant.test_executions_retention,
        "passthrough_stats_retention" => tenant.passthrough_stats_retention,
        "certificate_errors_retention" => tenant.certificate_errors_retention,
        "performance_metrics_retention" => tenant.performance_metrics_retention,
        "inbound_connections_retention" => tenant.inbound_connections_retention,
        "outbound_connections_retention" => tenant.outbound_connections_retention
      },
      "storage" => %{
        "max_http_exchanges_storage_mb" => tenant.max_http_exchanges_storage_mb,
        "max_websocket_messages_storage_mb" => tenant.max_websocket_messages_storage_mb,
        "cleanup_interval_hours" => tenant.cleanup_interval_hours,
        "compiled_versions_to_keep" => tenant.compiled_versions_to_keep
      },
      "connection_quota" => %{
        "max_concurrent_connections" => tenant.max_concurrent_connections
      }
    }
  end

  @doc "Convert a map to a YAML string."
  def to_yaml(map) when is_map(map) do
    case Ymlr.document(map) do
      {:ok, yaml} ->
        yaml

      {:error, reason} ->
        Logger.error("Failed to generate YAML: #{inspect(reason)}")
        raise "Failed to generate YAML: #{inspect(reason)}"
    end
  end

  @doc """
  Returns `{body_data, bodies_map}` where body_data is either the inline body
  or a body_ref string, and bodies_map contains any referenced binary bodies.
  """
  def extract_body(nil, _type), do: {nil, %{}}
  def extract_body("", _type), do: {nil, %{}}

  def extract_body(body, :text) when is_binary(body) do
    if byte_size(body) > @inline_threshold do
      hash = body_hash(body)
      {%{"body_ref" => "sha256:#{hash}"}, %{hash => body}}
    else
      {body, %{}}
    end
  end

  def extract_body(body, :binary) when is_binary(body) do
    hash = body_hash(body)
    {%{"body_ref" => "sha256:#{hash}"}, %{hash => body}}
  end

  def body_hash(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  @doc """
  Returns a test's effective body for one side (`:response` | `:request`) as
  `{kind, body}` with kind `:text` or `:binary`, or nil when there is none.

  Handles all storage variants: inline text, inline binary, and file-stored
  (read back from disk; file content that is not valid UTF-8 is treated as
  binary so it is never inlined into YAML).
  """
  def effective_body(test, :response) do
    effective_body_from(
      test.response_storage_type,
      test.response_text_body,
      test.response_binary_body,
      test.response_body_file_path,
      test
    )
  end

  def effective_body(test, :request) do
    effective_body_from(
      test.request_storage_type,
      test.request_text_body,
      test.request_binary_body,
      test.request_body_file_path,
      test
    )
  end

  @doc "The effective response body content only, regardless of kind."
  def effective_response_body(test) do
    case effective_body(test, :response) do
      {_kind, body} -> body
      nil -> nil
    end
  end

  @doc "The effective request body content only, regardless of kind."
  def effective_request_body(test) do
    case effective_body(test, :request) do
      {_kind, body} -> body
      nil -> nil
    end
  end

  # Prefer the stamped storage type — it is what TestExecutor serves, and the
  # update hooks never clear the other body attributes, so a record can carry
  # e.g. stale inline text alongside storage_type :file. Fall back to
  # presence-based detection for unstamped/legacy records.
  defp effective_body_from(storage_type, text, binary, path, test) do
    stamped_body(storage_type, text, binary, path, test) ||
      fallback_body(text, binary, path, test)
  end

  defp stamped_body(:inline_text, text, _binary, _path, _test)
       when is_binary(text) and text != "",
       do: {:text, text}

  defp stamped_body(:inline_binary, _text, binary, _path, _test)
       when is_binary(binary) and binary != "",
       do: {:binary, binary}

  defp stamped_body(:file, _text, _binary, path, test) when is_binary(path),
    do: read_stored_body_kind(path, test)

  defp stamped_body(_storage_type, _text, _binary, _path, _test), do: nil

  defp fallback_body(text, binary, path, test) do
    cond do
      is_binary(text) and text != "" ->
        {:text, text}

      is_binary(binary) and binary != "" ->
        {:binary, binary}

      is_binary(path) ->
        read_stored_body_kind(path, test)

      true ->
        nil
    end
  end

  defp read_stored_body_kind(path, test) do
    case read_stored_body(path, test) do
      nil -> nil
      body -> {if(String.valid?(body), do: :text, else: :binary), body}
    end
  end

  defp read_stored_body(path, test) do
    case ReactiveProxy.BodyStorage.retrieve_body(%{storage_type: :file, file_path: path}) do
      {:ok, body} ->
        body

      {:error, reason} ->
        Logger.error(
          "Failed to read file-stored body for test #{inspect(test.name)} at #{path}: #{inspect(reason)}"
        )

        nil
    end
  end

  # Private helpers

  defp export_map(nil), do: %{}
  defp export_map(map) when is_map(map), do: map
  defp export_map(other), do: other

  defp maybe_add_request(map, test) do
    request = %{}

    request =
      if test.request_content_type,
        do: Map.put(request, "content_type", test.request_content_type),
        else: request

    request = put_exported_body(request, test, :request)

    request =
      if test.request_headers && map_size(test.request_headers) > 0,
        do: Map.put(request, "headers", test.request_headers),
        else: request

    request =
      if test.query_params && map_size(test.query_params) > 0,
        do: Map.put(request, "query_params", test.query_params),
        else: request

    if map_size(request) > 0, do: Map.put(map, "request", request), else: map
  end

  defp maybe_add_response(map, test) do
    response = %{
      "status_code" => test.status_code,
      "delay_ms" => test.response_delay_ms || 0
    }

    response =
      if test.response_content_type,
        do: Map.put(response, "content_type", test.response_content_type),
        else: response

    response =
      if test.response_headers && map_size(test.response_headers) > 0,
        do: Map.put(response, "headers", test.response_headers),
        else: response

    response = put_exported_body(response, test, :response)

    Map.put(map, "response", response)
  end

  # Text bodies inline (or body_ref above the threshold); binary bodies always
  # go via body_ref — raw bytes cannot be embedded in YAML — and are marked
  # with "body_encoding" so the importer targets the binary attribute.
  defp put_exported_body(section_map, test, side) do
    case effective_body(test, side) do
      nil ->
        section_map

      {:text, body} ->
        {body_value, _bodies} = extract_body(body, :text)
        if body_value, do: Map.put(section_map, "body", body_value), else: section_map

      {:binary, body} ->
        {body_value, _bodies} = extract_body(body, :binary)

        section_map
        |> Map.put("body", body_value)
        |> Map.put("body_encoding", "binary")
    end
  end

  defp maybe_add_probe_fields(map, %{type: :probe} = test) do
    probe = %{}

    probe =
      if test.target_url, do: Map.put(probe, "target_url", test.target_url), else: probe

    probe =
      if test.target_method,
        do: Map.put(probe, "target_method", test.target_method),
        else: probe

    probe = Map.put(probe, "timeout_ms", test.timeout_ms || 30_000)

    probe =
      if test.cron_schedule,
        do: Map.put(probe, "cron_schedule", test.cron_schedule),
        else: probe

    probe = Map.put(probe, "schedule_enabled", test.schedule_enabled || false)

    if map_size(probe) > 0, do: Map.put(map, "probe", probe), else: map
  end

  defp maybe_add_probe_fields(map, _test), do: map
end
