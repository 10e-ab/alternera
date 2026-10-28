defmodule AlterneraProxy.Proxy.HeaderUtilsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.HeaderUtils

  describe "get_header_case_insensitive/2" do
    test "returns nil when headers is nil" do
      assert HeaderUtils.get_header_case_insensitive(nil, "content-type") == nil
    end

    test "finds header in map with exact case match" do
      headers = %{"Content-Type" => "text/html"}
      assert HeaderUtils.get_header_case_insensitive(headers, "Content-Type") == "text/html"
    end

    test "finds header in map case-insensitively" do
      headers = %{"Content-Type" => "text/html"}
      assert HeaderUtils.get_header_case_insensitive(headers, "content-type") == "text/html"
      assert HeaderUtils.get_header_case_insensitive(headers, "CONTENT-TYPE") == "text/html"
      assert HeaderUtils.get_header_case_insensitive(headers, "cOnTeNt-TyPe") == "text/html"
    end

    test "finds header in list with exact case match" do
      headers = [{"Content-Type", "text/html"}]
      assert HeaderUtils.get_header_case_insensitive(headers, "Content-Type") == "text/html"
    end

    test "finds header in list case-insensitively" do
      headers = [{"Content-Type", "text/html"}]
      assert HeaderUtils.get_header_case_insensitive(headers, "content-type") == "text/html"
      assert HeaderUtils.get_header_case_insensitive(headers, "CONTENT-TYPE") == "text/html"
    end

    test "returns nil when header is not found in map" do
      headers = %{"Content-Type" => "text/html"}
      assert HeaderUtils.get_header_case_insensitive(headers, "x-custom") == nil
    end

    test "returns nil when header is not found in list" do
      headers = [{"Content-Type", "text/html"}]
      assert HeaderUtils.get_header_case_insensitive(headers, "x-custom") == nil
    end

    test "returns nil for empty map" do
      assert HeaderUtils.get_header_case_insensitive(%{}, "content-type") == nil
    end

    test "returns nil for empty list" do
      assert HeaderUtils.get_header_case_insensitive([], "content-type") == nil
    end

    test "converts atom keys to strings for comparison" do
      headers = %{:"Content-Type" => "text/html"}
      assert HeaderUtils.get_header_case_insensitive(headers, "content-type") == "text/html"
    end

    test "converts atom values to strings" do
      headers = %{"content-type" => :html}
      assert HeaderUtils.get_header_case_insensitive(headers, "content-type") == "html"
    end

    test "handles mixed case keys in map" do
      headers = %{
        "X-Request-Id" => "abc123",
        "content-type" => "application/json",
        "AUTHORIZATION" => "Bearer token"
      }

      assert HeaderUtils.get_header_case_insensitive(headers, "x-request-id") == "abc123"

      assert HeaderUtils.get_header_case_insensitive(headers, "Content-Type") ==
               "application/json"

      assert HeaderUtils.get_header_case_insensitive(headers, "authorization") == "Bearer token"
    end

    test "handles mixed case keys in list" do
      headers = [
        {"X-Request-Id", "abc123"},
        {"content-type", "application/json"},
        {"AUTHORIZATION", "Bearer token"}
      ]

      assert HeaderUtils.get_header_case_insensitive(headers, "x-request-id") == "abc123"

      assert HeaderUtils.get_header_case_insensitive(headers, "Content-Type") ==
               "application/json"

      assert HeaderUtils.get_header_case_insensitive(headers, "authorization") == "Bearer token"
    end

    test "returns first match when duplicates exist in list" do
      headers = [
        {"x-custom", "first"},
        {"X-Custom", "second"}
      ]

      assert HeaderUtils.get_header_case_insensitive(headers, "x-custom") == "first"
    end

    test "converts integer values to strings" do
      headers = %{"content-length" => 42}
      assert HeaderUtils.get_header_case_insensitive(headers, "content-length") == "42"
    end
  end
end
