defmodule ReactiveProxy.Settings.DefaultsTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Settings.Defaults

  describe "all/0" do
    test "returns configured default settings from application config" do
      defaults = Defaults.all()

      assert is_map(defaults)
      assert Map.has_key?(defaults, :mask_headers)
      assert Map.has_key?(defaults, :mask_query_params)
      assert Map.has_key?(defaults, :mask_body_patterns)
      assert Map.has_key?(defaults, :redact_headers)
      assert Map.has_key?(defaults, :redact_query_params)
      assert Map.has_key?(defaults, :redact_body_patterns)
      assert Map.has_key?(defaults, :recording_mode)
    end
  end

  describe "get/1" do
    test "returns value for configured field" do
      mask_headers = Defaults.get(:mask_headers)
      assert is_list(mask_headers)
      assert "authorization" in mask_headers
    end

    test "returns nil for unconfigured field" do
      assert Defaults.get(:non_existent_field) == nil
    end
  end

  describe "type-safe accessors" do
    test "mask_headers/0 returns list of default mask headers" do
      headers = Defaults.mask_headers()
      assert is_list(headers)
      assert "authorization" in headers
      assert "cookie" in headers
      assert "x-api-key" in headers
    end

    test "mask_query_params/0 returns list of default mask query params" do
      params = Defaults.mask_query_params()
      assert is_list(params)
      assert "token" in params
      assert "api_key" in params
      assert "password" in params
    end

    test "mask_body_patterns/0 returns list of default mask body patterns" do
      patterns = Defaults.mask_body_patterns()
      assert is_list(patterns)
      # Should include password pattern
      assert Enum.any?(patterns, &String.contains?(&1, "password"))
    end

    test "default mask_body_patterns fully mask a token-endpoint exchange" do
      alias ReactiveProxy.DataMasker

      patterns = Defaults.mask_body_patterns()

      # Token-endpoint request (form-encoded) and response (JSON) — the
      # credential values must all be masked, the non-secret fields kept.
      request =
        "grant_type=password&client_id=demo&client_secret=s3cret-1" <>
          "&username=jo&password=pw-2&refresh_token=rt-3"

      masked_request = DataMasker.mask_body_with_patterns(request, patterns)

      refute masked_request =~ "s3cret-1"
      refute masked_request =~ "pw-2"
      refute masked_request =~ "rt-3"
      assert masked_request =~ "grant_type=password"
      assert masked_request =~ "client_id=demo"

      response =
        ~s({"access_token":"at-4","token_type":"Bearer","expires_in":180,) <>
          ~s("refresh_token":"rt-5","id_token":"idt-6"})

      masked_response = DataMasker.mask_body_with_patterns(response, patterns)

      refute masked_response =~ "at-4"
      refute masked_response =~ "rt-5"
      refute masked_response =~ "idt-6"
      assert masked_response =~ "expires_in"
    end

    test "default mask_body_patterns mask credential fields regardless of key casing" do
      alias ReactiveProxy.DataMasker

      patterns = Defaults.mask_body_patterns()

      # A non-conforming upstream that cases its keys differently must not slip
      # secrets past the default patterns.
      request = "Client_Secret=s3cret-1&PASSWORD=pw-2&Refresh_Token=rt-3"
      masked_request = DataMasker.mask_body_with_patterns(request, patterns)

      refute masked_request =~ "s3cret-1"
      refute masked_request =~ "pw-2"
      refute masked_request =~ "rt-3"

      response = ~s({"Access_Token":"at-4","Refresh_Token":"rt-5"})
      masked_response = DataMasker.mask_body_with_patterns(response, patterns)

      refute masked_response =~ "at-4"
      refute masked_response =~ "rt-5"
    end

    test "redact_headers/0 returns list (default empty)" do
      headers = Defaults.redact_headers()
      assert is_list(headers)
    end

    test "redact_query_params/0 returns list (default empty)" do
      params = Defaults.redact_query_params()
      assert is_list(params)
    end

    test "redact_body_patterns/0 returns list (default empty)" do
      patterns = Defaults.redact_body_patterns()
      assert is_list(patterns)
    end

    test "ignored_hosts/0 returns list with certificate pinning domains" do
      hosts = Defaults.ignored_hosts()
      assert is_list(hosts)
      assert hosts != []
    end

    test "ssl_skip_verification_hostnames/0 returns list (default empty)" do
      hostnames = Defaults.ssl_skip_verification_hostnames()
      assert is_list(hostnames)
    end

    test "recording_mode/0 returns atom (default :record_all)" do
      mode = Defaults.recording_mode()
      assert mode == :record_all
    end

    test "outbound_protocol_preference/0 returns atom (default :http1)" do
      pref = Defaults.outbound_protocol_preference()
      assert pref == :http1
    end

    test "retention_default/0 returns integer (default 4)" do
      weeks = Defaults.retention_default()
      assert is_integer(weeks)
      assert weeks == 4
    end

    test "websocket_retention_default/0 returns integer (default 4)" do
      weeks = Defaults.websocket_retention_default()
      assert is_integer(weeks)
      assert weeks == 4
    end

    test "certificate_errors_retention_default/0 returns integer (default 4)" do
      weeks = Defaults.certificate_errors_retention_default()
      assert is_integer(weeks)
      assert weeks == 4
    end

    test "passthrough_stats_retention_default/0 returns integer (default 4)" do
      weeks = Defaults.passthrough_stats_retention_default()
      assert is_integer(weeks)
      assert weeks == 4
    end

    test "rule_executions_retention_default/0 returns integer (default 4)" do
      weeks = Defaults.rule_executions_retention_default()
      assert is_integer(weeks)
      assert weeks == 4
    end

    test "test_executions_retention_default/0 returns integer (default 4)" do
      weeks = Defaults.test_executions_retention_default()
      assert is_integer(weeks)
      assert weeks == 4
    end

    test "cleanup_interval_hours/0 returns integer (default 1)" do
      hours = Defaults.cleanup_interval_hours()
      assert is_integer(hours)
      assert hours == 1
    end
  end

  describe "section/1" do
    test ":masking returns map with masking fields" do
      section = Defaults.section(:masking)

      assert is_map(section)
      assert Map.has_key?(section, :mask_headers)
      assert Map.has_key?(section, :mask_query_params)
      assert Map.has_key?(section, :mask_body_patterns)
      assert length(Map.keys(section)) == 3
    end

    test ":redaction returns map with redaction fields" do
      section = Defaults.section(:redaction)

      assert is_map(section)
      assert Map.has_key?(section, :redact_headers)
      assert Map.has_key?(section, :redact_query_params)
      assert Map.has_key?(section, :redact_body_patterns)
      assert length(Map.keys(section)) == 3
    end

    test ":retention returns map with retention fields" do
      section = Defaults.section(:retention)

      assert is_map(section)
      assert Map.has_key?(section, :http_exchanges_retention)
      assert Map.has_key?(section, :websocket_sessions_retention)
      assert Map.has_key?(section, :certificate_errors_retention)
      assert Map.has_key?(section, :passthrough_stats_retention)
      assert Map.has_key?(section, :rule_executions_retention)
      assert Map.has_key?(section, :test_executions_retention)
      assert Map.has_key?(section, :performance_metrics_retention)
      assert Map.has_key?(section, :inbound_connections_retention)
      assert Map.has_key?(section, :outbound_connections_retention)
      assert Map.has_key?(section, :cleanup_interval_hours)
      assert length(Map.keys(section)) == 10
    end

    test ":network returns map with network fields" do
      section = Defaults.section(:network)

      assert is_map(section)
      assert Map.has_key?(section, :ignored_hosts)
      assert Map.has_key?(section, :ssl_skip_verification_hostnames)
      assert length(Map.keys(section)) == 2
    end

    test "unknown section returns empty map" do
      section = Defaults.section(:unknown)
      assert section == %{}
    end
  end

  describe "default values integrity" do
    test "masking defaults include common sensitive headers" do
      headers = Defaults.mask_headers()

      # Should include common auth headers
      assert "authorization" in headers
      assert "cookie" in headers
      assert "x-api-key" in headers or "api-key" in headers
    end

    test "masking defaults include common sensitive query params" do
      params = Defaults.mask_query_params()

      # Should include common sensitive params
      assert "token" in params
      assert "password" in params
      assert "refresh_token" in params
      assert "session_id" in params
      assert Enum.any?(params, &String.contains?(&1, "api_key"))

      # Should NOT include overly generic params
      refute "key" in params
    end

    test "masking body patterns include common password patterns" do
      patterns = Defaults.mask_body_patterns()

      # Should include JSON password pattern
      assert Enum.any?(patterns, fn pattern ->
               String.contains?(pattern, "password") and String.contains?(pattern, ":")
             end)

      # Should include OAuth patterns
      assert Enum.any?(patterns, &String.contains?(&1, "client_secret"))
    end

    test "ignored_hosts includes major authentication providers with certificate pinning" do
      hosts = Defaults.ignored_hosts()

      # Microsoft Authentication
      assert "login.microsoftonline.com" in hosts
      assert "login.live.com" in hosts
      assert "msauth.net" in hosts
      assert "msftauth.net" in hosts
      assert "microsoftazuread-sso.com" in hosts

      # Apple Services
      assert "appleid.apple.com" in hosts
      assert "gsa.apple.com" in hosts
      assert "itunes.apple.com" in hosts

      # Google Services
      assert "accounts.google.com" in hosts
      assert "oauth2.googleapis.com" in hosts
      assert "googleapis.com" in hosts

      # WebAuthn Testing
      assert "webauthn.io" in hosts
    end

    test "ignored_hosts list has reasonable size" do
      hosts = Defaults.ignored_hosts()

      # Should have at least the main authentication providers (10+)
      assert length(hosts) >= 10
      # But not too many to be unwieldy
      assert length(hosts) <= 50
    end
  end
end
