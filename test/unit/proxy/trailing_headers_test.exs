defmodule ReactiveProxy.Proxy.TrailingHeadersTest do
  @moduledoc """
  Unit tests for trailing header conversion and redaction.

  Trailing headers (HTTP trailers) are stored as `request_trailing_headers` and
  `response_trailing_headers` on the HttpExchange. They go through the same
  redaction pipeline as regular headers via DataRedactor.redact_headers/2.
  """

  use ReactiveProxy.DataCase, async: true
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.DataRedactor
  alias ReactiveProxy.Proxy.HttpExchangeRecorder

  describe "trailers_to_map/1" do
    test "converts list of {key, value} tuples to a map preserving original key case" do
      trailers = [{"X-Checksum", "abc123"}, {"x-timing", "45ms"}]
      result = HttpExchangeRecorder.trailers_to_map(trailers)

      assert result == %{"X-Checksum" => "abc123", "x-timing" => "45ms"}
    end

    test "returns empty map for empty list" do
      assert HttpExchangeRecorder.trailers_to_map([]) == %{}
    end

    test "returns empty map for non-list input" do
      assert HttpExchangeRecorder.trailers_to_map(nil) == %{}
      assert HttpExchangeRecorder.trailers_to_map("invalid") == %{}
    end

    test "joins duplicate keys with comma separator" do
      trailers = [{"x-tag", "first"}, {"x-tag", "second"}]
      result = HttpExchangeRecorder.trailers_to_map(trailers)

      assert result == %{"x-tag" => "first, second"}
    end

    test "preserves original key case (header keys are stored original-case)" do
      trailers = [{"X-GRPC-STATUS", "0"}, {"Content-MD5", "deadbeef"}]
      result = HttpExchangeRecorder.trailers_to_map(trailers)

      assert result == %{"X-GRPC-STATUS" => "0", "Content-MD5" => "deadbeef"}
    end

    test "combines duplicates case-insensitively under the first-seen key" do
      trailers = [{"X-Tag", "first"}, {"x-tag", "second"}]
      result = HttpExchangeRecorder.trailers_to_map(trailers)

      assert result == %{"X-Tag" => "first, second"}
    end
  end

  describe "trailing header redaction via DataRedactor.redact_headers/2" do
    setup do
      tenant =
        create_tenant(%{
          redaction_enabled: true,
          redact_headers: ["x-secret-token", "x-auth"],
          redact_query_params: [],
          redact_body_patterns: []
        })

      ReactiveProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      {:ok, tenant: tenant}
    end

    test "redacts sensitive trailing header values", %{tenant: tenant} do
      trailer_map = %{
        "x-secret-token" => "super-secret",
        "x-auth" => "bearer-xyz",
        "x-checksum" => "abc123"
      }

      result = DataRedactor.redact_headers(trailer_map, tenant.id)

      assert result["x-secret-token"] == "[REDACTED]"
      assert result["x-auth"] == "[REDACTED]"
      # Non-sensitive trailer is not touched
      assert result["x-checksum"] == "abc123"
    end

    test "does not redact trailers when redaction is disabled", %{tenant: tenant} do
      update_tenant_and_sync(tenant, %{redaction_enabled: false})

      trailer_map = %{"x-secret-token" => "super-secret", "x-checksum" => "abc123"}

      result = DataRedactor.redact_headers(trailer_map, tenant.id)

      assert result["x-secret-token"] == "super-secret"
      assert result["x-checksum"] == "abc123"
    end

    test "handles empty trailing headers map" do
      assert DataRedactor.redact_headers(%{}, "any-tenant-id") == %{}
    end

    test "case-insensitive: redacts regardless of stored key case", %{tenant: tenant} do
      # trailers_to_map preserves original key case, so redaction must
      # match configured (lowercase) names case-insensitively
      trailer_map = %{"X-Secret-Token" => "value", "X-AUTH" => "bearer"}

      result = DataRedactor.redact_headers(trailer_map, tenant.id)

      assert result["X-Secret-Token"] == "[REDACTED]"
      assert result["X-AUTH"] == "[REDACTED]"
    end
  end
end
