# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.DataProtectionTest do
  @moduledoc """
  System tests for data masking and redaction features.

  Tests verify that:
  - Header redaction works correctly (case-insensitive)
  - Query parameter redaction works
  - Body pattern redaction works for various content types
  - Redaction is permanent (data not recoverable from database)
  - Redaction only applies when enabled

  Run with: elixir system_test/data_protection_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :byte_faithful_incompatible

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  # Store original settings for cleanup
  @original_settings_key :original_redaction_settings

  setup_all do
    # Start the resource tracker (handle already started)
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    # Initialize authenticator cache
    Authenticator.init_cache()

    # Get tenant and save original settings
    tenant = SystemTestHelper.get_system_test_tenant()
    original_settings = SystemTestHelper.get_tenant_settings(tenant.id)
    Process.put(@original_settings_key, original_settings)

    on_exit(fn ->
      # Restore original settings after all tests
      original = Process.get(@original_settings_key)

      if original do
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: original.redaction_enabled || false,
          redact_headers: original.redact_headers || [],
          redact_query_params: original.redact_query_params || [],
          redact_body_patterns: original.redact_body_patterns || []
        })
      end
    end)

    :ok
  end

  setup do
    {:ok, url} = TestServer.start()

    # Use the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()
    _proxy_user = SystemTestHelper.get_system_test_proxy_user()

    # Reset redaction settings before each test
    {:ok, _} =
      SystemTestHelper.update_tenant_redaction_settings(tenant, %{
        redaction_enabled: false,
        redact_headers: [],
        redact_query_params: [],
        redact_body_patterns: []
      })

    # Give the cache time to refresh
    Process.sleep(200)

    %{
      test_server_url: url,
      tenant: tenant
    }
  end

  defp wait_for_settings_propagation do
    # Give the settings cache time to refresh on the proxy server
    Process.sleep(300)
  end

  describe "Header redaction" do
    test "redacts sensitive headers in stored exchanges", %{test_server_url: _url, tenant: tenant} do
      # Enable redaction for authorization header
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_headers: ["authorization", "x-api-key"]
        })

      wait_for_settings_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      # Make request with sensitive headers
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          headers: [
            {"Authorization", "Bearer secret-token-12345"},
            {"X-Api-Key", "api-key-secret"},
            {"X-Safe-Header", "visible-value"}
          ]
        )

      assert response.status == 200

      # Wait for exchange to be recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify headers were redacted
      headers = exchange.request_headers
      assert headers["authorization"] == "[REDACTED]"
      assert headers["x-api-key"] == "[REDACTED]"
      # Safe header should NOT be redacted
      assert headers["x-safe-header"] == "visible-value"
    end

    test "handles case-insensitive header redaction", %{test_server_url: _url, tenant: tenant} do
      # Enable redaction with lowercase header names
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_headers: ["x-secret"]
        })

      wait_for_settings_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      # Send header with mixed case
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          headers: [
            {"X-SECRET", "my-secret-value"},
            {"X-Secret", "another-secret"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      headers = exchange.request_headers
      # Both should be redacted regardless of case sent
      # Note: headers are normalized to lowercase in storage
      assert headers["x-secret"] == "[REDACTED]"
    end
  end

  describe "Query parameter redaction" do
    test "redacts sensitive query parameters", %{test_server_url: _url, tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_query_params: ["token", "secret"]
        })

      wait_for_settings_propagation()

      TestServer.add("/api/data",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/api/data?token=abc123&secret=xyz789&page=1")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      query_params = exchange.query_params
      assert query_params["token"] == "[REDACTED]"
      assert query_params["secret"] == "[REDACTED]"
      # Page should not be redacted
      assert query_params["page"] == "1"
    end
  end

  describe "Body content redaction" do
    test "redacts sensitive patterns in URL-encoded request body", %{
      test_server_url: _url,
      tenant: tenant
    } do
      # Pattern to match client_secret=<value> in URL-encoded form data
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_body_patterns: ["client_secret=[^&]+"]
        })

      wait_for_settings_propagation()

      TestServer.add("/oauth/token",
        via: :post,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, ~s({"access_token":"test"}))
        end
      )

      body =
        "grant_type=client_credentials&client_id=myapp&client_secret=super-secret-key&scope=read"

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/oauth/token"),
          method: :post,
          headers: [{"content-type", "application/x-www-form-urlencoded"}],
          body: body
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # The body should have client_secret redacted
      # Note: Body might be stored in different formats depending on size
      request_body =
        case exchange.request_storage_type do
          :inline_text -> exchange.request_text_body
          _ -> exchange.request_text_body
        end

      if request_body do
        assert String.contains?(request_body, "client_secret=[REDACTED]")
        refute String.contains?(request_body, "super-secret-key")
        # Other fields should be preserved
        assert String.contains?(request_body, "grant_type=client_credentials")
        assert String.contains?(request_body, "client_id=myapp")
      end
    end

    test "redacts sensitive patterns in JSON request body", %{
      test_server_url: _url,
      tenant: tenant
    } do
      # Pattern to match "password": "<value>" in JSON
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_body_patterns: ["\"password\":\\s*\"[^\"]+\""]
        })

      wait_for_settings_propagation()

      TestServer.add("/api/login",
        via: :post,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, ~s({"success":true}))
        end
      )

      body = ~s({"username":"testuser","password":"secret123","remember":true})

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/api/login"),
          method: :post,
          headers: [{"content-type", "application/json"}],
          body: body
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      request_body =
        case exchange.request_storage_type do
          :inline_text -> exchange.request_text_body
          _ -> exchange.request_text_body
        end

      if request_body do
        # Password should be redacted
        refute String.contains?(request_body, "secret123")
        # Username should be preserved
        assert String.contains?(request_body, "testuser")
      end
    end
  end

  describe "Data redaction disabled by default" do
    test "does not redact when redaction is disabled", %{test_server_url: _url, tenant: tenant} do
      # Ensure redaction is disabled
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: false,
          redact_headers: ["authorization"]
        })

      wait_for_settings_propagation()

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/test"),
          headers: [{"Authorization", "Bearer visible-token"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Header should NOT be redacted since redaction is disabled
      headers = exchange.request_headers
      assert headers["authorization"] == "Bearer visible-token"
    end
  end

  describe "Response data protection" do
    test "redacts sensitive headers in response", %{test_server_url: _url, tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_headers: ["set-cookie", "x-auth-token"]
        })

      wait_for_settings_propagation()

      TestServer.add("/api/session",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "session=abc123; Path=/; HttpOnly")
          |> Plug.Conn.put_resp_header("x-auth-token", "refresh-token-xyz")
          |> Plug.Conn.put_resp_header("x-request-id", "req-12345")
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/api/session"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      response_headers = exchange.response_headers
      # These should be redacted
      assert response_headers["set-cookie"] == "[REDACTED]" or
               response_headers["set-cookie"] == ["[REDACTED]"]

      assert response_headers["x-auth-token"] == "[REDACTED]"
      # This should NOT be redacted
      assert response_headers["x-request-id"] == "req-12345"
    end

    test "redacts sensitive patterns in response body", %{test_server_url: _url, tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_body_patterns: ["\"api_key\":\\s*\"[^\"]+\""]
        })

      wait_for_settings_propagation()

      response_body = ~s({"user":"test","api_key":"secret-api-key-123","status":"active"})

      TestServer.add("/api/user",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, response_body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/api/user"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      stored_response_body =
        case exchange.response_storage_type do
          :inline_text -> exchange.response_text_body
          _ -> exchange.response_text_body
        end

      if stored_response_body do
        # API key should be redacted
        refute String.contains?(stored_response_body, "secret-api-key-123")
        # Other fields should be preserved
        assert String.contains?(stored_response_body, "test")
        assert String.contains?(stored_response_body, "active")
      end
    end
  end

  describe "Multiple redaction patterns" do
    test "applies multiple body patterns", %{test_server_url: _url, tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_redaction_settings(tenant, %{
          redaction_enabled: true,
          redact_body_patterns: [
            "password=[^&]+",
            "token=[^&]+"
          ]
        })

      wait_for_settings_propagation()

      TestServer.add("/submit",
        via: :post,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      body = "username=test&password=secret123&token=abc789&action=login"

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/submit"),
          method: :post,
          headers: [{"content-type", "application/x-www-form-urlencoded"}],
          body: body
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      request_body = exchange.request_text_body

      if request_body do
        # Both password and token should be redacted
        refute String.contains?(request_body, "secret123")
        refute String.contains?(request_body, "abc789")
        # Other fields preserved
        assert String.contains?(request_body, "username=test")
        assert String.contains?(request_body, "action=login")
      end
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
