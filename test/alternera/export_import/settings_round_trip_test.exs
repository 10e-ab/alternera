defmodule Alternera.ExportImport.SettingsRoundTripTest do
  @moduledoc """
  Exports every tenant setting from one tenant and imports it into another;
  the destination must end up equal on every field the export carries.

  This guards the importer's section-to-action pairing, which the coverage
  test cannot see: the "ssl" block used to be exported and never imported,
  and the redaction rules were dropped with the masking block. The fixture
  below is checked against `Tenant.settings_fields/0`, so a new field must be
  given a non-default value here before the suite goes green again.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.Tenant
  alias Alternera.ExportImport.{Exporter, Importer}
  alias Alternera.TestHelpers

  @identity [:name, :disabled]

  # One non-default, validation-legal value per settings field.
  @source_values %{
    # masking + redaction
    mask_headers: ["x-mask-me"],
    mask_query_params: ["session"],
    mask_body_patterns: ["card=\\d+"],
    allow_filter_on_masked_data: true,
    assistant_data_access: :masked,
    redaction_enabled: true,
    redact_headers: ["authorization"],
    redact_query_params: ["api_key"],
    redact_body_patterns: ["password=\\w+"],
    # recording
    recording_mode: :record_selected,
    database_outage_policy: :spool,
    spool_full_policy: :refuse,
    recorded_hosts: ["api.example.com"],
    ignored_hosts: ["cdn.example.com"],
    save_large_payload_to_file_domains: ["files.example.com"],
    websocket_close_on_recording_stop: true,
    pipeline_calls_send_traceparent: true,
    correlation_header: "x-correlation-id",
    # protocol + ssl
    outbound_protocol_preference: :http2,
    inbound_protocol_preference: :http2,
    websocket_enabled: true,
    allowed_inbound_protocols: [:http1, :h2],
    allowed_outbound_protocols: [:http1, :h2c],
    protocol_bridging: :explicit,
    allowed_protocol_bridges: [:http1_h2c],
    retry_policy: :idempotent,
    enable_response_decompression: false,
    ssl_verification_mode: :verify_none,
    ssl_skip_verification_hostnames: ["*.internal.example.com"],
    trusted_roots_dropped_policy: :disable,
    key_exchange_upstream: :require,
    key_exchange_upstream_report_only: false,
    key_exchange_client: :require,
    key_exchange_client_report_only: false,
    minimum_tls_version: :tls13,
    key_exchange_exceptions: [
      %{
        "pattern" => "legacy.example.com",
        "direction" => "upstream",
        "setting" => "allow_classical",
        "reason" => "Old appliance"
      }
    ],
    body_inspect_max_bytes: 4096,
    body_matching_enabled: true,
    body_transformations_enabled: true,
    body_match_max_bytes: 4096,
    spool_threshold_bytes: 131_072,
    script_cache_max_entries: 512,
    pipeline_error_detail: :full,
    streaming_bridge_h2_to_h1: :force_on,
    streaming_bridge_h1_to_h2: :disabled,
    bridge_refusal_action: :retry_on_h1,
    # retention + cleanup
    http_exchanges_retention: 2,
    websocket_sessions_retention: 3,
    pipeline_executions_retention: 5,
    test_executions_retention: 6,
    passthrough_stats_retention: 7,
    certificate_errors_retention: 8,
    performance_metrics_retention: 9,
    inbound_connections_retention: 10,
    outbound_connections_retention: 11,
    cleanup_interval_hours: 12,
    compiled_versions_to_keep: 3,
    # rate limits
    rate_limit_enabled: true,
    rate_limit_http_per_second: 10,
    rate_limit_http_per_minute: 100,
    rate_limit_http_per_hour: 1_000,
    rate_limit_http_per_day: 10_000,
    rate_limit_http_per_week: 50_000,
    rate_limit_http_per_month: 100_000,
    rate_limit_websocket_per_second: 20,
    rate_limit_websocket_per_minute: 200,
    rate_limit_websocket_per_hour: 2_000,
    rate_limit_websocket_per_day: 20_000,
    rate_limit_websocket_per_week: 60_000,
    rate_limit_websocket_per_month: 200_000,
    rate_limit_persist_second: true,
    rate_limit_persist_minute: true,
    rate_limit_persist_hour: true,
    rate_limit_persist_day: true,
    rate_limit_persist_week: true,
    rate_limit_persist_month: true,
    # pool
    http1_pool_timeout_ms: 7_000,
    http1_idle_timeout_ms: 70_000,
    http2_max_connections_per_host: 3,
    http2_busy_threshold: 0.5,
    http2_fallback_to_http1: false,
    http2_idle_timeout_ms: 90_000,
    read_timeout_ms: 45_000,
    inbound_body_min_rate_bytes_per_sec: 750,
    inbound_http2_max_concurrent_streams: 64,
    streaming_h1_pool_size: 9,
    upstream_connect_timeout_ms: 5_000,
    # storage tuning
    body_max_size_bytes: 100_000,
    websocket_max_body_size_bytes: 200_000,
    # monitor
    monitor_max_scan_rows: 250_000,
    search_sort_row_threshold: 50_000,
    # store
    store_default_ttl_seconds: 600,
    store_max_entries: 5_000,
    store_max_value_bytes: 2_048,
    store_tenant_max_bytes: 2_097_152,
    store_tenant_max_entries: 50_000,
    cache_max_body_bytes: 1_000_000,
    cache_spill_threshold_bytes: 100_000,
    cache_wait_ms: 2_500,
    # triggers
    max_trigger_runs: 7,
    # async
    max_async_runs: 12,
    # connection quota
    max_concurrent_connections: 321,
    # testing
    strip_mock_response_headers: ["x-strip"],
    default_test_organize_by: ["host"],
    auto_mock_create_enabled: false,
    auto_mock_update_enabled: false,
    auto_mock_delete_enabled: false,
    mock_staleness_enabled: false,
    pipeline_test_staleness_enabled: false,
    ignored_diff_patterns: %{"ignored_paths" => ["$.updated_at"]},
    assertion_ignored_field_patterns: [%{"path" => "$.created_date", "reason" => "volatile"}],
    staleness_sample_size: 20,
    staleness_similarity_threshold: 0.9,
    staleness_window_hours: 48,
    staleness_check_interval_hours: 8,
    staleness_max_pending_candidates: 15,
    # tree views
    default_pipeline_organize_by: ["app", "endpoint"],
    default_search_organize_by: ["host", "status"],
    # reverse proxy
    reverse_proxy_enabled: true,
    max_reverse_sites: 3,
    access_token_lifetime_s: 900
  }

  test "the fixture names every Tenant settings field exactly once" do
    expected = Enum.sort(Tenant.settings_fields() -- @identity)
    fixture = Enum.sort(Map.keys(@source_values))

    assert expected -- fixture == [],
           "settings fields without a round-trip value: #{inspect(expected -- fixture)}"

    assert fixture -- expected == [],
           "round-trip values for fields that are not settings: #{inspect(fixture -- expected)}"
  end

  test "every exported setting lands on the destination tenant" do
    source = configured_source()
    destination = TestHelpers.create_tenant()

    yaml = source |> Exporter.export_settings() |> Exporter.to_yaml()

    assert {:ok, results} = Importer.apply_import(yaml, destination.id, :update_existing)
    assert results.settings.updated >= 1
    assert results.settings.failed == 0

    reloaded = Ash.get!(Tenant, destination.id, authorize?: false)

    mismatched =
      for field <- Tenant.settings_fields() -- @identity,
          Map.fetch!(reloaded, field) != Map.fetch!(source, field),
          do: {field, expected: Map.fetch!(source, field), got: Map.fetch!(reloaded, field)}

    assert mismatched == []
    # Identity is the destination's own.
    assert reloaded.name == destination.name
  end

  test "an export without the newer blocks leaves those settings untouched" do
    # A destination configured beyond the defaults in each of the four groups
    # that older exports do not carry.
    {:ok, destination} =
      Ash.update(
        TestHelpers.create_tenant(),
        %{
          redaction_enabled: true,
          redact_headers: ["authorization"],
          monitor_max_scan_rows: 250_000,
          staleness_sample_size: 20,
          auto_mock_create_enabled: false,
          max_reverse_sites: 3,
          ssl_verification_mode: :verify_none
        },
        action: :update,
        authorize?: false
      )

    # An export written before the redaction, monitor, testing and
    # reverse_proxy blocks existed: same shape as today's, minus those keys.
    legacy =
      TestHelpers.create_tenant()
      |> Exporter.export_settings()
      |> Map.drop(["redaction", "monitor", "testing", "reverse_proxy"])
      |> put_in(["masking", "mask_headers"], ["x-from-export"])
      |> put_in(["ssl", "ssl_verification_mode"], "verify_peer")

    assert {:ok, _results} =
             Importer.apply_import(Exporter.to_yaml(legacy), destination.id, :update_existing)

    reloaded = Ash.get!(Tenant, destination.id, authorize?: false)

    # Blocks that were present applied — masking and ssl included.
    assert reloaded.mask_headers == ["x-from-export"]
    assert reloaded.ssl_verification_mode == :verify_peer

    # Blocks that were absent made no statement.
    assert reloaded.redaction_enabled == true
    assert reloaded.redact_headers == ["authorization"]
    assert reloaded.monitor_max_scan_rows == 250_000
    assert reloaded.staleness_sample_size == 20
    assert reloaded.auto_mock_create_enabled == false
    assert reloaded.max_reverse_sites == 3
  end

  test "an unlicensed destination keeps a block's free-tier fields and skips its licensed knobs" do
    # The resource policy refuses a whole `:update_testing` when a staleness
    # knob moves off its default unlicensed — which dropped the auto-mock
    # toggles exported beside it — and never runs without an actor, which
    # wrote the knobs onto a Free tenant. The importer strips them first.
    source = configured_source()
    destination = TestHelpers.create_tenant()
    yaml = source |> Exporter.export_settings() |> Exporter.to_yaml()

    base =
      case Application.get_env(:alternera, :features) do
        map when is_map(map) -> map
        list when is_list(list) -> Map.new(list)
        _ -> %{}
      end

    Alternera.Licensing.put_test_override(
      :features,
      Map.merge(base, %{advanced_staleness: false, advanced_retention: false})
    )

    try do
      assert {:ok, _results} = Importer.apply_import(yaml, destination.id, :update_existing)
    after
      Alternera.Licensing.delete_test_override(:features)
    end

    reloaded = Ash.get!(Tenant, destination.id, authorize?: false)

    # Free-tier fields of the mixed blocks landed …
    assert reloaded.auto_mock_create_enabled == false
    assert reloaded.strip_mock_response_headers == ["x-strip"]
    assert reloaded.http_exchanges_retention == 2

    # … the licensed knobs beside them stayed at their defaults.
    assert reloaded.staleness_sample_size == 10
    assert reloaded.websocket_sessions_retention != 3
  end

  defp configured_source do
    {:ok, source} =
      Ash.update(TestHelpers.create_tenant(), @source_values, action: :update, authorize?: false)

    # A value the generic action quietly ignored would make the round-trip
    # vacuous for that field; fail here, with the field named.
    ignored =
      for {field, value} <- @source_values,
          Map.fetch!(source, field) != value,
          do: {field, value, Map.fetch!(source, field)}

    assert ignored == [], "fixture values not applied to the source tenant: #{inspect(ignored)}"
    source
  end
end
