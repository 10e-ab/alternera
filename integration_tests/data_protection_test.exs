defmodule ReactiveProxy.Integration.DataProtectionTest do
  @moduledoc """
  Integration tests for data masking and redaction features.
  Tests that sensitive data is properly masked in the UI and
  permanently redacted before storage when configured.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :integration

  alias ReactiveProxy.Test.IntegrationTestHelper
  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.DataRedactor

  setup_all do
    # Start the resource tracker (handle already started)
    case IntegrationTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Start echo server (handle already started)
    case IntegrationTestHelper.start_echo_server() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, :already_started} -> :ok
    end

    # Verify services
    {proxy_running, _phoenix_running} = IntegrationTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for integration tests"
    end

    :ok
  end

  setup do
    # Clean tracked resources after each test
    on_exit(fn ->
      IntegrationTestHelper.cleanup_all_tracked_resources()
    end)

    :ok
  end

  describe "Header masking" do
    test "masks sensitive headers in stored exchanges" do
      # Create tenant with masking configuration
      tenant = IntegrationTestHelper.create_test_tenant("mask_headers")

      %{credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # Configure header masking
      IntegrationTestHelper.update_test_tenant_settings(tenant, %{
        mask_headers: ["authorization", "x-api-key", "x-secret-token"],
        mask_query_params: [],
        mask_body_patterns: []
      })

      # Make request with sensitive headers
      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_header,
          headers: [
            {"X-API-Key", "sk_live_1234567890"},
            {"X-Secret-Token", "secret_token_value"},
            {"User-Agent", "Test Client"}
          ]
        )

      assert response.status == 200

      # Get the recorded exchange
      Process.sleep(100)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)
      assert exchange != nil

      # Verify headers are stored in original form (not masked in DB)
      assert exchange.request_headers["x-api-key"] == "sk_live_1234567890"
      assert exchange.request_headers["x-secret-token"] == "secret_token_value"
      assert exchange.request_headers["user-agent"] == "Test Client"

      # But when retrieved through masking functions, they should be masked
      masked_headers = DataMasker.mask_headers(exchange.request_headers, tenant.id)
      assert masked_headers["x-api-key"] == "**********"
      assert masked_headers["x-secret-token"] == "**********"
      # Not masked
      assert masked_headers["user-agent"] == "Test Client"
    end

    test "handles case-insensitive header masking" do
      tenant = IntegrationTestHelper.create_test_tenant("mask_headers_case")

      %{credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # Configure masking with lowercase
      IntegrationTestHelper.update_test_tenant_settings(tenant, %{
        mask_headers: ["authorization", "api-key"],
        mask_query_params: [],
        mask_body_patterns: []
      })

      # Send headers with different casing
      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_header,
          headers: [
            {"API-KEY", "test_key"},
            {"Api-Key", "another_key"}
          ]
        )

      assert response.status == 200

      Process.sleep(100)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)

      # Both should be masked regardless of casing
      masked_headers = DataMasker.mask_headers(exchange.request_headers, tenant.id)

      assert masked_headers["api-key"] == "**********" ||
               masked_headers["API-KEY"] == "**********"
    end
  end

  describe "Query parameter masking" do
    test "masks sensitive query parameters" do
      tenant = IntegrationTestHelper.create_test_tenant("mask_query")

      %{credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # Configure query parameter masking
      IntegrationTestHelper.update_test_tenant_settings(tenant, %{
        mask_headers: [],
        mask_query_params: ["token", "api_key", "secret"],
        mask_body_patterns: []
      })

      # Make request with query parameters
      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo?token=abc123&api_key=xyz789&public=visible",
          auth: auth_header
        )

      assert response.status == 200

      Process.sleep(100)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)

      # Parse query params from URL
      uri = URI.parse(exchange.url)
      query_params = URI.decode_query(uri.query || "")

      # Original values should be stored
      assert query_params["token"] == "abc123"
      assert query_params["api_key"] == "xyz789"
      assert query_params["public"] == "visible"

      # But masked when retrieved through masking function
      masked_params = DataMasker.mask_query_params(query_params, tenant.id)
      assert masked_params["token"] == "**********"
      assert masked_params["api_key"] == "**********"
      # Not masked
      assert masked_params["public"] == "visible"
    end
  end

  describe "Body content masking" do
    test "masks sensitive patterns in request body" do
      tenant = IntegrationTestHelper.create_test_tenant("mask_body")

      %{credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # Configure body masking patterns
      IntegrationTestHelper.update_test_tenant_settings(tenant, %{
        mask_headers: [],
        mask_query_params: [],
        mask_body_patterns: [
          "\"password\":\\s*\"[^\"]*\"",
          "\"api_key\":\\s*\"[^\"]*\"",
          "client_secret=[^&]*"
        ]
      })

      # Make POST request with sensitive data in body
      request_body =
        Jason.encode!(%{
          "username" => "testuser",
          "password" => "supersecret123",
          "api_key" => "sk_live_abcdef",
          "public_field" => "visible_data"
        })

      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          method: :post,
          auth: auth_header,
          headers: [{"Content-Type", "application/json"}],
          body: request_body
        )

      assert response.status == 200

      Process.sleep(100)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)

      # Original body should be stored
      assert exchange.request_body =~ "supersecret123"
      assert exchange.request_body =~ "sk_live_abcdef"

      # But masked when retrieved through masking function
      masked_body = DataMasker.mask_body(exchange.request_body, tenant.id)
      assert masked_body =~ "**********"
      refute masked_body =~ "supersecret123"
      refute masked_body =~ "sk_live_abcdef"
      # Public field not masked
      assert masked_body =~ "visible_data"
    end

    test "masks URL-encoded form data" do
      tenant = IntegrationTestHelper.create_test_tenant("mask_form_data")

      %{credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # Configure body masking for form data
      IntegrationTestHelper.update_test_tenant_settings(tenant, %{
        mask_headers: [],
        mask_query_params: [],
        mask_body_patterns: [
          "client_secret=[^&]*",
          "password=[^&]*"
        ]
      })

      # Send form data
      form_body = "grant_type=password&username=user&password=secret123&client_secret=abc_xyz_123"

      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          method: :post,
          auth: auth_header,
          headers: [{"Content-Type", "application/x-www-form-urlencoded"}],
          body: form_body
        )

      assert response.status == 200

      Process.sleep(100)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)

      # Mask the body
      masked_body = DataMasker.mask_body(exchange.request_body, tenant.id)
      assert masked_body =~ "password=**********"
      assert masked_body =~ "client_secret=**********"
      # Not masked
      assert masked_body =~ "grant_type=password"
      # Not masked
      assert masked_body =~ "username=user"
    end
  end

  describe "Data redaction" do
    test "permanently redacts sensitive data when enabled" do
      tenant = IntegrationTestHelper.create_test_tenant("redact_data")

      %{credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # Enable redaction with specific fields
      IntegrationTestHelper.update_test_tenant_settings(tenant, %{
        redaction_enabled: true,
        redact_headers: ["authorization", "x-api-key"],
        redact_query_params: ["secret", "token"],
        redact_body_patterns: ["\"password\":\\s*\"[^\"]*\""]
      })

      # Make request with sensitive data
      request_body =
        Jason.encode!(%{
          "username" => "testuser",
          "password" => "this_will_be_redacted",
          "public" => "stays_visible"
        })

      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo?token=redact_me&public=visible",
          method: :post,
          auth: auth_header,
          headers: [
            {"X-API-Key", "redact_this_key"},
            {"Content-Type", "application/json"}
          ],
          body: request_body
        )

      assert response.status == 200

      # Wait for recording
      Process.sleep(200)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)

      # Verify data was permanently redacted in storage
      assert exchange.request_headers["x-api-key"] == "[REDACTED]"
      # Not redacted
      assert exchange.request_headers["content-type"] == "application/json"

      # Check query params were redacted
      uri = URI.parse(exchange.url)
      assert uri.query =~ "token=%5BREDACTED%5D" or uri.query =~ "token=[REDACTED]"
      assert uri.query =~ "public=visible"

      # Check body was redacted
      assert exchange.request_body =~ "\"password\": \"[REDACTED]\""
      assert exchange.request_body =~ "stays_visible"
      refute exchange.request_body =~ "this_will_be_redacted"
    end

    test "redaction disabled by default" do
      tenant = IntegrationTestHelper.create_test_tenant("no_redact")

      %{credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # Don't enable redaction
      IntegrationTestHelper.update_test_tenant_settings(tenant, %{
        redaction_enabled: false,
        redact_headers: ["x-api-key"],
        redact_query_params: [],
        redact_body_patterns: []
      })

      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_header,
          headers: [{"X-API-Key", "should_not_be_redacted"}]
        )

      assert response.status == 200

      Process.sleep(100)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)

      # Data should NOT be redacted when disabled
      assert exchange.request_headers["x-api-key"] == "should_not_be_redacted"
    end
  end

  describe "Masking and redaction interaction" do
    test "redaction takes precedence over masking" do
      tenant = IntegrationTestHelper.create_test_tenant("mask_and_redact")

      %{credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # Configure both masking and redaction for same fields
      IntegrationTestHelper.update_test_tenant_settings(tenant, %{
        mask_headers: ["x-api-key", "x-secret"],
        redaction_enabled: true,
        # Only redact x-api-key
        redact_headers: ["x-api-key"]
      })

      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/echo",
          auth: auth_header,
          headers: [
            {"X-API-Key", "will_be_redacted"},
            {"X-Secret", "will_be_masked"}
          ]
        )

      assert response.status == 200

      Process.sleep(100)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)

      # x-api-key should be permanently redacted
      assert exchange.request_headers["x-api-key"] == "[REDACTED]"

      # x-secret should be stored normally but masked on retrieval
      assert exchange.request_headers["x-secret"] == "will_be_masked"
      masked = DataMasker.mask_headers(exchange.request_headers, tenant.id)
      assert masked["x-secret"] == "**********"
    end
  end

  describe "Response data protection" do
    test "masks sensitive data in response headers and body" do
      tenant = IntegrationTestHelper.create_test_tenant("mask_response")

      %{credentials: auth_header} =
        IntegrationTestHelper.create_test_proxy_user(tenant, auth_mode: :basic)

      # Configure masking
      IntegrationTestHelper.update_test_tenant_settings(tenant, %{
        mask_headers: ["authorization"],
        mask_body_patterns: ["\"api_key\":\\s*\"[^\"]*\""]
      })

      # Request the /api/users endpoint which returns api_keys
      response =
        IntegrationTestHelper.make_proxy_request(
          to: "http://localhost:9999/api/users",
          auth: auth_header
        )

      assert response.status == 200

      Process.sleep(100)
      exchange = IntegrationTestHelper.get_latest_exchange(tenant.id)

      # Response body should contain api_keys in storage
      assert exchange.response_body =~ "sk_test_"

      # But masked when retrieved
      masked_body = DataMasker.mask_body(exchange.response_body, tenant.id)
      assert masked_body =~ "\"api_key\": \"**********\""
      refute masked_body =~ "sk_test_"
    end
  end
end
