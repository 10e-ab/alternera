# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.BodyRedactionTest do
  @moduledoc """
  System tests for body redaction functionality.

  Tests verify that sensitive data in request/response bodies is redacted
  according to tenant redaction settings (redact_body_patterns).

  Run with: ./system_test/run_system_test.sh system_test/test_body_redaction.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false

  alias AlterneraProxy.SystemTest.SystemTestHelper

  require Logger

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    # Save original redaction settings
    original_settings = %{
      redaction_enabled: tenant.redaction_enabled,
      redact_body_patterns: tenant.redact_body_patterns || []
    }

    # Enable redaction with a password pattern
    {:ok, _updated} =
      SystemTestHelper.update_tenant_redaction_settings(tenant, %{
        redaction_enabled: true,
        redact_body_patterns: ["password[\"']?\\s*[:=]\\s*[\"']?[^\"',}\\s]+"]
      })

    SystemTestHelper.refresh_remote_settings_cache()
    # Give the cache time to refresh
    Process.sleep(500)

    on_exit(fn ->
      # Restore original settings
      tenant = SystemTestHelper.get_system_test_tenant()

      SystemTestHelper.update_tenant_redaction_settings(tenant, %{
        redaction_enabled: original_settings.redaction_enabled,
        redact_body_patterns: original_settings.redact_body_patterns
      })

      SystemTestHelper.refresh_remote_settings_cache()
    end)

    %{tenant: tenant, api_key: api_key}
  end

  describe "body redaction" do
    test "small body with sensitive data is redacted", %{tenant: tenant} do
      # Create a payload with sensitive data (password field)
      payload = ~s({"username": "testuser", "password": "SECRET_PASSWORD_123", "data": "normal"})

      TestServer.add("/redaction-small-body",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      # Send through proxy
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/redaction-small-body"),
          method: :post,
          body: payload,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200

      # Wait for exchange to be recorded and retrieve it
      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

      assert exchange != nil, "Exchange not found for test_id: #{test_id}"

      # Verify the body was stored
      assert exchange.request_text_body != nil, "Request body should be stored"

      # CRITICAL: Verify sensitive data was redacted
      refute String.contains?(exchange.request_text_body, "SECRET_PASSWORD_123"),
             "Password should be redacted from stored body"

      # Verify redaction marker is present
      assert String.contains?(exchange.request_text_body, "[REDACTED]"),
             "Redaction marker [REDACTED] should be present in stored body"

      # Verify non-sensitive data is preserved
      assert String.contains?(exchange.request_text_body, "testuser"),
             "Non-sensitive data should be preserved"
    end

    test "body without sensitive data is not redacted", %{tenant: tenant} do
      payload = ~s({"username": "testuser", "data": "normal_data", "count": 42})

      TestServer.add("/redaction-no-secrets",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/redaction-no-secrets"),
          method: :post,
          body: payload,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.request_text_body != nil, "Request body should be stored"

      # Body should be unchanged since no sensitive data matches pattern
      assert String.contains?(exchange.request_text_body, "normal_data"),
             "Non-sensitive data should be preserved"
    end

    test "multiple password fields are all redacted", %{tenant: tenant} do
      payload =
        ~s({"user": {"password": "secret1", "name": "test"}, "admin_password": "secret2"})

      TestServer.add("/redaction-multi-password",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/redaction-multi-password"),
          method: :post,
          body: payload,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.request_text_body != nil

      # Both passwords should be redacted
      refute String.contains?(exchange.request_text_body, "secret1"),
             "First password should be redacted"

      refute String.contains?(exchange.request_text_body, "secret2"),
             "Second password should be redacted"
    end
  end

  defp test_server_url(path) do
    TestServer.url(path)
  end
end

ExUnit.run()
