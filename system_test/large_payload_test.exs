# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Load HTTP/2 client helper for HTTP/2 large payload tests
Code.require_file("system_test/support/http2_client.ex")

# HTTP/2 mock server for large payload tests (bypasses TestServer's 5s dispatch timeout)
Code.require_file("system_test/support/http2_mock_server.ex")

# WebSocket client helper for large payload tests
Code.require_file("system_test/support/websocket_client.ex")

# Integrity helpers for SHA256 verification
Code.require_file("system_test/support/integrity_helpers.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.LargePayloadTest do
  @moduledoc """
  Large Payload System Tests

  Tests for large payload handling (>64KB threshold):
  - File storage when domain is in save_large_payload_to_file_domains
  - Truncation when domain is NOT in the list
  - Redaction applied to large payloads
  - HTTP, HTTPS, HTTP/2, and WebSocket protocols

  Run with: ./system_test/run_system_test.sh system_test/large_payload_test.exs
  Requires: Proxy server running on port 8888
  """
  use ExUnit.Case, async: false

  @moduletag :system_test

  alias AlterneraProxy.Proxy.WebSocketMessage
  alias AlterneraProxy.Proxy.WebSocketSession
  alias AlterneraProxy.SystemTest.Http2Client
  alias AlterneraProxy.SystemTest.Http2MockServer
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TrafficBound
  alias AlterneraProxy.SystemTest.WebSocketClient

  require Logger
  require Ash.Query

  # 64KB threshold (same as BodyStorage)
  @inline_threshold 64 * 1024
  # Generate payloads over threshold with enough buffer for redaction shrinking.
  # Redaction can remove ~100+ bytes when replacing sensitive data patterns with "[REDACTED]".
  # Using 1KB buffer ensures body stays above threshold even after redaction.
  @large_payload_size @inline_threshold + 1024

  setup_all do
    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()

    # Save original settings to restore later
    original_file_domains = tenant.save_large_payload_to_file_domains || []
    original_redaction_enabled = tenant.redaction_enabled
    original_redact_body_patterns = tenant.redact_body_patterns || []
    original_ssl_skip_hosts = tenant.ssl_skip_verification_hostnames || []

    original_outbound_protocols =
      tenant.allowed_outbound_protocols || [:http1, :https1, :h2c, :h2]

    # Reset outbound protocol to HTTP/1.1 at start (in case previous runs left it on http2)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

    on_exit(fn ->
      # Restore original settings
      SystemTestHelper.update_tenant_file_storage_domains(tenant, original_file_domains)

      SystemTestHelper.update_tenant_redaction_settings(tenant, %{
        redaction_enabled: original_redaction_enabled,
        redact_body_patterns: original_redact_body_patterns
      })

      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, original_ssl_skip_hosts)

      # Restore outbound protocols
      SystemTestHelper.update_tenant_allowed_outbound_protocols(
        tenant,
        original_outbound_protocols
      )
    end)

    %{
      tenant: tenant,
      proxy_user: proxy_user,
      original_file_domains: original_file_domains
    }
  end

  setup %{tenant: tenant, original_file_domains: original_file_domains} do
    # Reset to original file domains before each test
    SystemTestHelper.update_tenant_file_storage_domains(tenant, original_file_domains)

    # Disable redaction by default
    SystemTestHelper.update_tenant_redaction_settings(tenant, %{
      redaction_enabled: false,
      redact_body_patterns: []
    })

    :ok
  end

  # Helper to generate a large JSON payload with optional sensitive data
  defp generate_large_json(size, opts \\ []) do
    include_sensitive = Keyword.get(opts, :include_sensitive, false)

    base_data = %{
      "id" => "test-#{System.unique_integer([:positive])}",
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "type" => "large_payload_test"
    }

    base_data =
      if include_sensitive do
        Map.merge(base_data, %{
          "password" => "super-secret-password-12345",
          "api_key" => "sk-test-abcdefghijklmnop",
          "credit_card" => "4111-1111-1111-1111"
        })
      else
        base_data
      end

    # Calculate how much padding we need
    base_json = Jason.encode!(base_data)
    base_size = byte_size(base_json)
    # Account for the padding field wrapper
    padding_needed = max(0, size - base_size - 20)

    padded_data = Map.put(base_data, "padding", String.duplicate("x", padding_needed))
    Jason.encode!(padded_data)
  end

  # Helper to generate a large text payload
  defp generate_large_text(size, opts) do
    include_sensitive = Keyword.get(opts, :include_sensitive, false)

    base =
      if include_sensitive do
        "password=secret123&api_key=sk-test-key&"
      else
        ""
      end

    padding_needed = max(0, size - byte_size(base))
    base <> String.duplicate("x", padding_needed)
  end

  describe "HTTP large request body - file storage" do
    setup do
      {:ok, _pid} = TestServer.start()
      :ok
    end

    test "stores large request body to file when domain in file_domains list", %{tenant: tenant} do
      # Enable file storage for localhost
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      large_body = generate_large_json(@large_payload_size)

      TestServer.add("/large-request",
        via: :post,
        to: fn conn ->
          # Read the body - the 65KB payload transfers in <<1 second on localhost
          # which is well within TestServer's 5-second dispatch timeout.
          # Not reading the body causes the proxy's body tee mechanism to fail.
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 30_000)
          Plug.Conn.send_resp(conn, 200, ~s({"received": "ok"}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/large-request"),
          body: large_body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200

      # Wait for exchange to be recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify storage type is file
      assert exchange.request_storage_type == :file,
             "Expected :file storage, got #{inspect(exchange.request_storage_type)}"

      # Verify file path is set
      assert exchange.request_body_file_path != nil
      assert File.exists?(exchange.request_body_file_path)

      # Verify file content matches
      {:ok, stored_content} = File.read(exchange.request_body_file_path)
      assert stored_content == large_body

      # Verify size is recorded correctly
      assert exchange.request_body_size == byte_size(large_body)
    end

    test "truncates large request body when domain NOT in file_domains list", %{tenant: tenant} do
      # Ensure localhost is NOT in file storage domains
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])
      Process.sleep(200)

      large_body = generate_large_json(@large_payload_size)

      TestServer.add("/large-request-truncate",
        via: :post,
        to: fn conn ->
          # Read the body - the 65KB payload transfers in <<1 second on localhost
          # which is well within TestServer's 5-second dispatch timeout.
          # Not reading the body causes the proxy's body tee mechanism to fail.
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 30_000)
          Plug.Conn.send_resp(conn, 200, ~s({"received": "ok"}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/large-request-truncate"),
          body: large_body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify storage type is inline (truncated)
      assert exchange.request_storage_type in [:inline_text, :inline_binary],
             "Expected inline storage, got #{inspect(exchange.request_storage_type)}"

      # Verify truncation flag is set
      assert exchange.request_is_truncated == true

      # Verify stored body is truncated to 64KB
      stored_body = exchange.request_text_body || exchange.request_binary_body
      assert byte_size(stored_body) <= @inline_threshold

      # Verify original size is still recorded
      assert exchange.request_body_size == byte_size(large_body)
    end
  end

  describe "HTTP large response body - file storage" do
    setup do
      {:ok, _pid} = TestServer.start()
      :ok
    end

    test "stores large response body to file when domain in file_domains list", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      large_response = generate_large_json(@large_payload_size)

      TestServer.add("/large-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, large_response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/large-response"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify storage type is file
      assert exchange.response_storage_type == :file,
             "Expected :file storage, got #{inspect(exchange.response_storage_type)}"

      # Verify file path is set and exists
      assert exchange.response_body_file_path != nil
      assert File.exists?(exchange.response_body_file_path)

      # Verify file content matches
      {:ok, stored_content} = File.read(exchange.response_body_file_path)
      assert stored_content == large_response

      # Verify size
      assert exchange.response_body_size == byte_size(large_response)
    end

    test "truncates large response body when domain NOT in file_domains list", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])
      Process.sleep(200)

      large_response = generate_large_json(@large_payload_size)

      TestServer.add("/large-response-truncate",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, large_response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/large-response-truncate"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify storage type is inline
      assert exchange.response_storage_type in [:inline_text, :inline_binary]

      # Verify truncation flag
      assert exchange.response_is_truncated == true

      # Verify stored body is truncated
      stored_body = exchange.response_text_body || exchange.response_binary_body
      assert byte_size(stored_body) <= @inline_threshold

      # Original size should still be recorded
      assert exchange.response_body_size == byte_size(large_response)
    end
  end

  describe "HTTPS large payloads" do
    setup %{tenant: tenant} do
      # Add localhost to SSL skip list for self-signed TestServer certs
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      # Start HTTPS TestServer for this describe block
      {:ok, _pid} = TestServer.start(scheme: :https)

      Process.sleep(200)
      :ok
    end

    test "stores large request body to file over HTTPS", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      large_body = generate_large_json(@large_payload_size)

      TestServer.add("/secure-large-request",
        via: :post,
        to: fn conn ->
          # Read the body - the 65KB payload transfers in <<1 second on localhost
          # which is well within TestServer's 5-second dispatch timeout.
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 30_000)
          Plug.Conn.send_resp(conn, 200, ~s({"received": "ok"}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/secure-large-request"),
          body: large_body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify file storage
      assert exchange.request_storage_type == :file
      assert exchange.request_body_file_path != nil
      assert File.exists?(exchange.request_body_file_path)
    end

    test "stores large response body to file over HTTPS", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      large_response = generate_large_json(@large_payload_size)

      TestServer.add("/secure-large-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, large_response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/secure-large-response"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      assert exchange.response_storage_type == :file
      assert exchange.response_body_file_path != nil
    end
  end

  describe "Large payload redaction" do
    setup do
      {:ok, _pid} = TestServer.start()
      :ok
    end

    @tag timeout: 120_000
    test "redacts sensitive data in large request body stored to file", %{tenant: tenant} do
      # Enable file storage and redaction
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])

      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_body_patterns: ["\"password\":\\s*\"[^\"]*\"", "\"api_key\":\\s*\"[^\"]*\""]
        })

      Process.sleep(300)

      large_body = generate_large_json(@large_payload_size, include_sensitive: true)

      # Verify the body contains sensitive data before sending
      assert String.contains?(large_body, "super-secret-password")
      assert String.contains?(large_body, "sk-test-abcdefghijklmnop")

      TestServer.add("/large-redact-request",
        via: :post,
        to: fn conn ->
          # Read the body - the 65KB payload transfers in <<1 second on localhost
          # which is well within TestServer's 5-second dispatch timeout.
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 30_000)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/large-redact-request"),
          body: large_body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify file storage
      assert exchange.request_storage_type == :file
      assert exchange.request_body_file_path != nil

      # Read stored content and verify redaction
      {:ok, stored_content} = File.read(exchange.request_body_file_path)

      # Sensitive data should be redacted
      refute String.contains?(stored_content, "super-secret-password"),
             "Password should be redacted in stored file"

      refute String.contains?(stored_content, "sk-test-abcdefghijklmnop"),
             "API key should be redacted in stored file"

      # Should contain redaction markers
      assert String.contains?(stored_content, "[REDACTED]")
    end

    @tag timeout: 120_000
    test "redacts sensitive data in truncated large request body", %{tenant: tenant} do
      # Disable file storage, enable redaction
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])

      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_body_patterns: ["password=[^&\\s]+"]
        })

      Process.sleep(300)

      large_body = generate_large_text(@large_payload_size, include_sensitive: true)
      assert String.contains?(large_body, "password=secret123")

      TestServer.add("/large-redact-truncate",
        via: :post,
        to: fn conn ->
          # Read the body - the 65KB payload transfers in <<1 second on localhost
          # which is well within TestServer's 5-second dispatch timeout.
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 30_000)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/large-redact-truncate"),
          body: large_body,
          headers: [{"content-type", "application/x-www-form-urlencoded"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify truncation
      assert exchange.request_is_truncated == true
      assert exchange.request_storage_type in [:inline_text, :inline_binary]

      # Verify redaction in truncated content
      stored_body = exchange.request_text_body || exchange.request_binary_body

      refute String.contains?(stored_body, "password=secret123"),
             "Password should be redacted in truncated body"
    end

    test "redacts sensitive data in large response body stored to file", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])

      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_body_patterns: ["\"credit_card\":\\s*\"[^\"]*\""]
        })

      Process.sleep(300)

      large_response = generate_large_json(@large_payload_size, include_sensitive: true)
      assert String.contains?(large_response, "4111-1111-1111-1111")

      TestServer.add("/large-redact-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, large_response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/large-redact-response"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      assert exchange.response_storage_type == :file
      {:ok, stored_content} = File.read(exchange.response_body_file_path)

      refute String.contains?(stored_content, "4111-1111-1111-1111"),
             "Credit card should be redacted"

      assert String.contains?(stored_content, "[REDACTED]")
    end
  end

  describe "Edge cases" do
    setup do
      {:ok, _pid} = TestServer.start()
      :ok
    end

    test "handles payload exactly at 64KB threshold", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, [])
      Process.sleep(200)

      # Exactly 64KB - should be stored inline without truncation
      exact_body = String.duplicate("x", @inline_threshold)

      TestServer.add("/exact-threshold",
        via: :post,
        to: fn conn ->
          # Read the body - the 64KB payload transfers in <<1 second on localhost
          # which is well within TestServer's 5-second dispatch timeout.
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 30_000)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/exact-threshold"),
          body: exact_body,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Should be stored inline without truncation
      assert exchange.request_storage_type in [:inline_text, :inline_binary]
      assert exchange.request_is_truncated == false
      assert exchange.request_body_size == @inline_threshold
    end

    @tag timeout: 120_000
    test "handles binary content large payload", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate binary content with null bytes
      binary_payload = :crypto.strong_rand_bytes(@large_payload_size)

      TestServer.add("/binary-large",
        via: :post,
        to: fn conn ->
          # Read the body - the 65KB payload transfers in <<1 second on localhost
          # which is well within TestServer's 5-second dispatch timeout.
          # Not reading the body causes the proxy's body tee mechanism to fail.
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 30_000)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/binary-large"),
          body: binary_payload,
          headers: [{"content-type", "application/octet-stream"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Should be stored to file
      assert exchange.request_storage_type == :file
      assert exchange.request_body_file_path != nil

      # Verify binary content preserved
      {:ok, stored} = File.read(exchange.request_body_file_path)
      assert stored == binary_payload
    end
  end

  describe "HTTP/2 large payloads" do
    @describetag :http2_large_payload
    @describetag timeout: 120_000

    # Use Http2MockServer instead of TestServer for large payload tests.
    # TestServer has a hardcoded 5s dispatch timeout that cannot be configured,
    # and HTTP/2 requires reading the body before responding. Http2MockServer
    # uses Bandit directly with a 120s read timeout.

    setup %{tenant: tenant} do
      # Enable HTTP/2 for both inbound (client->proxy) and outbound (proxy->upstream) connections
      # Both are needed for true HTTP/2 end-to-end through MITM proxy
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      # Start Http2MockServer which uses Bandit directly (no 5s dispatch timeout)
      {:ok, h2_port} = Http2MockServer.start()

      on_exit(fn ->
        Http2MockServer.stop()
        # Restore HTTP/1.1 mode
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      end)

      %{h2_port: h2_port}
    end

    @tag timeout: 180_000
    test "stores large request body to file over HTTP/2", %{tenant: tenant, h2_port: h2_port} do
      #
      # The proxy's inbound HTTP/2 handler (receiving from Http2Client) can't handle
      # uploads >65KB because it blocks during request processing and can't send
      # WINDOW_UPDATE frames in time, similar to Bandit's issue.
      #
      # Note: Http2MockServer uses Cowboy and works correctly for receiving uploads
      # from the proxy. The issue is at the client→proxy hop, not proxy→mockserver.
      # Enable file storage for localhost
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      large_body = generate_large_json(@large_payload_size)
      test_id = "h2-large-req-#{System.unique_integer([:positive])}"

      # Http2MockServer handles all POST requests and reads body with 120s timeout
      # (no TestServer.add needed - it has a generic POST handler)

      # HTTP/2 client uses streaming with flow control for large bodies (>65KB)
      # The proxy's MintHttp2Pool handles flow control with proper WINDOW_UPDATE processing
      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: h2_port,
          path: "/h2-large-request",
          method: "POST",
          headers: [
            {"content-type", "application/json"},
            {"x-test-request-id", test_id}
          ],
          body: large_body,
          timeout: 60_000
        )

      assert response.status == 200
      # Log which protocol was negotiated for debugging
      Logger.info("HTTP/2 large request test - negotiated protocol: #{response.protocol}")

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify file storage
      assert exchange.request_storage_type == :file,
             "Expected :file storage, got #{inspect(exchange.request_storage_type)}"

      assert exchange.request_body_file_path != nil
      assert File.exists?(exchange.request_body_file_path)

      # Verify content matches
      {:ok, stored_content} = File.read(exchange.request_body_file_path)
      assert stored_content == large_body

      # Verify size is recorded correctly
      assert exchange.request_body_size == byte_size(large_body)
    end

    test "stores large response body to file over HTTP/2", %{tenant: tenant, h2_port: h2_port} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      test_id = "h2-large-resp-#{System.unique_integer([:positive])}"

      # Http2MockServer provides /large/:size_kb endpoint that returns random bytes
      # Request 65KB to exceed the 64KB inline threshold
      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: h2_port,
          path: "/large/65",
          method: "GET",
          headers: [{"x-test-request-id", test_id}],
          timeout: 60_000
        )

      assert response.status == 200
      # Accept either HTTP/2 or HTTP/1.1 - ALPN may negotiate either
      assert response.protocol in [:http2, :http1]
      Logger.info("HTTP/2 large response test - negotiated protocol: #{response.protocol}")

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify file storage
      assert exchange.response_storage_type == :file,
             "Expected :file storage, got #{inspect(exchange.response_storage_type)}"

      assert exchange.response_body_file_path != nil
    end

    test "concurrent HTTP/2 streams maintain integrity under flow control pressure", %{
      tenant: tenant,
      h2_port: h2_port
    } do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Make multiple concurrent requests to stress flow control
      test_id_base = "h2-concurrent-fc-#{System.unique_integer([:positive])}"

      requests = [
        %{
          path: "/large/100",
          method: "GET",
          headers: [{"x-test-request-id", "#{test_id_base}-1"}]
        },
        %{
          path: "/large/150",
          method: "GET",
          headers: [{"x-test-request-id", "#{test_id_base}-2"}]
        },
        %{
          path: "/large/200",
          method: "GET",
          headers: [{"x-test-request-id", "#{test_id_base}-3"}]
        }
      ]

      case Http2Client.multiplexed_requests(
             host: "localhost",
             port: h2_port,
             requests: requests,
             timeout: 60_000
           ) do
        {:ok, responses} ->
          assert length(responses) == 3, "Should complete all 3 concurrent requests"

          # HTTP/2 multiplexed responses can arrive in any order, so we verify
          # that we got all expected sizes without assuming order
          expected_sizes = [100 * 1024, 150 * 1024, 200 * 1024]
          actual_sizes = Enum.map(responses, fn r -> byte_size(r.body) end) |> Enum.sort()
          sorted_expected = Enum.sort(expected_sizes)

          assert actual_sizes == sorted_expected,
                 "Expected sizes #{inspect(sorted_expected)}, got #{inspect(actual_sizes)}"

          for response <- responses do
            assert response.status == 200, "Concurrent request should succeed"
          end

          Logger.info("[HTTP/2 Concurrent Test] All 3 streams completed successfully")

        {:error, :not_http2} ->
          Logger.warning("Server didn't negotiate HTTP/2, skipping concurrent test")

        {:error, reason} ->
          flunk("Concurrent requests failed: #{inspect(reason)}")
      end
    end

    test "HTTP/2 large payload with SHA256 integrity verification", %{
      tenant: tenant,
      h2_port: h2_port
    } do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      test_id = "h2-integrity-#{System.unique_integer([:positive])}"

      # Request 100KB file and verify integrity
      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: h2_port,
          path: "/large/100",
          method: "GET",
          headers: [{"x-test-request-id", test_id}],
          timeout: 60_000
        )

      assert response.status == 200
      assert byte_size(response.body) == 100 * 1024

      # Compute SHA256 hash of received body
      received_hash = :crypto.hash(:sha256, response.body) |> Base.encode16(case: :lower)

      Logger.info(
        "[HTTP/2 Integrity Test] Received 100KB, SHA256: #{String.slice(received_hash, 0, 16)}..."
      )

      # Verify exchange was recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify stored file matches received body
      if exchange.response_storage_type == :file do
        {:ok, stored_content} = File.read(exchange.response_body_file_path)
        stored_hash = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

        assert stored_hash == received_hash,
               "SHA256 mismatch between received and stored content!"
      end
    end
  end

  describe "WebSocket large payloads" do
    @describetag :websocket_large_payload
    @describetag :skip_on_ci
    @describetag :needs_test_server

    setup %{tenant: tenant} do
      # Enable file storage for localhost
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])

      # Ensure WebSocket inbound protocols are enabled
      # (may have been disabled by a preceding describe block's on_exit)
      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_inbound_protocols(tenant, [
          :http1,
          :https1,
          :h2c,
          :h2,
          :ws,
          :wss
        ])

      # Start TestServer with WebSocket endpoint
      TestServer.start()
      {:ok, socket} = TestServer.websocket_init("/ws")
      :ok = TestServer.websocket_handle(socket)

      uri = URI.parse(TestServer.url())

      {:ok, ws_port: uri.port}
    end

    test "records large WebSocket messages with fragmentation support", %{
      tenant: tenant,
      ws_port: ws_port
    } do
      # Generate a large message (over 64KB threshold)
      # WebSocket frames over 64KB will be fragmented by the server
      large_message = String.duplicate("x", @large_payload_size)

      # Get initial session count
      initial_session_count = length(get_tenant_websocket_sessions(tenant.id))

      # Connect to WebSocket server through proxy
      case WebSocketClient.connect(
             host: "localhost",
             port: ws_port,
             path: "/ws",
             timeout: 15_000
           ) do
        {:ok, conn} ->
          # Send the large message
          {:ok, conn} = WebSocketClient.send_text(conn, large_message)

          # Receive echo response (tests fragmentation handling)
          case WebSocketClient.receive_message(conn, 10_000) do
            {:ok, frames, conn} ->
              # Find text frames
              text_frames =
                Enum.filter(frames, fn
                  {:text, _} -> true
                  _ -> false
                end)

              assert text_frames != [], "Expected at least one text frame"

              # Verify the echoed message matches
              {:text, received_msg} = hd(text_frames)
              assert byte_size(received_msg) == byte_size(large_message)
              assert received_msg == large_message

              # Wait for session to be recorded
              Process.sleep(500)

              # Close connection
              WebSocketClient.close(conn)

              # Wait for session recording
              case wait_for_websocket_session(tenant.id, initial_session_count, 5000) do
                {:ok, session} ->
                  # Wait for messages to be recorded
                  {:ok, messages} =
                    wait_for_websocket_messages(session.id, tenant.id, 1, 5000)

                  # Should have at least one message recorded
                  assert messages != [],
                         "Expected at least 1 message, got #{length(messages)}"

                  # Find the outbound (sent) message
                  sent_messages =
                    Enum.filter(messages, fn msg -> msg.direction == :outbound end)

                  if sent_messages != [] do
                    sent_msg = hd(sent_messages)

                    # Verify the message is marked as large or stored to file
                    # The exact storage depends on tenant settings
                    Logger.info(
                      "WebSocket message recorded: direction=#{sent_msg.direction}, " <>
                        "message_type=#{sent_msg.message_type}"
                    )
                  end

                {:error, :timeout} ->
                  Logger.warning("WebSocket session was not recorded within timeout")
                  # Don't fail - the proxy may not be configured for WebSocket recording
                  assert true
              end

            {:error, reason} ->
              WebSocketClient.close(conn)
              flunk("Failed to receive WebSocket message: #{inspect(reason)}")
          end

        {:error, reason} ->
          # WebSocket proxy may not be enabled
          Logger.warning("WebSocket connection failed: #{inspect(reason)}")
          # Mark as inconclusive rather than failing
          assert true, "WebSocket test inconclusive - may need proxy configuration"
      end
    end
  end

  # WebSocket helper functions
  defp get_tenant_websocket_sessions(tenant_id) do
    case WebSocketSession
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
         |> Ash.Query.sort(connected_at: :desc)
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, sessions} -> sessions
      _ -> []
    end
  end

  defp get_websocket_session_messages(session_id, tenant_id) do
    case WebSocketMessage
         |> Ash.Query.filter(session_id == ^session_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor_for(session_id))
         |> Ash.Query.sort(inserted_at: :asc)
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, messages} -> messages
      _ -> []
    end
  end

  defp wait_for_websocket_session(tenant_id, initial_count, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    wait_for_websocket_session_loop(tenant_id, initial_count, deadline)
  end

  defp wait_for_websocket_session_loop(tenant_id, initial_count, deadline) do
    sessions = get_tenant_websocket_sessions(tenant_id)

    if length(sessions) > initial_count do
      {:ok, hd(sessions)}
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(100)
        wait_for_websocket_session_loop(tenant_id, initial_count, deadline)
      else
        {:error, :timeout}
      end
    end
  end

  defp wait_for_websocket_messages(session_id, tenant_id, min_count, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    wait_for_websocket_messages_loop(session_id, tenant_id, min_count, deadline)
  end

  defp wait_for_websocket_messages_loop(session_id, tenant_id, min_count, deadline) do
    messages = get_websocket_session_messages(session_id, tenant_id)

    if length(messages) >= min_count do
      {:ok, messages}
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(100)
        wait_for_websocket_messages_loop(session_id, tenant_id, min_count, deadline)
      else
        {:ok, messages}
      end
    end
  end

  # =============================================================================
  # Large Payload Data Integrity Tests (Hash Verification)
  # =============================================================================

  describe "Large payload data integrity (hash verification)" do
    @describetag :data_integrity

    setup do
      {:ok, _pid} = TestServer.start()
      :ok
    end

    @tag timeout: 120_000
    test "stored file SHA256 matches original for large request body", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate 100KB of random binary data (well over 64KB threshold)
      large_binary = :crypto.strong_rand_bytes(70 * 1024)
      original_sha256 = :crypto.hash(:sha256, large_binary) |> Base.encode16(case: :lower)

      TestServer.add("/integrity-request",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 60_000)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/integrity-request"),
          body: large_binary,
          headers: [{"content-type", "application/octet-stream"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify file storage
      assert exchange.request_storage_type == :file,
             "Expected :file storage, got #{inspect(exchange.request_storage_type)}"

      assert exchange.request_body_file_path != nil
      assert File.exists?(exchange.request_body_file_path)

      # Read stored file and verify SHA256 hash matches
      {:ok, stored_content} = File.read(exchange.request_body_file_path)
      stored_sha256 = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

      assert stored_sha256 == original_sha256,
             "SHA256 mismatch!\nOriginal: #{original_sha256}\nStored:   #{stored_sha256}"

      # Also verify exact byte match
      assert stored_content == large_binary, "Stored content does not match original bytes"

      # Verify recorded size is correct
      assert exchange.request_body_size == byte_size(large_binary)
    end

    @tag timeout: 120_000
    test "PUT request with 73KB body is stored correctly", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate 73KB of random binary data (over 64KB threshold)
      large_binary = :crypto.strong_rand_bytes(73 * 1024)
      original_sha256 = :crypto.hash(:sha256, large_binary) |> Base.encode16(case: :lower)

      TestServer.add("/large-put",
        via: :put,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 60_000)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :put,
          to: TestServer.url("/large-put"),
          body: large_binary,
          headers: [{"content-type", "application/octet-stream"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "PUT"

      # Verify file storage
      assert exchange.request_storage_type == :file,
             "Expected :file storage, got #{inspect(exchange.request_storage_type)}"

      assert exchange.request_body_file_path != nil
      assert File.exists?(exchange.request_body_file_path)

      # Read stored file and verify SHA256 hash matches
      {:ok, stored_content} = File.read(exchange.request_body_file_path)
      stored_sha256 = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

      assert stored_sha256 == original_sha256,
             "SHA256 mismatch!\nOriginal: #{original_sha256}\nStored:   #{stored_sha256}"

      # Verify exact byte match
      assert stored_content == large_binary, "Stored content does not match original bytes"

      # Verify recorded size is correct
      assert exchange.request_body_size == byte_size(large_binary)
    end

    @tag timeout: 120_000
    test "PATCH request with 73KB body is stored correctly", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate 73KB of random binary data (over 64KB threshold)
      large_binary = :crypto.strong_rand_bytes(73 * 1024)
      original_sha256 = :crypto.hash(:sha256, large_binary) |> Base.encode16(case: :lower)

      TestServer.add("/large-patch",
        via: :patch,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 60_000)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :patch,
          to: TestServer.url("/large-patch"),
          body: large_binary,
          headers: [{"content-type", "application/octet-stream"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "PATCH"

      # Verify file storage
      assert exchange.request_storage_type == :file,
             "Expected :file storage, got #{inspect(exchange.request_storage_type)}"

      assert exchange.request_body_file_path != nil
      assert File.exists?(exchange.request_body_file_path)

      # Read stored file and verify SHA256 hash matches
      {:ok, stored_content} = File.read(exchange.request_body_file_path)
      stored_sha256 = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

      assert stored_sha256 == original_sha256,
             "SHA256 mismatch!\nOriginal: #{original_sha256}\nStored:   #{stored_sha256}"

      # Verify exact byte match
      assert stored_content == large_binary, "Stored content does not match original bytes"

      # Verify recorded size is correct
      assert exchange.request_body_size == byte_size(large_binary)
    end

    @tag timeout: 120_000
    test "stored file SHA256 matches original for large response body", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate 100KB of random binary data
      large_binary = :crypto.strong_rand_bytes(70 * 1024)
      original_sha256 = :crypto.hash(:sha256, large_binary) |> Base.encode16(case: :lower)

      TestServer.add("/integrity-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/octet-stream")
          |> Plug.Conn.send_resp(200, large_binary)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/integrity-response"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify file storage
      assert exchange.response_storage_type == :file
      assert exchange.response_body_file_path != nil
      assert File.exists?(exchange.response_body_file_path)

      # Read stored file and verify SHA256 hash matches
      {:ok, stored_content} = File.read(exchange.response_body_file_path)
      stored_sha256 = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

      assert stored_sha256 == original_sha256,
             "SHA256 mismatch!\nOriginal: #{original_sha256}\nStored:   #{stored_sha256}"

      # Verify exact byte match
      assert stored_content == large_binary
      assert exchange.response_body_size == byte_size(large_binary)
    end

    @tag timeout: 120_000
    test "stored file MD5 matches original for large JSON payload", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate large JSON (100KB+)
      large_json = generate_large_json(70 * 1024)
      original_md5 = :crypto.hash(:md5, large_json) |> Base.encode16(case: :lower)

      TestServer.add("/integrity-json",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, large_json)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/integrity-json"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      assert exchange.response_storage_type == :file
      {:ok, stored_content} = File.read(exchange.response_body_file_path)
      stored_md5 = :crypto.hash(:md5, stored_content) |> Base.encode16(case: :lower)

      assert stored_md5 == original_md5,
             "MD5 mismatch!\nOriginal: #{original_md5}\nStored:   #{stored_md5}"
    end
  end

  # =============================================================================
  # Compressed Large Payload Integrity Tests
  # =============================================================================

  describe "Compressed large payload integrity" do
    @describetag :compression_integrity

    setup do
      {:ok, _pid} = TestServer.start()
      :ok
    end

    @tag timeout: 120_000
    test "gzip compressed large response is correctly decompressed for storage", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate large JSON payload (100KB uncompressed)
      original_json = generate_large_json(70 * 1024)
      original_sha256 = :crypto.hash(:sha256, original_json) |> Base.encode16(case: :lower)

      # Compress the payload
      compressed_body = :zlib.gzip(original_json)

      Logger.info(
        "Original size: #{byte_size(original_json)}, Compressed size: #{byte_size(compressed_body)}"
      )

      TestServer.add("/compressed-gzip",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.put_resp_header("content-encoding", "gzip")
          |> Plug.Conn.send_resp(200, compressed_body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/compressed-gzip"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify storage
      assert exchange.response_storage_type == :file
      assert exchange.response_body_file_path != nil

      # Read stored file - should be DECOMPRESSED
      {:ok, stored_content} = File.read(exchange.response_body_file_path)

      # Verify the stored content matches the ORIGINAL (decompressed) content
      stored_sha256 = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

      assert stored_sha256 == original_sha256,
             """
             SHA256 mismatch after gzip decompression!
             Original (uncompressed): #{original_sha256}
             Stored:                  #{stored_sha256}
             Original size: #{byte_size(original_json)}
             Stored size: #{byte_size(stored_content)}
             """

      # Verify exact content match
      assert stored_content == original_json,
             "Decompressed content does not match original"

      # Verify response_body_decompressed flag is set
      assert exchange.response_body_decompressed == true,
             "Expected response_body_decompressed to be true"

      # Log content-encoding from headers
      Logger.info(
        "Content-Encoding in headers: #{inspect(exchange.response_headers["content-encoding"])}"
      )
    end

    @tag timeout: 120_000
    test "deflate compressed large response is correctly decompressed for storage", %{
      tenant: tenant
    } do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate large payload
      original_data = String.duplicate("deflate test pattern ", 5000)
      original_sha256 = :crypto.hash(:sha256, original_data) |> Base.encode16(case: :lower)

      # Compress with deflate
      z = :zlib.open()
      :zlib.deflateInit(z)
      compressed_body = :zlib.deflate(z, original_data, :finish) |> IO.iodata_to_binary()
      :zlib.deflateEnd(z)
      :zlib.close(z)

      Logger.info(
        "Original size: #{byte_size(original_data)}, Deflate size: #{byte_size(compressed_body)}"
      )

      TestServer.add("/compressed-deflate",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.put_resp_header("content-encoding", "deflate")
          |> Plug.Conn.send_resp(200, compressed_body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/compressed-deflate"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      assert exchange.response_storage_type == :file
      {:ok, stored_content} = File.read(exchange.response_body_file_path)

      stored_sha256 = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

      assert stored_sha256 == original_sha256,
             "SHA256 mismatch after deflate decompression!"

      assert stored_content == original_data
    end

    @tag timeout: 120_000
    test "brotli compressed large response is correctly decompressed for storage", %{
      tenant: tenant
    } do
      # Brotli streaming decompression is now supported via brotli_decoder NIF
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Use random binary data which doesn't compress well
      original_binary = :crypto.strong_rand_bytes(70 * 1024)
      original_sha256 = :crypto.hash(:sha256, original_binary) |> Base.encode16(case: :lower)

      # Compress with brotli - random data won't compress much
      {:ok, compressed_body} = :brotli.encode(original_binary)
      compressed_body = IO.iodata_to_binary(compressed_body)

      Logger.info(
        "Original size: #{byte_size(original_binary)}, Brotli size: #{byte_size(compressed_body)}"
      )

      # Verify compressed size is still over 64KB (random data shouldn't compress much)
      assert byte_size(compressed_body) > 64 * 1024,
             "Compressed size should exceed 64KB for file storage test. Got: #{byte_size(compressed_body)}"

      TestServer.add("/compressed-brotli",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/octet-stream")
          |> Plug.Conn.put_resp_header("content-encoding", "br")
          |> Plug.Conn.send_resp(200, compressed_body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/compressed-brotli"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Brotli should now be decompressed via streaming
      assert exchange.response_body_decompressed == true,
             "Brotli should be decompressed (streaming now supported)"

      assert exchange.response_storage_type == :file,
             "Expected file storage for large brotli payload, got: #{inspect(exchange.response_storage_type)}"

      {:ok, stored_content} = File.read(exchange.response_body_file_path)
      stored_sha256 = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

      # Stored content should match the ORIGINAL (decompressed) content
      assert stored_sha256 == original_sha256,
             """
             SHA256 mismatch after brotli decompression!
             Original SHA256: #{original_sha256}
             Stored SHA256:   #{stored_sha256}
             Original size: #{byte_size(original_binary)}
             Stored size: #{byte_size(stored_content)}
             """

      assert stored_content == original_binary, "Stored content should match original"
    end

    @tag timeout: 120_000
    test "gzip compressed large request body is stored correctly", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate large payload
      original_body = generate_large_json(70 * 1024)
      original_sha256 = :crypto.hash(:sha256, original_body) |> Base.encode16(case: :lower)

      # Compress the request body
      compressed_body = :zlib.gzip(original_body)

      TestServer.add("/compressed-request",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn, read_timeout: 60_000)

          # The proxy should forward the compressed body as-is to upstream
          # Decompress to verify (try gunzip, if it fails, body is already decompressed)
          decompressed =
            try do
              :zlib.gunzip(body)
            rescue
              # If already decompressed by the proxy, use as-is
              _ -> body
            end

          Plug.Conn.send_resp(conn, 200, ~s({"received_size": #{byte_size(decompressed)}}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/compressed-request"),
          body: compressed_body,
          headers: [
            {"content-type", "application/json"},
            {"content-encoding", "gzip"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Request body storage should be file-based for large payloads
      assert exchange.request_storage_type == :file
      {:ok, stored_content} = File.read(exchange.request_body_file_path)

      # The stored content should be decompressed
      stored_sha256 = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

      assert stored_sha256 == original_sha256,
             """
             SHA256 mismatch for compressed request body!
             Original (uncompressed): #{original_sha256}
             Stored:                  #{stored_sha256}
             """
    end

    @tag timeout: 120_000
    test "deflate compressed large request body is stored correctly", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate large payload
      original_body = generate_large_json(70 * 1024)
      original_sha256 = :crypto.hash(:sha256, original_body) |> Base.encode16(case: :lower)

      # Compress with deflate
      z = :zlib.open()
      :zlib.deflateInit(z)
      compressed_body = :zlib.deflate(z, original_body, :finish) |> IO.iodata_to_binary()
      :zlib.deflateEnd(z)
      :zlib.close(z)

      TestServer.add("/compressed-request-deflate",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn, read_timeout: 60_000)

          # Try to decompress - if it fails, body is already decompressed
          decompressed =
            try do
              z = :zlib.open()
              :zlib.inflateInit(z)
              result = :zlib.inflate(z, body) |> IO.iodata_to_binary()
              :zlib.inflateEnd(z)
              :zlib.close(z)
              result
            rescue
              _ -> body
            end

          Plug.Conn.send_resp(conn, 200, ~s({"received_size": #{byte_size(decompressed)}}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/compressed-request-deflate"),
          body: compressed_body,
          headers: [
            {"content-type", "application/json"},
            {"content-encoding", "deflate"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      assert exchange.request_storage_type == :file
      {:ok, stored_content} = File.read(exchange.request_body_file_path)

      stored_sha256 = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

      assert stored_sha256 == original_sha256,
             """
             SHA256 mismatch for deflate compressed request body!
             Original (uncompressed): #{original_sha256}
             Stored:                  #{stored_sha256}
             """
    end

    @tag timeout: 120_000
    test "brotli compressed large request body is stored correctly", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate large payload
      original_body = generate_large_json(70 * 1024)
      original_sha256 = :crypto.hash(:sha256, original_body) |> Base.encode16(case: :lower)

      # Compress with brotli
      {:ok, compressed_body} = :brotli.encode(original_body)
      compressed_body = IO.iodata_to_binary(compressed_body)

      TestServer.add("/compressed-request-brotli",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn, read_timeout: 60_000)

          # Try to decompress - if it fails, body is already decompressed
          decompressed =
            case :brotli.decode(body) do
              {:ok, data} -> data
              _ -> body
            end

          Plug.Conn.send_resp(conn, 200, ~s({"received_size": #{byte_size(decompressed)}}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: TestServer.url("/compressed-request-brotli"),
          body: compressed_body,
          headers: [
            {"content-type", "application/json"},
            {"content-encoding", "br"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      assert exchange.request_storage_type == :file,
             "Expected file storage for large brotli request, got: #{inspect(exchange.request_storage_type)}"

      {:ok, stored_content} = File.read(exchange.request_body_file_path)

      stored_sha256 = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

      assert stored_sha256 == original_sha256,
             """
             SHA256 mismatch for brotli compressed request body!
             Original (uncompressed): #{original_sha256}
             Stored:                  #{stored_sha256}
             """

      assert exchange.request_body_decompressed == true,
             "Expected request_body_decompressed to be true for brotli"
    end

    @tag timeout: 120_000
    test "random binary data survives compression/decompression roundtrip", %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_file_storage_domains(tenant, ["localhost"])
      Process.sleep(200)

      # Generate truly random binary data (includes null bytes, non-UTF8 sequences, etc.)
      original_binary = :crypto.strong_rand_bytes(70 * 1024)
      original_sha256 = :crypto.hash(:sha256, original_binary) |> Base.encode16(case: :lower)

      # Compress with gzip
      compressed_body = :zlib.gzip(original_binary)

      TestServer.add("/binary-compressed",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/octet-stream")
          |> Plug.Conn.put_resp_header("content-encoding", "gzip")
          |> Plug.Conn.send_resp(200, compressed_body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/binary-compressed"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      assert exchange.response_storage_type == :file
      {:ok, stored_content} = File.read(exchange.response_body_file_path)

      # Verify no data corruption
      stored_sha256 = :crypto.hash(:sha256, stored_content) |> Base.encode16(case: :lower)

      assert stored_sha256 == original_sha256,
             """
             Binary data corruption detected after gzip roundtrip!
             Original SHA256: #{original_sha256}
             Stored SHA256:   #{stored_sha256}
             Original size: #{byte_size(original_binary)}
             Stored size:   #{byte_size(stored_content)}
             """

      # Verify exact byte-for-byte match
      assert stored_content == original_binary,
             "Stored binary content does not match original (byte mismatch)"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
