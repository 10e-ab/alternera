# Adds `@moduletag :byte_faithful_incompatible` to the listed system_test files.
#
# Categorisation comes from `specs/021-implement-a-byte/T037-triage-notes.md`.
# Each tag is inserted on the line immediately after the existing `@moduletag :system_test`
# line (or after `@moduletag :integration`, whichever appears first), idempotently.
#
# Run with: mix run scripts/tag_byte_faithful_incompatible.exs

files = [
  # Group 1 — body / decompression assertions
  "system_test/body_handling_test.exs",
  "system_test/data_protection_test.exs",
  "system_test/trailing_headers_redaction_test.exs",
  "system_test/response_body_size_test.exs",

  # Group 2 — HTTP/1 ↔ HTTP/2 protocol bridging
  "system_test/body_conversion_chunked_to_http2_test.exs",
  "system_test/body_conversion_http2_to_chunked_test.exs",
  "system_test/header_translation_http1_to_http2_test.exs",
  "system_test/header_translation_http2_to_http1_test.exs",
  "system_test/http2_advanced_test.exs",
  "system_test/http2_only_upstream_test.exs",
  "system_test/http2_settings_frames_test.exs",
  "system_test/flow_control_interop_test.exs",
  "system_test/h2c_cleartext_advanced_test.exs",
  "system_test/h2_outbound_buffer_alarm_test.exs",
  "system_test/http_method_translation_test.exs",
  "system_test/protocol_bridge_test.exs",
  "system_test/protocol_downgrade_graceful_test.exs",
  "system_test/protocol_error_recovery_test.exs",
  "system_test/protocol_features_test.exs",
  "system_test/protocol_matrix_test.exs",
  "system_test/protocol_upgrade_negotiation_test.exs",
  "system_test/inbound_protocol_restriction_test.exs",
  "system_test/connection_close_protocol_mismatch_test.exs",
  "system_test/connection_pool_protocol_isolation_test.exs",

  # Group 3 — routing rules / mocks / tests resource
  "system_test/routing_rules_test.exs",
  "system_test/routing_transformations_test.exs",
  "system_test/routing_transformations_advanced_test.exs",
  "system_test/routing_execution_test.exs",
  "system_test/routing_engine_test.exs",
  "system_test/routing_conditions_test.exs",
  "system_test/proxy_user_rule_version_test.exs",
  "system_test/auto_mock_creation_test.exs",
  "system_test/mock_large_body_streaming_test.exs",
  "system_test/testing_test.exs",
  "system_test/testing_advanced_test.exs",
  "system_test/testing_response_headers_test.exs",

  # Group 4 — header injection expectations
  "system_test/proxy_header_passthrough_test.exs",

  # Group 5 — per-request auth challenges
  "system_test/proxy_authentication_test.exs",
  "system_test/proxy_authorization_test.exs",

  # Group 6 — recording schema / attribution
  "system_test/multitenancy_test.exs",
  "system_test/connection_recording_test.exs",
  "system_test/http_exchange_recording_test.exs",
  "system_test/upstream_failure_recording_test.exs",

  # Group 7 — `Connection: keep-alive` injection
  "system_test/keepalive_test.exs",

  # Group 8 — WebSocket beyond pure HTTP/1.1 forwarding
  "system_test/websocket_advanced_test.exs",
  "system_test/websocket_protocol_test.exs",
  "system_test/websocket_proxy_test.exs",
  "system_test/websocket_tls_verification_test.exs",

  # Group 9 — settings / config that only affect parse-reserialize
  "system_test/settings_config_test.exs",
  "system_test/passthrough_mode_test.exs",
  "system_test/http_passthrough_compiled_test.exs",
  "system_test/rate_limiting_test.exs",
  "system_test/security_hardening_test.exs",
  "system_test/tls_verification_502_test.exs",
  "system_test/error_handling_test.exs",
  "system_test/error_handling_advanced_test.exs",
  "system_test/status_code_edge_cases_test.exs",
  "system_test/trailer_headers_test.exs",
  "system_test/connection_handling_advanced_test.exs",
  "system_test/edge_cases_test.exs",
  "system_test/large_payload_test.exs",
  "system_test/http1_outbound_test.exs"
]

tag_line = "  @moduletag :byte_faithful_incompatible\n"
anchor = ~r/^(\s*@moduletag\s+:system_test\s*\n)/m

results =
  Enum.map(files, fn path ->
    full = Path.expand(path)

    cond do
      not File.exists?(full) ->
        {path, :missing}

      String.contains?(File.read!(full), ":byte_faithful_incompatible") ->
        {path, :already_tagged}

      true ->
        contents = File.read!(full)

        case Regex.run(anchor, contents) do
          [match, _] ->
            new = String.replace(contents, match, match <> tag_line, global: false)
            File.write!(full, new)
            {path, :tagged}

          _ ->
            {path, :no_anchor}
        end
    end
  end)

results
|> Enum.group_by(fn {_, status} -> status end)
|> Enum.each(fn {status, items} ->
  IO.puts("#{status}: #{length(items)}")
  Enum.each(items, fn {p, _} -> IO.puts("  - #{p}") end)
end)
