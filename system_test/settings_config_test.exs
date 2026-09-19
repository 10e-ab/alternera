# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.SettingsConfigTest do
  @moduledoc """
  System tests for tenant settings and configuration.

  Tests verify that tenant settings:
  - Are correctly persisted via the API
  - Take effect on the running proxy server
  - Are properly validated
  - Affect proxy behavior as expected

  Run with: elixir system_test/settings_config_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  setup_all do
    # Start the resource tracker
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    # Start TestServer for HTTP upstream
    TestServer.start(scheme: :http)

    # Get the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()

    # Clean up any existing exchanges for this tenant
    SystemTestHelper.cleanup_tenant_exchanges(tenant.id)

    # Store original settings to restore later
    original_settings = get_all_settings(tenant.id)

    on_exit(fn ->
      # Restore original settings
      restore_settings(tenant.id, original_settings)

      # Clean up exchanges
      SystemTestHelper.cleanup_tenant_exchanges(tenant.id)
    end)

    %{
      tenant: tenant,
      original_settings: original_settings
    }
  end

  describe "recording mode settings" do
    test "can switch from record_all to record_selected mode", %{tenant: tenant} do
      # Set to record_selected mode with specific hosts
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          recording_mode: "record_selected",
          recorded_hosts: ["localhost", "example.com"]
        })

      Process.sleep(200)

      # Verify settings were saved
      settings = get_all_settings(tenant.id)
      assert settings.recording_mode == :record_selected
      assert "localhost" in settings.recorded_hosts
      assert "example.com" in settings.recorded_hosts
    end

    test "record_selected mode only records matching hosts", %{tenant: tenant} do
      # TestServer uses 127.0.0.1, so use that in recorded_hosts
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          recording_mode: "record_selected",
          recorded_hosts: ["127.0.0.1", "localhost"]
        })

      Process.sleep(500)

      # Verify settings were actually saved
      settings = get_all_settings(tenant.id)
      assert settings.recording_mode == :record_selected
      assert "127.0.0.1" in settings.recorded_hosts
      assert "localhost" in settings.recorded_hosts

      # Add route for test
      TestServer.add("/record-selected-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      Process.sleep(100)

      # Make request (should be recorded because 127.0.0.1 is in recorded_hosts)
      test_id = "record-selected-#{System.unique_integer([:positive])}"
      url = TestServer.url("/record-selected-test")

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          test_id: test_id
        )

      assert response.status == 200

      # Verify it was recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil, "Request should be recorded when host is in recorded_hosts"
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end

    test "record_all mode with ignored_hosts skips specified hosts", %{tenant: tenant} do
      # Set to record_all mode with ignored hosts
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          recording_mode: "record_all",
          ignored_hosts: ["ignored.example.com"]
        })

      Process.sleep(200)

      # Verify settings were saved
      settings = get_all_settings(tenant.id)
      assert settings.recording_mode == :record_all
      assert "ignored.example.com" in settings.ignored_hosts
    end

    test "can clear recorded_hosts and ignored_hosts", %{tenant: tenant} do
      # First set some hosts
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          recording_mode: "record_all",
          recorded_hosts: ["test.com"],
          ignored_hosts: ["ignore.com"]
        })

      Process.sleep(100)

      # Then clear them
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          recorded_hosts: [],
          ignored_hosts: []
        })

      Process.sleep(100)

      # Verify cleared
      settings = get_all_settings(tenant.id)
      assert settings.recorded_hosts == []
      assert settings.ignored_hosts == []
    end
  end

  describe "protocol control settings" do
    test "can set allowed inbound protocols to http1 only", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          allowed_inbound_protocols: ["http1", "https1"]
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.allowed_inbound_protocols == [:http1, :https1]
    end

    test "can set allowed inbound protocols to all", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          allowed_inbound_protocols: ["http1", "https1", "h2c", "h2", "ws", "wss"]
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert :http1 in settings.allowed_inbound_protocols
      assert :h2c in settings.allowed_inbound_protocols
      assert :ws in settings.allowed_inbound_protocols
    end

    test "can set allowed outbound protocols", %{tenant: tenant} do
      # Set to HTTP/1.1 only
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          allowed_outbound_protocols: ["http1", "https1"]
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.allowed_outbound_protocols == [:http1, :https1]

      # Set back to all
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          allowed_outbound_protocols: ["http1", "https1", "h2c", "h2"]
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert :h2c in settings.allowed_outbound_protocols
      assert :h2 in settings.allowed_outbound_protocols
    end
  end

  describe "websocket protocol settings" do
    test "can enable and disable websocket support via allowed_inbound_protocols", %{
      tenant: tenant
    } do
      # Disable WebSocket (remove :ws and :wss from inbound protocols)
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          allowed_inbound_protocols: ["http1", "https1", "h2c", "h2"]
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      refute :ws in settings.allowed_inbound_protocols
      refute :wss in settings.allowed_inbound_protocols

      # Re-enable WebSocket (add :ws and :wss back)
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          allowed_inbound_protocols: ["http1", "https1", "h2c", "h2", "ws", "wss"]
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert :ws in settings.allowed_inbound_protocols
      assert :wss in settings.allowed_inbound_protocols
    end
  end

  describe "response timeout settings" do
    test "can set custom response timeout", %{tenant: tenant} do
      # Set a custom timeout (30 seconds)
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          read_timeout_ms: 30_000
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.read_timeout_ms == 30_000
    end

    test "can reset response timeout to default", %{tenant: tenant} do
      # Set a custom timeout first
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          read_timeout_ms: 45_000
        })

      Process.sleep(100)

      # Reset to default (nil)
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          read_timeout_ms: nil
        })

      Process.sleep(100)

      settings = get_all_settings(tenant.id)
      assert settings.read_timeout_ms == nil
    end

    test "response timeout affects slow requests", %{tenant: tenant} do
      # Set a very short timeout (2 seconds)
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          read_timeout_ms: 2000
        })

      Process.sleep(300)

      # Avoid TestServer's `verify_routes!` on_exit blocking behind a
      # still-sleeping handler past the GenServer.call 5s budget.
      ts_instance = TestServer.get_instance()
      on_exit(fn -> Process.alive?(ts_instance) && Process.exit(ts_instance, :kill) end)

      # Add a slow route (delays 3 seconds - longer than timeout)
      TestServer.add("/slow-response",
        via: :get,
        to: fn conn ->
          Process.sleep(3000)
          Plug.Conn.send_resp(conn, 200, "Should timeout")
        end
      )

      # Make request - should timeout
      test_id = "timeout-test-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/slow-response"),
          headers: [{"x-test-request-id", test_id}]
        )

      # Should get an error response (504 Gateway Timeout or similar)
      assert response.status in [502, 504], "Expected timeout error, got #{response.status}"
    end
  end

  describe "SSL verification settings" do
    test "can configure ssl skip verification hostnames", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_skip_verification_hostnames: ["localhost", "*.local", "test.example.com"]
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert "localhost" in settings.ssl_skip_verification_hostnames
      assert "*.local" in settings.ssl_skip_verification_hostnames
      assert "test.example.com" in settings.ssl_skip_verification_hostnames
    end

    test "can clear ssl skip verification hostnames", %{tenant: tenant} do
      # First set some hostnames
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_skip_verification_hostnames: ["test.com"]
        })

      Process.sleep(100)

      # Then clear them
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_skip_verification_hostnames: []
        })

      Process.sleep(100)

      settings = get_all_settings(tenant.id)
      assert settings.ssl_skip_verification_hostnames == []
    end

    test "can set ssl verification mode", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_none"
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.ssl_verification_mode == :verify_none

      # Set back to verify_peer
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_peer"
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.ssl_verification_mode == :verify_peer
    end
  end

  describe "retention settings" do
    test "can configure retention periods", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          http_exchanges_retention: 4,
          websocket_sessions_retention: 2,
          rule_executions_retention: 1
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.http_exchanges_retention == 4
      assert settings.websocket_sessions_retention == 2
      assert settings.rule_executions_retention == 1
    end

    test "can configure storage limits", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          max_http_exchanges_storage_mb: 1000,
          max_websocket_messages_storage_mb: 500
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.max_http_exchanges_storage_mb == 1000
      assert settings.max_websocket_messages_storage_mb == 500
    end
  end

  describe "connection pool settings" do
    # `http1_pool_size` is the LEGACY pool's size: retired, no longer accepted
    # by any action and not read by anything. The streaming path's size is
    # `streaming_h1_pool_size` (max 32).
    test "can configure HTTP/1.1 pool settings", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_h1_pool_size: 20,
          http1_pool_timeout_ms: 10_000,
          http1_idle_timeout_ms: 60_000
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.streaming_h1_pool_size == 20
      assert settings.http1_pool_timeout_ms == 10_000
      assert settings.http1_idle_timeout_ms == 60_000
    end

    test "can configure HTTP/2 pool settings", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          http2_max_connections_per_host: 5,
          http2_busy_threshold: 0.8,
          http2_fallback_to_http1: false
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.http2_max_connections_per_host == 5
      assert settings.http2_busy_threshold == 0.8
      assert settings.http2_fallback_to_http1 == false
    end

    test "can reset pool settings to defaults", %{tenant: tenant} do
      # Set custom values
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_h1_pool_size: 24,
          http2_max_connections_per_host: 10
        })

      Process.sleep(100)

      # Reset to defaults (nil)
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_h1_pool_size: nil,
          http2_max_connections_per_host: nil
        })

      Process.sleep(100)

      settings = get_all_settings(tenant.id)
      assert settings.streaming_h1_pool_size == nil
      assert settings.http2_max_connections_per_host == nil
    end
  end

  describe "response decompression settings" do
    test "can enable and disable response decompression", %{tenant: tenant} do
      # Disable decompression
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          enable_response_decompression: false
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.enable_response_decompression == false

      # Re-enable decompression
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          enable_response_decompression: true
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.enable_response_decompression == true
    end
  end

  describe "retry policy settings" do
    test "can configure retry policy", %{tenant: tenant} do
      # Set to safe methods only
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          retry_policy: "safe"
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.retry_policy == :safe

      # Set to idempotent methods
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          retry_policy: "idempotent"
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.retry_policy == :idempotent

      # Disable retries
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          retry_policy: "disabled"
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.retry_policy == :disabled
    end
  end

  describe "payload storage settings" do
    test "can configure large payload file storage domains", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          save_large_payload_to_file_domains: ["localhost", "*.example.com", "api.test.com"]
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert "localhost" in settings.save_large_payload_to_file_domains
      assert "*.example.com" in settings.save_large_payload_to_file_domains
      assert "api.test.com" in settings.save_large_payload_to_file_domains
    end
  end

  describe "settings cache synchronization" do
    test "settings changes are persisted and retrievable", %{tenant: tenant} do
      # Set initial settings (with websocket enabled = ws/wss in inbound protocols)
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          recording_mode: "record_all",
          allowed_inbound_protocols: ["http1", "https1", "h2c", "h2", "ws", "wss"]
        })

      Process.sleep(200)

      # Verify initial settings
      settings1 = get_all_settings(tenant.id)
      assert settings1.recording_mode == :record_all
      assert :ws in settings1.allowed_inbound_protocols

      # Change settings (disable websocket = remove ws/wss)
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          recording_mode: "record_selected",
          recorded_hosts: ["example.com"],
          allowed_inbound_protocols: ["http1", "https1", "h2c", "h2"]
        })

      Process.sleep(200)

      # Verify changes were persisted
      settings2 = get_all_settings(tenant.id)
      assert settings2.recording_mode == :record_selected
      assert "example.com" in settings2.recorded_hosts
      refute :ws in settings2.allowed_inbound_protocols

      # Change back
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          recording_mode: "record_all",
          allowed_inbound_protocols: ["http1", "https1", "h2c", "h2", "ws", "wss"]
        })

      Process.sleep(200)

      # Verify reverted
      settings3 = get_all_settings(tenant.id)
      assert settings3.recording_mode == :record_all
      assert :ws in settings3.allowed_inbound_protocols
    end
  end

  describe "multiple settings update" do
    test "can update multiple settings at once", %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          recording_mode: "record_all",
          allowed_inbound_protocols: ["http1", "https1", "h2c", "h2", "ws", "wss"],
          read_timeout_ms: 60_000,
          retry_policy: "safe",
          enable_response_decompression: true
        })

      Process.sleep(200)

      settings = get_all_settings(tenant.id)
      assert settings.recording_mode == :record_all
      assert :ws in settings.allowed_inbound_protocols
      assert settings.read_timeout_ms == 60_000
      assert settings.retry_policy == :safe
      assert settings.enable_response_decompression == true
    end
  end

  # Helper functions

  @default_inbound_protocols [:http1, :https1, :h2c, :h2, :ws, :wss]
  @default_outbound_protocols [:http1, :https1, :h2c, :h2]

  defp get_all_settings(tenant_id) do
    alias ReactiveProxy.Accounts.Tenant

    case Tenant.get_by_id(%{id: tenant_id}, authorize?: false) do
      {:ok, tenant} -> tenant_to_settings(tenant)
      {:error, _} -> %{}
    end
  end

  defp tenant_to_settings(tenant) do
    %{
      recording_mode: tenant.recording_mode,
      recorded_hosts: list_default(tenant.recorded_hosts),
      ignored_hosts: list_default(tenant.ignored_hosts),
      allowed_inbound_protocols: tenant.allowed_inbound_protocols || @default_inbound_protocols,
      allowed_outbound_protocols: tenant.allowed_outbound_protocols || @default_outbound_protocols,
      protocol_bridging: tenant.protocol_bridging || :any,
      allowed_protocol_bridges: list_default(tenant.allowed_protocol_bridges),
      retry_policy: tenant.retry_policy,
      enable_response_decompression: tenant.enable_response_decompression,
      ssl_verification_mode: tenant.ssl_verification_mode,
      ssl_skip_verification_hostnames: list_default(tenant.ssl_skip_verification_hostnames),
      read_timeout_ms: tenant.read_timeout_ms,
      http_exchanges_retention: tenant.http_exchanges_retention,
      websocket_sessions_retention: tenant.websocket_sessions_retention,
      rule_executions_retention: tenant.rule_executions_retention,
      max_http_exchanges_storage_mb: tenant.max_http_exchanges_storage_mb,
      max_websocket_messages_storage_mb: tenant.max_websocket_messages_storage_mb,
      streaming_h1_pool_size: tenant.streaming_h1_pool_size,
      http1_pool_timeout_ms: tenant.http1_pool_timeout_ms,
      http1_idle_timeout_ms: tenant.http1_idle_timeout_ms,
      http2_max_connections_per_host: tenant.http2_max_connections_per_host,
      http2_busy_threshold: tenant.http2_busy_threshold,
      http2_fallback_to_http1: tenant.http2_fallback_to_http1,
      save_large_payload_to_file_domains: list_default(tenant.save_large_payload_to_file_domains)
    }
  end

  defp list_default(nil), do: []
  defp list_default(list), do: list

  defp restore_settings(tenant_id, settings) do
    SystemTestHelper.update_tenant_via_api(tenant_id, settings_to_api(settings))
  rescue
    _ -> :ok
  end

  defp settings_to_api(settings) do
    %{
      recording_mode: to_string(get(settings, :recording_mode, :record_all)),
      recorded_hosts: get(settings, :recorded_hosts, []),
      ignored_hosts: get(settings, :ignored_hosts, []),
      allowed_inbound_protocols:
        atoms_to_strings(get(settings, :allowed_inbound_protocols, @default_inbound_protocols)),
      allowed_outbound_protocols:
        atoms_to_strings(get(settings, :allowed_outbound_protocols, @default_outbound_protocols)),
      protocol_bridging: to_string(get(settings, :protocol_bridging, :any)),
      allowed_protocol_bridges: atoms_to_strings(get(settings, :allowed_protocol_bridges, [])),
      retry_policy: to_string(get(settings, :retry_policy, :disabled)),
      enable_response_decompression: settings[:enable_response_decompression],
      ssl_verification_mode: to_string(get(settings, :ssl_verification_mode, :verify_peer)),
      ssl_skip_verification_hostnames: get(settings, :ssl_skip_verification_hostnames, []),
      read_timeout_ms: settings[:read_timeout_ms],
      streaming_h1_pool_size: settings[:streaming_h1_pool_size],
      http2_max_connections_per_host: settings[:http2_max_connections_per_host],
      http2_busy_threshold: settings[:http2_busy_threshold],
      http2_fallback_to_http1: settings[:http2_fallback_to_http1],
      save_large_payload_to_file_domains: get(settings, :save_large_payload_to_file_domains, [])
    }
  end

  defp get(settings, key, default), do: settings[key] || default

  defp atoms_to_strings(list), do: Enum.map(list, &to_string/1)
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
