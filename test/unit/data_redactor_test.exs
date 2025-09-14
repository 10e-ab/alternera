defmodule ReactiveProxy.DataRedactorTest do
  @moduledoc """
  Unit tests for the DataRedactor module.
  Tests permanent data redaction for headers, query params, and body content.

  NOTE: These tests are skipped because they depend on SettingsCache
  which is a GenServer that doesn't work well in test environment.
  """

  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.DataRedactor
  # alias ReactiveProxy.Proxy.Settings # Unused - kept for future use

  setup do
    # Start the SettingsCache GenServer for tests if not already started
    case Process.whereis(ReactiveProxy.SettingsCache) do
      nil ->
        {:ok, _pid} = ReactiveProxy.SettingsCache.start_link()

      _pid ->
        # Already running, clear any cached state
        :ok
    end

    # Create a test tenant with default settings embedded
    tenant =
      create_tenant(%{
        name: "Test Tenant",
        redaction_enabled: false,
        redact_headers: [],
        redact_query_params: [],
        redact_body_patterns: [],
        mask_headers: [],
        mask_query_params: [],
        mask_body_patterns: []
      })

    # Refresh the cache to load the new tenant settings
    ReactiveProxy.SettingsCache.refresh()
    # Give the cache time to refresh
    Process.sleep(100)

    {:ok, tenant: tenant}
  end

  describe "redaction_enabled?/1" do
    test "returns false when redaction is disabled", %{tenant: tenant} do
      assert DataRedactor.redaction_enabled?(tenant.id) == false
    end

    test "returns true when redaction is enabled", %{tenant: tenant} do
      # Enable redaction on the tenant
      tenant
      |> Ash.Changeset.for_update(:update, %{redaction_enabled: true})
      |> Ash.update!(authorize?: false)

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      assert DataRedactor.redaction_enabled?(tenant.id) == true
    end

    test "returns false for non-existent tenant" do
      assert DataRedactor.redaction_enabled?(Ecto.UUID.generate()) == false
    end
  end

  describe "redact_headers/2" do
    test "does not redact when disabled", %{tenant: tenant} do
      headers = %{
        "authorization" => "Bearer token123",
        "x-api-key" => "secret_key",
        "user-agent" => "TestClient"
      }

      result = DataRedactor.redact_headers(headers, tenant.id)
      assert result == headers
    end

    test "redacts specified headers when enabled", %{tenant: tenant} do
      # Enable redaction and specify headers to redact
      tenant
      |> Ash.Changeset.for_update(:update, %{
        redaction_enabled: true,
        redact_headers: ["authorization", "x-api-key", "x-secret"]
      })
      |> Ash.update!(authorize?: false)

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      headers = %{
        "authorization" => "Bearer token123",
        "x-api-key" => "secret_key",
        "x-secret" => "another_secret",
        "user-agent" => "TestClient"
      }

      result = DataRedactor.redact_headers(headers, tenant.id)

      assert result["authorization"] == "[REDACTED]"
      assert result["x-api-key"] == "[REDACTED]"
      assert result["x-secret"] == "[REDACTED]"
      # Not redacted
      assert result["user-agent"] == "TestClient"
    end

    test "handles case-insensitive header matching", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update, %{
        redaction_enabled: true,
        redact_headers: ["authorization", "api-key"]
      })
      |> Ash.update!(authorize?: false)

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      headers = %{
        "Authorization" => "Bearer token",
        "API-KEY" => "key123",
        "Api-Key" => "key456"
      }

      result = DataRedactor.redact_headers(headers, tenant.id)

      # All variations should be redacted
      assert result["Authorization"] == "[REDACTED]"
      assert result["API-KEY"] == "[REDACTED]"
      assert result["Api-Key"] == "[REDACTED]"
    end

    test "handles nil and empty headers", %{tenant: tenant} do
      assert DataRedactor.redact_headers(nil, tenant.id) == nil
      assert DataRedactor.redact_headers(%{}, tenant.id) == %{}
    end

    test "preserves header values that don't match", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update, %{
        redaction_enabled: true,
        redact_headers: ["authorization"]
      })
      |> Ash.update!(authorize?: false)

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      headers = %{
        "authorization" => "Bearer token",
        "content-type" => "application/json",
        "x-request-id" => "abc-123"
      }

      result = DataRedactor.redact_headers(headers, tenant.id)

      assert result["authorization"] == "[REDACTED]"
      assert result["content-type"] == "application/json"
      assert result["x-request-id"] == "abc-123"
    end
  end

  describe "redact_query_params/2" do
    test "does not redact when disabled", %{tenant: tenant} do
      query_params = %{
        "token" => "abc123",
        "api_key" => "secret",
        "page" => "1"
      }

      result = DataRedactor.redact_query_params(query_params, tenant.id)
      assert result == query_params
    end

    test "redacts specified query parameters when enabled", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update, %{
        redaction_enabled: true,
        redact_query_params: ["token", "api_key", "secret"]
      })
      |> Ash.update!(authorize?: false)

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      query_params = %{
        "token" => "abc123",
        "api_key" => "secret_key",
        "secret" => "sensitive",
        "page" => "1",
        "limit" => "10"
      }

      result = DataRedactor.redact_query_params(query_params, tenant.id)

      assert result["token"] == "[REDACTED]"
      assert result["api_key"] == "[REDACTED]"
      assert result["secret"] == "[REDACTED]"
      # Not redacted
      assert result["page"] == "1"
      # Not redacted
      assert result["limit"] == "10"
    end

    test "handles nil and empty query params", %{tenant: tenant} do
      assert DataRedactor.redact_query_params(nil, tenant.id) == nil
      assert DataRedactor.redact_query_params(%{}, tenant.id) == %{}
    end
  end

  describe "redact_body/2" do
    test "does not redact when disabled", %{tenant: tenant} do
      body = ~s({"password": "secret123", "username": "user"})
      result = DataRedactor.redact_body(body, tenant.id)
      assert result == body
    end

    test "redacts based on regex patterns when enabled", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update, %{
        redaction_enabled: true,
        redact_body_patterns: [
          ~s("password":\\s*"[^"]*"),
          ~s("api_key":\\s*"[^"]*"),
          ~s(client_secret=[^&]*)
        ]
      })
      |> Ash.update!(authorize?: false)

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      # Test JSON body
      json_body = ~s({"username": "john", "password": "secret123", "api_key": "key_abc"})
      result = DataRedactor.redact_body(json_body, tenant.id)

      assert result =~ ~s("username": "john")
      assert result =~ ~s("password": "[REDACTED]")
      assert result =~ ~s("api_key": "[REDACTED]")
      refute result =~ "secret123"
      refute result =~ "key_abc"
    end

    test "redacts form-encoded data", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update, %{
        redaction_enabled: true,
        redact_body_patterns: [
          "password=[^&]*",
          "client_secret=[^&]*",
          "token=[^&]*"
        ]
      })
      |> Ash.update!(authorize?: false)

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      form_body = "grant_type=password&username=user&password=secret123&client_secret=abc_xyz"
      result = DataRedactor.redact_body(form_body, tenant.id)

      assert result =~ "grant_type=password"
      assert result =~ "username=user"
      assert result =~ "password=[REDACTED]"
      assert result =~ "client_secret=[REDACTED]"
      refute result =~ "secret123"
      refute result =~ "abc_xyz"
    end

    test "handles multiple pattern matches in same body", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update, %{
        redaction_enabled: true,
        redact_body_patterns: [
          ~s("token":\\s*"[^"]*"),
          ~s("secret":\\s*"[^"]*")
        ]
      })
      |> Ash.update!(authorize?: false)

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      body = ~s({"token": "token1", "data": "value", "secret": "secret1", "token": "token2"})
      result = DataRedactor.redact_body(body, tenant.id)

      # All matching patterns should be redacted
      refute result =~ "token1"
      refute result =~ "token2"
      refute result =~ "secret1"
      assert result =~ ~s("data": "value")
    end

    test "handles invalid regex patterns gracefully", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update, %{
        redaction_enabled: true,
        # Invalid regex
        redact_body_patterns: ["[invalid(regex"]
      })
      |> Ash.update!(authorize?: false)

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      body = "test body with [invalid(regex pattern"
      # Should not crash, returns original
      result = DataRedactor.redact_body(body, tenant.id)
      assert result == body
    end

    test "handles nil and empty bodies", %{tenant: tenant} do
      assert DataRedactor.redact_body(nil, tenant.id) == nil
      assert DataRedactor.redact_body("", tenant.id) == ""
    end

    test "preserves non-matching content", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update, %{
        redaction_enabled: true,
        redact_body_patterns: [~s("password":\\s*"[^"]*")]
      })
      |> Ash.update!(authorize?: false)

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      body = ~s({"username": "john", "email": "john@example.com", "age": 30})
      result = DataRedactor.redact_body(body, tenant.id)

      # Nothing should be redacted
      assert result == body
    end
  end

  # Note: There is no redact_url/2 function in DataRedactor
  # URL redaction would typically be handled by parsing the URL and using redact_query_params/2

  describe "multi-tenant isolation" do
    test "settings are isolated between tenants" do
      # Create tenants with different redaction settings
      tenant1 =
        create_tenant(%{
          name: "Tenant 1",
          redaction_enabled: true,
          redact_headers: ["authorization"]
        })

      tenant2 =
        create_tenant(%{
          name: "Tenant 2",
          redaction_enabled: true,
          redact_headers: ["x-api-key"]
        })

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      headers = %{
        "authorization" => "Bearer token",
        "x-api-key" => "secret"
      }

      # Tenant 1 redacts authorization
      result1 = DataRedactor.redact_headers(headers, tenant1.id)
      assert result1["authorization"] == "[REDACTED]"
      assert result1["x-api-key"] == "secret"

      # Tenant 2 redacts x-api-key
      result2 = DataRedactor.redact_headers(headers, tenant2.id)
      assert result2["authorization"] == "Bearer token"
      assert result2["x-api-key"] == "[REDACTED]"
    end
  end

  describe "integration with exchange recording" do
    test "exchange data can be redacted before storage", %{tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update, %{
        redaction_enabled: true,
        redact_headers: ["authorization"],
        redact_query_params: ["token"],
        redact_body_patterns: [~s("password":\\s*"[^"]*")]
      })
      |> Ash.update!(authorize?: false)

      # Refresh cache to pick up changes
      ReactiveProxy.SettingsCache.refresh()
      Process.sleep(100)

      # Simulate exchange data
      exchange_data = %{
        url: "https://api.example.com/login?token=abc123&page=1",
        request_headers: %{
          "authorization" => "Bearer secret_token",
          "content-type" => "application/json"
        },
        request_body: ~s({"username": "user", "password": "secret123"}),
        response_headers: %{
          "content-type" => "application/json"
        },
        response_body: ~s({"status": "success", "token": "new_token"})
      }

      # Redact all sensitive data
      redacted = %{
        # URL redaction would need custom implementation
        url: exchange_data.url,
        request_headers: DataRedactor.redact_headers(exchange_data.request_headers, tenant.id),
        request_body: DataRedactor.redact_body(exchange_data.request_body, tenant.id),
        response_headers: DataRedactor.redact_headers(exchange_data.response_headers, tenant.id),
        # Response body not redacted in this example
        response_body: exchange_data.response_body
      }

      # Verify redaction
      # Note: URL redaction not implemented, so URL remains unchanged
      assert redacted.request_headers["authorization"] == "[REDACTED]"
      assert redacted.request_body =~ ~s("password": "[REDACTED]")
      assert redacted.request_headers["content-type"] == "application/json"
      refute redacted.request_body =~ "secret123"
    end
  end
end
