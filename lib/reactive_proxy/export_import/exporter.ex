defmodule ReactiveProxy.ExportImport.Exporter do
  @moduledoc """
  Serializes Tests, Rules, and Tenant Settings to YAML format.
  """

  require Logger

  alias ReactiveProxy.ExportImport.Format

  @inline_threshold 64 * 1024

  @doc """
  Export a Test resource to a YAML-ready map.

  `bodies:` decides how a body that cannot sit in YAML as plain text travels:

  - `:inline` (the default, for a single-file export) — text bodies of any
    size stay inline, a binary body is inlined base64-encoded and marked
    `"body_encoding" => "base64"`. The file is self-contained.
  - `:ref` (the archive) — a text body over #{div(@inline_threshold, 1024)} KB
    and every binary body become a `body_ref` to a `bodies/<sha256>.bin`
    sidecar the archive carries (see `extract_body/2`).

  A single-file export must never carry a `body_ref`: there is no sidecar to
  resolve it against, and the importer would land the test without its body.
  """
  def export_test(%{} = test, opts \\ []) do
    bodies = Keyword.get(opts, :bodies, :inline)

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
    |> maybe_add_request(test, bodies)
    |> maybe_add_response(test, bodies)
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
      "metadata" => export_map(rule.metadata),
      "labels" => export_map(rule.labels)
    }
  end

  @doc """
  Export Tenant settings to a YAML-ready map grouped by category.

  Every field in `ReactiveProxy.Accounts.Tenant.settings_field_groups/0` lands
  in exactly one section, except the identity pair `name` and `disabled`:
  importing those would rename or disable the destination tenant, which is not
  a setting an operator carries between instances. A guard test
  (`settings_coverage_test.exs`) walks the Tenant's field groups and fails on
  any field no section carries, so a setting added to the resource cannot be
  dropped from the export silently.

  Sections are additive and each one is optional on import: the importer treats
  a missing block as "no statement about those fields", so an export written
  before a section existed still imports unchanged. The section-to-action
  pairing lives in `ReactiveProxy.ExportImport.Importer`; note that `ssl` is
  imported through the protocol action and `redaction` through the masking
  action, and that `storage` mixes retention-owned caps with buffer tuning
  (the importer splits it by owning action).
  """
  def export_settings(%{} = tenant) do
    %{
      "format_version" => Format.current_version(),
      "resource_type" => "tenant_settings",
      "recording" => recording_section(tenant),
      "protocol" => %{
        "outbound_protocol_preference" => atom_to_string(tenant.outbound_protocol_preference),
        "inbound_protocol_preference" => atom_to_string(tenant.inbound_protocol_preference),
        "websocket_enabled" => tenant.websocket_enabled,
        # nil means "not set, use the default" for the allow-lists; it must
        # not be flattened to [] — an empty allow-list refuses every protocol.
        "allowed_inbound_protocols" => atoms_to_strings(tenant.allowed_inbound_protocols),
        "allowed_outbound_protocols" => atoms_to_strings(tenant.allowed_outbound_protocols),
        "protocol_bridging" => atom_to_string(tenant.protocol_bridging),
        "allowed_protocol_bridges" => atoms_to_strings(tenant.allowed_protocol_bridges),
        "retry_policy" => atom_to_string(tenant.retry_policy),
        "enable_response_decompression" => tenant.enable_response_decompression,
        "body_inspect_max_bytes" => tenant.body_inspect_max_bytes,
        "streaming_bridge_h2_to_h1" => atom_to_string(tenant.streaming_bridge_h2_to_h1),
        "streaming_bridge_h1_to_h2" => atom_to_string(tenant.streaming_bridge_h1_to_h2),
        "bridge_refusal_action" => atom_to_string(tenant.bridge_refusal_action)
      },
      "ssl" => ssl_section(tenant),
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
        "rate_limit_websocket_per_month" => tenant.rate_limit_websocket_per_month,
        "rate_limit_persist_second" => tenant.rate_limit_persist_second,
        "rate_limit_persist_minute" => tenant.rate_limit_persist_minute,
        "rate_limit_persist_hour" => tenant.rate_limit_persist_hour,
        "rate_limit_persist_day" => tenant.rate_limit_persist_day,
        "rate_limit_persist_week" => tenant.rate_limit_persist_week,
        "rate_limit_persist_month" => tenant.rate_limit_persist_month
      },
      "pool" => %{
        "http1_pool_timeout_ms" => tenant.http1_pool_timeout_ms,
        "http1_idle_timeout_ms" => tenant.http1_idle_timeout_ms,
        "http2_max_connections_per_host" => tenant.http2_max_connections_per_host,
        "http2_busy_threshold" => tenant.http2_busy_threshold,
        "http2_fallback_to_http1" => tenant.http2_fallback_to_http1,
        "http2_idle_timeout_ms" => tenant.http2_idle_timeout_ms,
        "read_timeout_ms" => tenant.read_timeout_ms,
        "inbound_body_min_rate_bytes_per_sec" => tenant.inbound_body_min_rate_bytes_per_sec,
        "inbound_http2_max_concurrent_streams" => tenant.inbound_http2_max_concurrent_streams,
        "streaming_h1_pool_size" => tenant.streaming_h1_pool_size,
        "upstream_connect_timeout_ms" => tenant.upstream_connect_timeout_ms
      },
      "masking" => masking_section(tenant),
      # Redaction is destructive at record time: the source destroyed these
      # values before storing anything. Its own block keeps that visible to an
      # operator reading the file; the importer feeds it to the same masking
      # action as the block above.
      "redaction" => redaction_section(tenant),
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
        "compiled_versions_to_keep" => tenant.compiled_versions_to_keep,
        "body_max_size_bytes" => tenant.body_max_size_bytes,
        "websocket_max_body_size_bytes" => tenant.websocket_max_body_size_bytes
      },
      "monitor" => %{
        "monitor_max_scan_rows" => tenant.monitor_max_scan_rows
      },
      "connection_quota" => %{
        "max_concurrent_connections" => tenant.max_concurrent_connections
      },
      "testing" => testing_section(tenant),
      "reverse_proxy" => %{
        "reverse_proxy_enabled" => tenant.reverse_proxy_enabled,
        "max_reverse_sites" => tenant.max_reverse_sites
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

  defp recording_section(tenant) do
    %{
      "recording_mode" => atom_to_string(tenant.recording_mode),
      "recorded_hosts" => tenant.recorded_hosts || [],
      "ignored_hosts" => tenant.ignored_hosts || [],
      "save_large_payload_to_file_domains" => tenant.save_large_payload_to_file_domains || []
    }
  end

  defp ssl_section(tenant) do
    %{
      "ssl_verification_mode" => atom_to_string(tenant.ssl_verification_mode),
      "ssl_skip_verification_hostnames" => tenant.ssl_skip_verification_hostnames || []
    }
  end

  defp masking_section(tenant) do
    %{
      "mask_headers" => tenant.mask_headers || [],
      "mask_query_params" => tenant.mask_query_params || [],
      "mask_body_patterns" => tenant.mask_body_patterns || [],
      "allow_filter_on_masked_data" => tenant.allow_filter_on_masked_data
    }
  end

  defp redaction_section(tenant) do
    %{
      "redaction_enabled" => tenant.redaction_enabled,
      "redact_headers" => tenant.redact_headers || [],
      "redact_query_params" => tenant.redact_query_params || [],
      "redact_body_patterns" => tenant.redact_body_patterns || []
    }
  end

  defp testing_section(tenant) do
    %{
      "strip_mock_response_headers" => tenant.strip_mock_response_headers || [],
      "default_test_organize_by" => tenant.default_test_organize_by || [],
      "auto_mock_create_enabled" => tenant.auto_mock_create_enabled,
      "auto_mock_update_enabled" => tenant.auto_mock_update_enabled,
      "auto_mock_delete_enabled" => tenant.auto_mock_delete_enabled,
      "ignored_diff_patterns" => export_map(tenant.ignored_diff_patterns),
      "assertion_ignored_field_patterns" => tenant.assertion_ignored_field_patterns || [],
      "staleness_sample_size" => tenant.staleness_sample_size,
      "staleness_similarity_threshold" => tenant.staleness_similarity_threshold,
      "staleness_window_hours" => tenant.staleness_window_hours,
      "staleness_check_interval_hours" => tenant.staleness_check_interval_hours,
      "staleness_max_pending_candidates" => tenant.staleness_max_pending_candidates
    }
  end

  # Atom-typed settings travel as strings; Ash casts them back on import. nil
  # stays nil so "unset, use the default" survives the round-trip.
  defp atom_to_string(nil), do: nil
  defp atom_to_string(atom) when is_atom(atom), do: Atom.to_string(atom)

  defp atoms_to_strings(nil), do: nil
  defp atoms_to_strings(atoms) when is_list(atoms), do: Enum.map(atoms, &atom_to_string/1)

  defp maybe_add_request(map, test, bodies) do
    request = %{}

    request =
      if test.request_content_type,
        do: Map.put(request, "content_type", test.request_content_type),
        else: request

    request = put_exported_body(request, test, :request, bodies)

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

  defp maybe_add_response(map, test, bodies) do
    response = %{
      "status_code" => test.status_code,
      "delay_ms" => test.response_delay_ms || 0
    }

    response =
      if test.response_content_type,
        do: Map.put(response, "content_type", test.response_content_type),
        else: response

    response =
      if test.response_content_encoding,
        do: Map.put(response, "content_encoding", test.response_content_encoding),
        else: response

    response =
      if test.response_headers && map_size(test.response_headers) > 0,
        do: Map.put(response, "headers", test.response_headers),
        else: response

    response = put_exported_body(response, test, :response, bodies)

    Map.put(map, "response", response)
  end

  # Raw bytes cannot be embedded in YAML, so a binary body is either
  # base64-encoded in place (single file) or referenced (archive); the
  # "body_encoding" mark tells the importer which, and that the binary
  # attribute is the target. Text bodies inline, except that the archive
  # references them above the threshold to keep its YAML readable.
  defp put_exported_body(section_map, test, side, bodies) do
    case {effective_body(test, side), bodies} do
      {nil, _} ->
        section_map

      {{:text, ""}, _} ->
        section_map

      {{:text, body}, :inline} ->
        Map.put(section_map, "body", body)

      {{:text, body}, :ref} ->
        {body_value, _bodies} = extract_body(body, :text)
        if body_value, do: Map.put(section_map, "body", body_value), else: section_map

      {{:binary, body}, :inline} ->
        section_map
        |> Map.put("body", Base.encode64(body))
        |> Map.put("body_encoding", "base64")

      {{:binary, body}, :ref} ->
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

    # Off is a deliberate bad-auth probe; it must not come back on.
    probe = Map.put(probe, "use_host_auth", test.use_host_auth != false)

    if map_size(probe) > 0, do: Map.put(map, "probe", probe), else: map
  end

  defp maybe_add_probe_fields(map, _test), do: map
end
