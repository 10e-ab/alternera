defmodule AlterneraProxy.Testing.AuthHeaderWriterTest do
  @moduledoc """
  Contract tests for `AuthHeaderWriter` (025 FR-017 / FR-022).

  The writer replaces the *value* under an existing `Authorization` header,
  preserving the original header-name casing byte-for-byte, and adds the header
  when absent. It never re-cases any other header. Two input shapes are
  supported: a header **map** (probes) and a **tuple list** (replay).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.AuthHeaderWriter

  @value "Bearer tok-fresh"

  describe "put_authorization/2 — map variant" do
    test "replaces the value under an existing key preserving that exact casing" do
      headers = %{"aUtHoRiZaTiOn" => "Bearer stale", "Content-Type" => "application/json"}

      result = AuthHeaderWriter.put_authorization(headers, @value)

      assert result["aUtHoRiZaTiOn"] == @value
      refute Map.has_key?(result, "Authorization")
      refute Map.has_key?(result, "authorization")
    end

    test "adds \"Authorization\" when absent" do
      headers = %{"Content-Type" => "application/json"}

      result = AuthHeaderWriter.put_authorization(headers, @value)

      assert result["Authorization"] == @value
    end

    test "leaves all other headers byte-untouched" do
      headers = %{"X-Custom-Header" => "keep", "content-type" => "text/plain"}

      result = AuthHeaderWriter.put_authorization(headers, @value)

      assert result["X-Custom-Header"] == "keep"
      assert result["content-type"] == "text/plain"
      assert result["Authorization"] == @value
    end

    test "case-insensitive match against a lowercase key" do
      headers = %{"authorization" => "Bearer stale"}

      result = AuthHeaderWriter.put_authorization(headers, @value)

      assert result["authorization"] == @value
      assert map_size(result) == 1
    end
  end

  describe "put_authorization/2 — tuple-list variant" do
    test "first matching tuple gets the new value with original key casing; duplicates dropped" do
      headers = [
        {"Host", "api.example.com"},
        {"AUTHORIZATION", "Bearer stale-1"},
        {"authorization", "Bearer stale-2"}
      ]

      result = AuthHeaderWriter.put_authorization(headers, @value)

      assert {"AUTHORIZATION", @value} in result
      # the duplicate lowercase authorization entry is removed
      refute Enum.any?(result, fn {k, _v} -> k == "authorization" end)
      # unrelated headers preserved, exactly once
      assert {"Host", "api.example.com"} in result
      assert length(result) == 2
    end

    test "appends {\"Authorization\", value} when absent" do
      headers = [{"Host", "api.example.com"}, {"Accept", "*/*"}]

      result = AuthHeaderWriter.put_authorization(headers, @value)

      assert List.last(result) == {"Authorization", @value}
      assert {"Host", "api.example.com"} in result
      assert {"Accept", "*/*"} in result
    end

    test "other tuples are byte-untouched (order + casing preserved)" do
      headers = [
        {"Host", "api.example.com"},
        {"aUtHoRiZaTiOn", "Bearer stale"},
        {"X-Trace", "abc"}
      ]

      result = AuthHeaderWriter.put_authorization(headers, @value)

      assert result == [
               {"Host", "api.example.com"},
               {"aUtHoRiZaTiOn", @value},
               {"X-Trace", "abc"}
             ]
    end
  end
end
