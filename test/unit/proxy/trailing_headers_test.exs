defmodule AlterneraProxy.Proxy.TrailingHeadersTest do
  @moduledoc """
  Unit tests for trailing header conversion.

  Trailing headers (HTTP trailers) are stored as `request_trailing_headers` and
  `response_trailing_headers` on the HttpExchange. They go through the same
  redaction pipeline as regular headers via DataRedactor.redact_headers/2.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Proxy.HttpExchangeRecorder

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

    test "combines duplicates case-insensitively under the first-seen key" do
      trailers = [{"X-Tag", "first"}, {"x-tag", "second"}]
      result = HttpExchangeRecorder.trailers_to_map(trailers)

      assert result == %{"X-Tag" => "first, second"}
    end
  end
end
